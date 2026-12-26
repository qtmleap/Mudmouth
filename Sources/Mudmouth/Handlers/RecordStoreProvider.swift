//
//  RecordStoreProvider.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os
import SwiftData

/// The store shared by every connection of one tunnel run. A store that could not be opened when the tunnel started
/// is opened again later, so a temporary failure does not disable recording until the tunnel is restarted.
final class RecordStoreProvider: Sendable {
    /// Shortest time between two attempts to open the store.
    static let retryInterval: Duration = .seconds(10)

    private struct State {
        var store: RecordStore?
        var isOpening = false
        var isDrained = false
        var retryAt: ContinuousClock.Instant
    }

    /// Limits what all connections hold in memory for recording.
    let budget: RecordingBudget
    /// Where recording errors are kept. `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
    nonisolated(unsafe) let defaults: UserDefaults
    let failures: CaptureFailureLog
    private let state: OSAllocatedUnfairLock<State>
    /// The history the exchanges of this run belong to, as far as it is known without waiting for a file.
    let epochs: HistoryEpochCache
    private let openStore: @Sendable () -> RecordStore?
    private let now: @Sendable () -> ContinuousClock.Instant

    /// Makes the first attempt immediately. A failure is flagged as the recording error. Blocks until the epoch of the history was
    /// read, so that nothing that arrives afterwards has to wait for it: create this before the proxy accepts connections, and not
    /// on its event loop. The latest clear of the failures is read in the background meanwhile.
    /// - Parameter epochs: Replaces the ones kept in the file at `epochURL`.
    init(
        defaults: UserDefaults = CaptureAuthorization.defaults,
        open: @escaping @Sendable () throws -> ModelContainer = { try ModelContainer.openShared() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        budget: RecordingBudget = .init(),
        failures: CaptureFailureLog = .shared,
        lockURL: URL? = nil,
        lockTimeout: TimeInterval = RecordStore.defaultLockTimeout,
        epochURL: URL? = nil,
        epochs: HistoryEpochCache? = nil,
    ) {
        ProxyRecorder.prepareFailures(in: failures)
        let epochs = epochs ?? .init(storage: .init(epochURL: epochURL))
        self.epochs = epochs
        self.failures = failures
        // Hosts that failed before the failures moved to their own file must not stay behind unseen.
        defaults.removeObject(forKey: ProxyRecorder.legacyFailuresKey)
        self.budget = budget
        self.defaults = defaults
        self.now = now
        nonisolated(unsafe) let defaults = defaults
        openStore = {
            RecordStore.shared(defaults: defaults, lockURL: lockURL, lockTimeout: lockTimeout, epochs: epochs, open: open)
        }
        let store = openStore()
        state = .init(initialState: State(store: store, retryAt: now() + Self.retryInterval))
    }

    /// Whether a new exchange should be kept: the store is open, or an attempt to open it is running.
    /// Starts that attempt when one is due. It never runs on the caller, which is the event loop forwarding traffic.
    /// Otherwise the exchange is lost, which is flagged and counted.
    func prepare() -> Bool {
        let (isRecordable, shouldOpen) = state.withLock { state in
            if state.store != nil || state.isOpening {
                return (true, false)
            }
            guard !state.isDrained, now() >= state.retryAt else {
                return (false, false)
            }
            state.isOpening = true
            return (true, true)
        }
        if shouldOpen {
            Task.detached(priority: .utility) { self.reopen() }
        }
        if !isRecordable {
            ProxyRecorder.flagLostExchange(.storeUnavailable, in: defaults)
        }
        return isRecordable
    }

    /// The store for a finished exchange. Without one the exchange is lost, which is flagged and counted.
    /// - Parameter isCounted: Whether the exchange was counted as dropped before, because it is incomplete.
    func storeOrFlag(isCounted: Bool = false) -> RecordStore? {
        let store = state.withLock { $0.store }
        if store == nil {
            ProxyRecorder.flagLostExchange(.storeUnavailable, isCounted: isCounted, in: defaults)
        }
        return store
    }

    /// Ends recording for this run. Waits at most `timeout` seconds until the finished exchanges and the failures are written
    /// and their changes announced. Exchanges that could not be saved by then are counted as dropped. Call it after
    /// the connections are closed, because later exchanges are lost.
    func drain(timeout: TimeInterval = 2.0) async {
        let store = state.withLock { state in
            state.isDrained = true
            return state.store
        }
        let deadline = ContinuousClock.now + .seconds(timeout)
        // The rest is for ending what waits for a lock, and for counting what is lost.
        let lockDeadline = deadline - .seconds(min(0.25, timeout / 4))
        async let loggedFailures: Void = ProxyRecorder.drainFailures(in: failures, lockDeadline: lockDeadline, deadline: deadline)
        await store?.drain(lockDeadline: lockDeadline, deadline: deadline)
        await loggedFailures
        // The counters are handed over asynchronously otherwise, which the end of the process could prevent.
        defaults.synchronize()
        HistoryChangeNotifier.shared.flush()
    }

    /// Only a saved exchange clears the recording error, so a successful attempt leaves it in place.
    private func reopen() {
        let store = openStore()
        state.withLock { state in
            // A store that is opened too late would accept exchanges that nobody waits for.
            state.store = state.isDrained ? nil : store
            state.isOpening = false
            state.retryAt = now() + Self.retryInterval
        }
    }
}
