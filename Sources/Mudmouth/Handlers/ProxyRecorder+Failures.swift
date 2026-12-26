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
    /// - Parameter shouldCancel: Asked on the calling thread about every 10 milliseconds while it waits, and once more right
    ///   before the first change. Once it returns `true`, `SharedStoreLockError.cancelled` is thrown without erasing
    ///   anything. It is not asked any more after that, so that the failures are never erased only in part.
    static func clearRecentFailures(shouldCancel: (() -> Bool)? = nil) throws {
        try clearRecentFailures(in: .shared, defaults: CaptureAuthorization.defaults, shouldCancel: shouldCancel)
    }
}

extension ProxyRecorder {
    /// App Group defaults key where earlier versions kept the failures. It is only erased.
    static let legacyFailuresKey = "mudmouth.recording.recentFailures"
    /// Failures are reported on the event loop forwarding traffic, which must not wait for the files or their lock, so
    /// everything it needs them for happens here.
    static let failuresQueue = DispatchQueue(label: "jp.qleap.mudmouth.failures", qos: .utility)

    static func loadRecentFailures(in log: CaptureFailureLog) throws -> [CaptureFailure] {
        try log.read().failures
    }

    static func recentFailures(in log: CaptureFailureLog) -> [CaptureFailure] {
        (try? loadRecentFailures(in: log)) ?? []
    }

    /// Reads the latest clear in the background. A failure that happens before there is any cannot be told from one that was
    /// erased, so call this before the proxy accepts connections.
    static func prepareFailures(in log: CaptureFailureLog) {
        guard log.pending.beginFlush() else { return }
        scheduleFlush(of: log)
    }

    /// The caller only uses memory, because it is the event loop: a clear of either process before the failure is written still
    /// covers it, and one before it happened does not, see `CaptureFailureLog`.
    /// Failures that arrive before the flush ends are written by it, so neither a taken lock nor a disk that does not answer is
    /// ever waited for once per failure.
    static func addFailure(_ failure: CaptureFailure, in log: CaptureFailureLog) {
        guard log.pending.add(failure) else { return }
        scheduleFlush(of: log)
    }

    private static func scheduleFlush(of log: CaptureFailureLog) {
        let notifier = HistoryChangeNotifier.shared
        failuresQueue.async { flushFailures(of: log, notifier: notifier) }
    }

    /// Writes what is pending now instead of after the cooldown. Returns once that is done, or at `deadline`. Failures that
    /// could not be written until `lockDeadline` stay pending, for as long as the process lives.
    static func drainFailures(
        in log: CaptureFailureLog, lockDeadline: ContinuousClock.Instant, deadline: ContinuousClock.Instant,
    ) async {
        guard log.pending.isBusy else { return }
        // The log is shared with the other runs of the tunnel. One that is ending too keeps its own deadline, and one that
        // goes on must not be cut short afterwards.
        let drain = log.pending.beginDrain(until: lockDeadline)
        defer { log.pending.endDrain(drain) }
        // A retry that is scheduled already finds nothing left to do.
        scheduleFlush(of: log)
        _ = await failuresQueue.finishesPendingWork(by: deadline)
    }

    private static func flushFailures(of log: CaptureFailureLog, notifier: HistoryChangeNotifier) {
        if log.pending.latestClear.clearEpoch == nil {
            // Without the lock, which may stay taken: the sooner an epoch starts, the fewer failures it does not cover.
            _ = try? log.latestClear()
        }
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

    /// The failures of earlier versions go last, so that nothing is erased when the log could not be cleared.
    static func clearRecentFailures(
        in log: CaptureFailureLog, defaults: UserDefaults, timeout: TimeInterval = CaptureFailureLog.lockTimeout,
        shouldCancel: (() -> Bool)? = nil,
    ) throws {
        let isLogErased = try log.clear(timeout: timeout, shouldCancel: shouldCancel)
        let isLegacyErased = defaults.object(forKey: legacyFailuresKey) != nil
        defaults.removeObject(forKey: legacyFailuresKey)
        if isLogErased || isLegacyErased {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }
}
