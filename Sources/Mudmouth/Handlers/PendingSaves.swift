//
//  PendingSaves.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import DequeModule
import Foundation
import os

/// The exchanges one store has accepted but not saved yet. Whoever takes one out of here is the one to count it when it is
/// lost, so the queue that saves them and the drain that gives up on them never count the same one twice.
final class PendingSaves: Sendable {
    struct Save: Sendable {
        fileprivate(set) var id = 0
        let message: HTTP.MessageContainer
        let arrival: HistoryArrival
        /// The exchange was counted as dropped before, because it is incomplete.
        let isCounted: Bool
        let isConsentGranted: @Sendable () -> Bool
        /// `false` without consent, or once the history was erased. Reads the file of the epoch, which may block.
        let isWanted: @Sendable () -> Bool
        /// Runs exactly once on the queue of the writer, with the ID of the record or `nil` when there is none.
        let completion: @Sendable (UUID?) -> Void
        let byteCount: Int
        fileprivate(set) var isStarted = false

        init(
            message: HTTP.MessageContainer,
            arrival: HistoryArrival,
            isCounted: Bool,
            isConsentGranted: @escaping @Sendable () -> Bool,
            isWanted: @escaping @Sendable () -> Bool,
            completion: @escaping @Sendable (UUID?) -> Void,
        ) {
            self.message = message
            self.arrival = arrival
            self.isCounted = isCounted
            self.isConsentGranted = isConsentGranted
            self.isWanted = isWanted
            self.completion = completion
            byteCount = message.request.storedByteCount + message.response.storedByteCount
        }
    }

    private struct State {
        var saves: [Int: Save] = [:]
        /// The ones that did not start, oldest first. An abandoned one stays here until it is its turn.
        var waitingIDs: Deque<Int> = []
        var nextID = 0
        var lockDeadline: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// When saving has to give up waiting for the lock of the history. `nil` until `close(lockDeadline:)`.
    var lockDeadline: ContinuousClock.Instant? { state.withLock { $0.lockDeadline } }

    /// Returns `false` without submitting anything once this is closed.
    /// - Parameter submit: Must not block. Called before anything else can close this, so a drain waits for it too.
    func add(_ save: Save, submit: () -> Void) -> Bool {
        state.withLockUnchecked { state in
            guard state.lockDeadline == nil else { return false }
            state.nextID += 1
            var save = save
            save.id = state.nextID
            state.saves[save.id] = save
            state.waitingIDs.append(save.id)
            submit()
            return true
        }
    }

    /// Starts the oldest ones that wait, at most `limit` and not more than `maxBytes` together, but always one if there is any.
    func start(limit: Int, maxBytes: Int) -> [Save] {
        state.withLock { state in
            var started: [Save] = []
            var bytes = 0
            while started.count < limit, let id = state.waitingIDs.first {
                if let save = state.saves[id] {
                    bytes += save.byteCount
                    guard started.isEmpty || bytes <= maxBytes else { break }
                    state.saves[id]?.isStarted = true
                    started.append(save)
                }
                state.waitingIDs.removeFirst()
            }
            return started
        }
    }

    /// `false` when it was abandoned or finished meanwhile and must not be saved any more.
    func isPending(_ id: Int) -> Bool {
        state.withLock { $0.saves[id] != nil }
    }

    /// `false` when it was abandoned or finished before.
    @discardableResult
    func finish(_ id: Int) -> Bool {
        state.withLock { $0.saves.removeValue(forKey: id) != nil }
    }

    /// Accepts nothing from now on. Closing again never extends the deadline.
    func close(lockDeadline: ContinuousClock.Instant) {
        state.withLock { $0.lockDeadline = min($0.lockDeadline ?? lockDeadline, lockDeadline) }
    }

    /// Takes out the ones that did not start, or all of them. Only those that did are completed by whoever started them.
    func abandon(includingStarted: Bool) -> [Save] {
        state.withLock { state in
            let abandoned = state.saves.values.filter { includingStarted || !$0.isStarted }
            for save in abandoned {
                state.saves[save.id] = nil
            }
            return abandoned.sorted { $0.id < $1.id }
        }
    }
}
