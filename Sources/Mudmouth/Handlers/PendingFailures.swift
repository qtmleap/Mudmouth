//
//  PendingFailures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import os

/// A failure that is not written yet.
struct PendingFailure: Sendable {
    let failure: CaptureFailure
    /// The latest clear of the log when the failure happened. Kept however often writing it is tried again.
    let latestClear: CaptureFailureLog.ClearMarker
}

/// The failures of one log that are not written yet. At most as many as the log can hold: older ones would not be kept
/// anyway. At most one flush is scheduled or running, however many failures arrive meanwhile.
final class PendingFailures: Sendable {
    private struct State {
        var failures: [PendingFailure] = []
        var latestClear = CaptureFailureLog.ClearMarker()
        var isFlushing = false
        var drainDeadline: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var count: Int { state.withLock { $0.failures.count } }
    var isEmpty: Bool { state.withLock { $0.failures.isEmpty } }
    /// Something is waiting to be written, or being written right now.
    var isBusy: Bool { state.withLock { $0.isFlushing || !$0.failures.isEmpty } }

    /// When the flush has to give up waiting for the lock, while the tunnel is stopping. `nil` otherwise.
    var drainDeadline: ContinuousClock.Instant? {
        get { state.withLock { $0.drainDeadline } }
        set { state.withLock { $0.drainDeadline = newValue } }
    }

    /// Never waits for the lock of the log or the disk. Returns whether the caller has to schedule a flush.
    /// - Parameter latestClear: `nil` when it cannot be read. The last known one is used then: a clear that went unnoticed must
    ///   cover the failure, even if it might have happened afterwards. Without a known one, the failure is dropped once the
    ///   log can be written, because whether it was erased since cannot be told.
    func add(_ failure: CaptureFailure, latestClear: CaptureFailureLog.ClearMarker?) -> Bool {
        state.withLock { state in
            state.latestClear = latestClear ?? state.latestClear
            let added = PendingFailure(failure: failure, latestClear: state.latestClear)
            state.failures = (state.failures + [added]).suffix(CaptureFailureLog.maxFailures)
            defer { state.isFlushing = true }
            return !state.isFlushing
        }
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
