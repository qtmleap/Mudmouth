//
//  PendingFailures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import os

/// The failures of one log that are not written yet. At most as many as the log can hold: older ones would not be kept
/// anyway. At most one flush is scheduled or running, however many failures arrive meanwhile.
final class PendingFailures: Sendable {
    private struct State {
        var failures: [CaptureFailure] = []
        var isFlushing = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var count: Int { state.withLock { $0.failures.count } }
    var isEmpty: Bool { state.withLock { $0.failures.isEmpty } }

    /// Never waits for the lock of the log or the disk. Returns whether the caller has to schedule a flush.
    func add(_ failure: CaptureFailure) -> Bool {
        state.withLock { state in
            state.failures = (state.failures + [failure]).suffix(CaptureFailureLog.maxFailures)
            defer { state.isFlushing = true }
            return !state.isFlushing
        }
    }

    /// Hands everything over to the flush, or ends it and returns `nil` when nothing is left.
    func take() -> [CaptureFailure]? {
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
    func putBack(_ failures: [CaptureFailure], isRetrying: Bool) {
        state.withLock { state in
            state.failures = (failures + state.failures).suffix(CaptureFailureLog.maxFailures)
            state.isFlushing = isRetrying
        }
    }
}
