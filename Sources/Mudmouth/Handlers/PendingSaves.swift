//
//  PendingSaves.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import os

/// The exchanges one store has accepted but not saved yet. Whoever takes one out of here is the one to count it when it is
/// lost, so the queue that saves them and the drain that gives up on them never count the same one twice.
final class PendingSaves: Sendable {
    struct Save: Sendable {
        /// The exchange was counted as dropped before, because it is incomplete.
        let isCounted: Bool
        /// `false` without consent, or once the history was erased.
        let isWanted: @Sendable () -> Bool
        fileprivate var isStarted = false

        init(isCounted: Bool, isWanted: @escaping @Sendable () -> Bool) {
            self.isCounted = isCounted
            self.isWanted = isWanted
        }
    }

    private struct State {
        var saves: [Int: Save] = [:]
        var nextID = 0
        var lockDeadline: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// When saving has to give up waiting for the lock of the history. `nil` until `close(lockDeadline:)`.
    var lockDeadline: ContinuousClock.Instant? { state.withLock { $0.lockDeadline } }

    /// Returns `false` without submitting anything once this is closed.
    /// - Parameter submit: Must not block. Called before anything else can close this, so a drain waits for it too.
    func add(_ save: Save, submit: (_ id: Int) -> Void) -> Bool {
        state.withLockUnchecked { state in
            guard state.lockDeadline == nil else { return false }
            state.nextID += 1
            state.saves[state.nextID] = save
            submit(state.nextID)
            return true
        }
    }

    /// `false` when it was abandoned meanwhile and must not be saved any more.
    func start(_ id: Int) -> Bool {
        state.withLock { $0.saves[id]?.isStarted = true; return $0.saves[id] != nil }
    }

    /// `nil` when it was abandoned or finished before.
    @discardableResult
    func finish(_ id: Int) -> Save? {
        state.withLock { $0.saves.removeValue(forKey: id) }
    }

    /// Accepts nothing from now on. Closing again never extends the deadline.
    func close(lockDeadline: ContinuousClock.Instant) {
        state.withLock { $0.lockDeadline = min($0.lockDeadline ?? lockDeadline, lockDeadline) }
    }

    /// Takes out the ones that did not start, or all of them.
    func abandon(includingStarted: Bool) -> [Save] {
        state.withLock { state in
            let abandoned = state.saves.filter { includingStarted || !$0.value.isStarted }
            for id in abandoned.keys {
                state.saves[id] = nil
            }
            return Array(abandoned.values)
        }
    }
}
