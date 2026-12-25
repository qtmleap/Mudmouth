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
        var retryAt: ContinuousClock.Instant
    }

    /// Limits what all connections hold in memory for recording.
    let budget: RecordingBudget
    /// Where recording errors are kept. `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
    nonisolated(unsafe) let defaults: UserDefaults
    let failures: CaptureFailureLog
    private let state: OSAllocatedUnfairLock<State>
    private let open: @Sendable () throws -> ModelContainer
    private let now: @Sendable () -> ContinuousClock.Instant

    /// Makes the first attempt immediately. A failure is flagged as the recording error.
    init(
        defaults: UserDefaults = CaptureAuthorization.defaults,
        open: @escaping @Sendable () throws -> ModelContainer = { try ModelContainer.openShared() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        budget: RecordingBudget = .init(),
        failures: CaptureFailureLog = .shared,
    ) {
        self.failures = failures
        // Hosts that failed before the failures moved to their own file must not stay behind unseen.
        defaults.removeObject(forKey: ProxyRecorder.legacyFailuresKey)
        self.budget = budget
        self.defaults = defaults
        self.open = open
        self.now = now
        let store = RecordStore.shared(defaults: defaults, open: open)
        state = .init(initialState: State(store: store, retryAt: now() + Self.retryInterval))
    }

    /// Whether a new exchange should be kept: the store is open, or an attempt to open it is running.
    /// Starts that attempt when one is due. It never runs on the caller, which is the event loop forwarding traffic.
    func prepare() -> Bool {
        let (isRecordable, shouldOpen) = state.withLock { state in
            if state.store != nil || state.isOpening {
                return (true, false)
            }
            guard now() >= state.retryAt else {
                return (false, false)
            }
            state.isOpening = true
            return (true, true)
        }
        if shouldOpen {
            Task.detached(priority: .utility) { self.reopen() }
        }
        if !isRecordable {
            ProxyRecorder.setRecordingError(.storeUnavailable, in: defaults)
        }
        return isRecordable
    }

    /// The store for a finished exchange. Without one the exchange is lost, which is flagged.
    func storeOrFlag() -> RecordStore? {
        let store = state.withLock { $0.store }
        if store == nil {
            ProxyRecorder.setRecordingError(.storeUnavailable, in: defaults)
        }
        return store
    }

    /// Only a saved exchange clears the recording error, so a successful attempt leaves it in place.
    private func reopen() {
        let store = RecordStore.shared(defaults: defaults, open: open)
        state.withLock { state in
            state.store = store
            state.isOpening = false
            state.retryAt = now() + Self.retryInterval
        }
    }
}
