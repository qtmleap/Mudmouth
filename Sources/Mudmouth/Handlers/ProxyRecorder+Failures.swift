//
//  ProxyRecorder+Failures.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

public extension ProxyRecorder {
    static let maxRecentFailures = CaptureFailureLog.maxFailures

    /// The latest exchanges of captured hosts that never completed, oldest first. Empty when there were none yet or they
    /// were erased. Throws when they cannot be read or are damaged, so that this is not mistaken for no failures, and
    /// `SharedStoreLockError.sharedContainerUnavailable` while the App Group container cannot be found.
    static func loadRecentFailures() throws -> [CaptureFailure] {
        try loadRecentFailures(in: .shared)
    }

    /// Like `loadRecentFailures()`, but also empty when the failures cannot be read.
    static func recentFailures() -> [CaptureFailure] {
        recentFailures(in: .shared)
    }

    /// Erases the failures for the app and the packet tunnel. Throws when they may still be there, which includes
    /// `SharedStoreLockError.sharedContainerUnavailable`, and `SharedStoreLockError.lockTimeout` when the other process
    /// did not release the lock within 5 seconds. The calling thread is blocked meanwhile.
    static func clearRecentFailures() throws {
        try clearRecentFailures(in: .shared, defaults: CaptureAuthorization.defaults)
    }
}

extension ProxyRecorder {
    /// App Group defaults key where earlier versions kept the failures. It is only erased.
    static let legacyFailuresKey = "mudmouth.recording.recentFailures"
    /// Failures are reported on the event loop forwarding traffic, which must not wait for the lock or write the log each time.
    static let failuresQueue = DispatchQueue(label: "jp.qleap.mudmouth.failures", qos: .utility)

    static func loadRecentFailures(in log: CaptureFailureLog) throws -> [CaptureFailure] {
        try log.read().failures
    }

    static func recentFailures(in log: CaptureFailureLog) -> [CaptureFailure] {
        (try? loadRecentFailures(in: log)) ?? []
    }

    /// The caller only reads the small marker file, without a lock: a clear of either process before the failure is written
    /// still covers it, and one before it happened does not, see `CaptureFailureLog`. Only the first failure ever writes that
    /// file, or adds an epoch to the files of an earlier version if the lock is free.
    /// Failures that arrive before the flush ends are written by it, so a taken lock is never waited for once per failure.
    static func addFailure(_ failure: CaptureFailure, in log: CaptureFailureLog) {
        guard log.pending.add(failure, latestClear: try? log.latestClear()) else { return }
        let notifier = HistoryChangeNotifier.shared
        failuresQueue.async { flushFailures(of: log, notifier: notifier) }
    }

    /// Writes what is pending now instead of after the cooldown. Returns once that is done, or at `deadline`. Failures that
    /// could not be written until `lockDeadline` stay pending, for as long as the process lives.
    static func drainFailures(
        in log: CaptureFailureLog, lockDeadline: ContinuousClock.Instant, deadline: ContinuousClock.Instant,
    ) async {
        guard log.pending.isBusy else { return }
        let notifier = HistoryChangeNotifier.shared
        // The log is shared with the other runs of the tunnel. One that is ending too keeps its own deadline, and one that
        // goes on must not be cut short afterwards.
        let drain = log.pending.beginDrain(until: lockDeadline)
        defer { log.pending.endDrain(drain) }
        // A retry that is scheduled already finds nothing left to do.
        failuresQueue.async { flushFailures(of: log, notifier: notifier) }
        _ = await failuresQueue.finishesPendingWork(by: deadline)
    }

    private static func flushFailures(of log: CaptureFailureLog, notifier: HistoryChangeNotifier) {
        while let failures = log.pending.take() {
            do {
                if try log.append(failures) {
                    notifier.historyDidChange()
                }
            } catch SharedStoreLockError.lockTimeout {
                log.pending.putBack(failures, isRetrying: true)
                failuresQueue.asyncAfter(deadline: .now() + (log.contentionCooldown / .seconds(1))) {
                    flushFailures(of: log, notifier: notifier)
                }
                return
            } catch {
                // For example no container, a file that cannot be read, a damaged marker or a drain that ran out of time.
                // Tried again with the next failure.
                log.pending.putBack(failures, isRetrying: false)
                return
            }
        }
    }

    static func clearRecentFailures(
        in log: CaptureFailureLog, defaults: UserDefaults, timeout: TimeInterval = CaptureFailureLog.lockTimeout,
    ) throws {
        let isLegacyErased = defaults.object(forKey: legacyFailuresKey) != nil
        defaults.removeObject(forKey: legacyFailuresKey)
        if try log.clear(timeout: timeout) || isLegacyErased {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }
}
