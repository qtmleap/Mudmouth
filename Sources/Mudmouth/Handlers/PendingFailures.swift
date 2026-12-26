//
//  PendingFailures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

/// A failure that is not written yet.
struct PendingFailure: Sendable {
    let failure: CaptureFailure
    /// The last clear of the log that was known when the failure happened, which another process may have followed with one of
    /// its own already. Without an epoch when none was known. Kept however often writing it is tried again, like `instant`.
    let latestClear: CaptureFailureLog.ClearMarker
    /// See `CaptureFailureLog.ClearMarker.startedAt`.
    let instant: UInt64

    init(failure: CaptureFailure, latestClear: CaptureFailureLog.ClearMarker, instant: UInt64 = HistoryErasureEpoch.now()) {
        self.failure = failure
        self.latestClear = latestClear
        self.instant = instant
    }

    /// Whether the log was not cleared between the failure and `marker`, the latest clear. Either is enough:
    /// - That clear was known already when the failure happened. No epoch ever repeats, so there was none since.
    /// - The failure happened after that epoch started. An epoch that started before the device did only seems to be later, which
    ///   never keeps a failure that was erased.
    func isLater(than marker: CaptureFailureLog.ClearMarker) -> Bool {
        guard let epoch = marker.clearEpoch else { return false }
        return latestClear.clearEpoch == epoch || marker.startedAt.map { instant > $0 } ?? false
    }
}

/// The failures of one log that are not written yet. At most as many as the log can hold: older ones would not be kept
/// anyway. At most one flush is scheduled or running, however many failures arrive meanwhile.
///
/// It also knows the last clear, so that the event loop on which failures happen never waits for a file.
final class PendingFailures: Sendable {
    private struct State {
        var failures: [PendingFailure] = []
        var latestClear = CaptureFailureLog.ClearMarker()
        var isFlushing = false
        /// By the drain it belongs to. The log is shared by all runs of the tunnel, so several may be ending at once.
        var drainDeadlines: [UUID: ContinuousClock.Instant] = [:]

        mutating func beginFlush() -> Bool {
            defer { isFlushing = true }
            return !isFlushing
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var count: Int { state.withLock { $0.failures.count } }
    var isEmpty: Bool { state.withLock { $0.failures.isEmpty } }
    /// Something is waiting to be written, or being written right now.
    var isBusy: Bool { state.withLock { $0.isFlushing || !$0.failures.isEmpty } }

    /// When the flush has to give up waiting for the lock, while a run of the tunnel is stopping. `nil` otherwise.
    ///
    /// The latest one of all drains, because one flush writes the failures of every run. Giving up at the earliest would cut
    /// the others short, and does not help the drain it belongs to: that one returns in time without the flush.
    var drainDeadline: ContinuousClock.Instant? {
        state.withLock { $0.drainDeadlines.values.max() }
    }

    /// Has the flush wait for the lock until `deadline`, whatever other drains do, until `endDrain(_:)` gets the result.
    func beginDrain(until deadline: ContinuousClock.Instant) -> UUID {
        let id = UUID()
        state.withLock { $0.drainDeadlines[id] = deadline }
        return id
    }

    /// Leaves the deadlines of the other drains in place.
    func endDrain(_ id: UUID) {
        state.withLock { $0.drainDeadlines[id] = nil }
    }

    /// The last clear that could be read, without an epoch until then. It stays when the files cannot be read later: what is
    /// written is checked against them.
    var latestClear: CaptureFailureLog.ClearMarker { state.withLock { $0.latestClear } }

    /// For the failures that are added from now on. An outdated one does no harm: then their instants are compared.
    func keep(_ latestClear: CaptureFailureLog.ClearMarker) {
        state.withLock { $0.latestClear = latestClear }
    }

    /// Adds a failure that happens now. Never waits for the lock of the log or the disk. Returns whether the caller has to
    /// schedule a flush.
    func add(_ failure: CaptureFailure) -> Bool {
        state.withLock { state in
            // The instant is taken last, so it is never earlier than a clear that is known.
            let added = PendingFailure(failure: failure, latestClear: state.latestClear, instant: HistoryErasureEpoch.now())
            state.failures = (state.failures + [added]).suffix(CaptureFailureLog.maxFailures)
            return state.beginFlush()
        }
    }

    /// Returns whether the caller has to schedule a flush, although nothing may be waiting.
    func beginFlush() -> Bool {
        state.withLock { $0.beginFlush() }
    }

    /// Hands everything over to the flush, or ends it and returns `nil` when nothing is left.
    func take() -> [PendingFailure]? {
        state.withLock { state in
            guard !state.failures.isEmpty else {
                state.isFlushing = false
                return nil
            }
            defer { state.failures = [] }
            return state.failures
        }
    }

    /// Returns what could not be written, which is older than what arrived since.
    /// - Parameter isRetrying: Whether the flush continues later. Otherwise the next failure schedules another one.
    func putBack(_ failures: [PendingFailure], isRetrying: Bool) {
        state.withLock { state in
            state.failures = (failures + state.failures).suffix(CaptureFailureLog.maxFailures)
            state.isFlushing = isRetrying
        }
    }
}
