//
//  ProxyRecorder+Failures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

public extension ProxyRecorder {
    static let maxRecentFailures = CaptureFailureLog.maxFailures

    /// The latest exchanges of captured hosts that never completed, oldest first. Empty when they cannot be read.
    static func recentFailures() -> [CaptureFailure] {
        recentFailures(in: .shared)
    }

    /// Erases the failures for the app and the packet tunnel. Throws when they may still be there.
    static func clearRecentFailures() throws {
        try clearRecentFailures(in: .shared, defaults: CaptureAuthorization.defaults)
    }
}

extension ProxyRecorder {
    /// App Group defaults key where earlier versions kept the failures. It is only erased.
    static let legacyFailuresKey = "mudmouth.recording.recentFailures"
    /// Failures are reported on the event loop forwarding traffic, which must not wait for the lock or the disk.
    static let failuresQueue = DispatchQueue(label: "jp.qleap.mudmouth.failures", qos: .utility)

    static func recentFailures(in log: CaptureFailureLog) -> [CaptureFailure] {
        (try? log.read().failures) ?? []
    }

    static func addFailure(_ failure: CaptureFailure, in log: CaptureFailureLog) {
        // Read before the failure is queued, so that a clear in the meantime covers it.
        guard let generation = try? log.read().clearGeneration else { return }
        let notifier = HistoryChangeNotifier.shared
        failuresQueue.async {
            if (try? log.append(failure, generation: generation)) == true {
                notifier.historyDidChange()
            }
        }
    }

    static func clearRecentFailures(in log: CaptureFailureLog, defaults: UserDefaults) throws {
        let isLegacyErased = defaults.object(forKey: legacyFailuresKey) != nil
        defaults.removeObject(forKey: legacyFailuresKey)
        if try log.clear() || isLegacyErased {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }
}
