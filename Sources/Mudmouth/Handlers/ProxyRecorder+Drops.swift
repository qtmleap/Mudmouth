//
//  ProxyRecorder+Drops.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

/// Exchanges that were not recorded, or only in part: too much was waiting to be saved, or the history could not be
/// opened, read or written.
public struct DroppedExchangeSummary: Sendable, Equatable {
    /// Only the ones since the last `ProxyRecorder.acknowledgeDroppedExchanges()`.
    public let count: Int
    /// `nil` when `count` is zero.
    public let lastDropDate: Date?

    public init(count: Int, lastDropDate: Date?) {
        self.count = count
        self.lastDropDate = lastDropDate
    }
}

public extension ProxyRecorder {
    /// Unlike `lastRecordingError()`, which only tells whether recording works right now, a drop stays visible here after later exchanges were recorded.
    static func droppedExchangeSummary() -> DroppedExchangeSummary {
        droppedExchangeSummary(in: CaptureAuthorization.defaults)
    }

    /// Hides the drops so far. Later ones are reported again.
    static func acknowledgeDroppedExchanges() {
        acknowledgeDroppedExchanges(in: CaptureAuthorization.defaults)
    }
}

extension ProxyRecorder {
    // The tunnel only writes the first two and the app only the last one, so the processes never overwrite each other.
    static let droppedExchangeCountKey = "mudmouth.recording.droppedExchangeCount"
    static let lastDropDateKey = "mudmouth.recording.lastDropDate"
    static let acknowledgedDropCountKey = "mudmouth.recording.acknowledgedDropCount"

    /// Counting reads the total first, so two connections must not do it at the same time.
    private static let dropsLock = OSAllocatedUnfairLock()

    static func addDroppedExchange(at date: Date = .init(), in defaults: UserDefaults) {
        dropsLock.withLockUnchecked {
            defaults.set(date, forKey: lastDropDateKey)
            defaults.set(defaults.integer(forKey: droppedExchangeCountKey) + 1, forKey: droppedExchangeCountKey)
        }
        HistoryChangeNotifier.shared.historyDidChange()
    }

    static func droppedExchangeSummary(in defaults: UserDefaults) -> DroppedExchangeSummary {
        let unacknowledgedDrops = max(0, defaults.integer(forKey: droppedExchangeCountKey) - defaults.integer(forKey: acknowledgedDropCountKey))
        let lastDropDate = unacknowledgedDrops > 0 ? defaults.object(forKey: lastDropDateKey) as? Date : nil
        return .init(count: unacknowledgedDrops, lastDropDate: lastDropDate)
    }

    static func acknowledgeDroppedExchanges(in defaults: UserDefaults) {
        let total = defaults.integer(forKey: droppedExchangeCountKey)
        guard total != defaults.integer(forKey: acknowledgedDropCountKey) else { return }
        defaults.set(total, forKey: acknowledgedDropCountKey)
        HistoryChangeNotifier.shared.historyDidChange()
    }
}
