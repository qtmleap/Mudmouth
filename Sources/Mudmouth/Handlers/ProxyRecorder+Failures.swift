//
//  ProxyRecorder+Failures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

public extension ProxyRecorder {
    /// App Group defaults key of the latest exchanges that never completed.
    static let recentFailuresKey = "mudmouth.recording.recentFailures"
    static let maxRecentFailures = 50

    /// The latest exchanges of captured hosts that never completed, oldest first.
    static func recentFailures() -> [CaptureFailure] {
        recentFailures(in: CaptureAuthorization.defaults)
    }

    static func clearRecentFailures() {
        clearRecentFailures(in: CaptureAuthorization.defaults)
    }
}

extension ProxyRecorder {
    /// Adding reads the list first, so two connections must not do it at the same time.
    private static let failuresLock = OSAllocatedUnfairLock()

    static func recentFailures(in defaults: UserDefaults) -> [CaptureFailure] {
        guard let data = defaults.data(forKey: recentFailuresKey) else { return [] }
        return (try? JSONDecoder().decode([CaptureFailure].self, from: data)) ?? []
    }

    static func addFailure(_ failure: CaptureFailure, in defaults: UserDefaults) {
        let isSaved = failuresLock.withLockUnchecked {
            let failures = (recentFailures(in: defaults) + [failure]).suffix(maxRecentFailures)
            guard let data = try? JSONEncoder().encode(Array(failures)) else { return false }
            defaults.set(data, forKey: recentFailuresKey)
            return true
        }
        if isSaved {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }

    static func clearRecentFailures(in defaults: UserDefaults) {
        let isCleared = failuresLock.withLockUnchecked {
            guard defaults.object(forKey: recentFailuresKey) != nil else { return false }
            defaults.removeObject(forKey: recentFailuresKey)
            return true
        }
        if isCleared {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }
}
