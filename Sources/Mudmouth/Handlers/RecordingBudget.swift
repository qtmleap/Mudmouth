//
//  RecordingBudget.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import os

/// Limits what is held in memory for recording, from the first byte of an exchange until it was saved or given up.
/// Saving runs on a queue of its own while traffic keeps arriving on the event loop, so without a limit many large bodies
/// or a slow store would exhaust the small memory limit of the tunnel.
final class RecordingBudget: Sendable {
    /// Finished exchanges that wait to be saved. Unfinished ones are only limited by their bytes. High enough for a burst of
    /// small exchanges while the store is slow; larger ones reach `maxBytes` first.
    static let maxExchanges = 256
    static let maxBytes = 16 * 1_024 * 1_024
    /// Charged once for each exchange in addition to its headers and bodies, so that many tiny ones are not almost free.
    static let exchangeOverhead = 2_048

    /// What one exchange holds. Everything is returned by `release()`, or at the latest when the last reference is gone.
    final class Reservation: Sendable {
        private let budget: RecordingBudget
        // Only accessed while the budget is locked.
        fileprivate nonisolated(unsafe) var bytes = 0
        fileprivate nonisolated(unsafe) var isCharged = false
        fileprivate nonisolated(unsafe) var isQueued = false
        fileprivate nonisolated(unsafe) var isReleased = false
        fileprivate nonisolated(unsafe) var refusals = 0

        fileprivate init(budget: RecordingBudget) {
            self.budget = budget
        }

        deinit {
            release()
        }

        /// `false` when the bytes do not fit and must not be kept. The first ones have to fit together with the overhead.
        func add(bytes: Int) -> Bool {
            budget.add(bytes, to: self)
        }

        /// Call once the exchange is finished. `false` when too many are waiting already and it must be dropped.
        func enqueue() -> Bool {
            budget.enqueue(self)
        }

        func release() {
            budget.release(self)
        }
    }

    private struct State {
        var exchanges = 0
        var bytes = 0
        var refusals = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let maxExchanges: Int
    private let maxBytes: Int
    private let exchangeOverhead: Int

    init(
        maxExchanges: Int = RecordingBudget.maxExchanges,
        maxBytes: Int = RecordingBudget.maxBytes,
        exchangeOverhead: Int = RecordingBudget.exchangeOverhead,
    ) {
        self.maxExchanges = maxExchanges
        self.maxBytes = maxBytes
        self.exchangeOverhead = exchangeOverhead
    }

    var pendingExchanges: Int {
        state.withLock { $0.exchanges }
    }

    var retainedBytes: Int {
        state.withLock { $0.bytes }
    }

    /// Holds nothing yet.
    func makeReservation() -> Reservation {
        .init(budget: self)
    }

    /// Whether another finished exchange was dropped after this one was queued.
    func hasRefused(since reservation: Reservation) -> Bool {
        state.withLock { $0.refusals != reservation.refusals }
    }

    private func add(_ bytes: Int, to reservation: Reservation) -> Bool {
        state.withLock { state in
            let bytes = bytes + (reservation.isCharged ? 0 : exchangeOverhead)
            guard !reservation.isReleased, bytes <= maxBytes - state.bytes else { return false }
            reservation.isCharged = true
            state.bytes += bytes
            reservation.bytes += bytes
            return true
        }
    }

    private func enqueue(_ reservation: Reservation) -> Bool {
        state.withLock { state in
            guard !reservation.isReleased, !reservation.isQueued, state.exchanges < maxExchanges else {
                state.refusals += 1
                return false
            }
            state.exchanges += 1
            reservation.isQueued = true
            reservation.refusals = state.refusals
            return true
        }
    }

    private func release(_ reservation: Reservation) {
        state.withLock { state in
            guard !reservation.isReleased else { return }
            reservation.isReleased = true
            state.bytes -= reservation.bytes
            state.exchanges -= reservation.isQueued ? 1 : 0
        }
    }
}
