//
//  RecordingBudget.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import os

/// Limits the exchanges that were forwarded but not saved yet. Saving runs on the main actor while traffic keeps
/// arriving on the event loop, so without a limit a slow store would exhaust the small memory limit of the tunnel.
final class RecordingBudget: Sendable {
    static let maxExchanges = 32
    static let maxBytes = 16 * 1_024 * 1_024

    /// Must be passed to `release(_:)` exactly once.
    struct Reservation: Sendable {
        fileprivate let bytes: Int
        fileprivate let refusals: Int
    }

    private struct State {
        var exchanges = 0
        var bytes = 0
        var refusals = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let maxExchanges: Int
    private let maxBytes: Int

    init(maxExchanges: Int = RecordingBudget.maxExchanges, maxBytes: Int = RecordingBudget.maxBytes) {
        self.maxExchanges = maxExchanges
        self.maxBytes = maxBytes
    }

    var pendingExchanges: Int {
        state.withLock { $0.exchanges }
    }

    /// `nil` when the exchange does not fit and must be dropped.
    func reserve(bytes: Int) -> Reservation? {
        state.withLock { state in
            guard state.exchanges < maxExchanges, bytes <= maxBytes - state.bytes else {
                state.refusals += 1
                return nil
            }
            state.exchanges += 1
            state.bytes += bytes
            return Reservation(bytes: bytes, refusals: state.refusals)
        }
    }

    func release(_ reservation: Reservation) {
        state.withLock { state in
            state.exchanges -= 1
            state.bytes -= reservation.bytes
        }
    }

    /// Whether another exchange was dropped after this one was accepted.
    func hasRefused(since reservation: Reservation) -> Bool {
        state.withLock { $0.refusals != reservation.refusals }
    }
}
