//
//  RecordStore.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

/// Writes captured exchanges and keeps the history within its limits. Shared by every connection of one tunnel run.
@MainActor
final class RecordStore {
    /// The steps whose failure must be handled, replaceable so tests can fail them.
    struct Operations: Sendable {
        var findGroup: @MainActor (String, ModelContext) throws -> RecordGroup? = { host, context in
            try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }

        var save: @MainActor (ModelContext) throws -> Void = { try $0.save() }

        /// Returns whether the host is still over its limit afterwards.
        var pruneHost: @MainActor (String, ModelContext) throws -> Bool = { host, context in
            try ProxyRecorder.pruneHistory(forHost: host, in: context)
        }
    }

    nonisolated let container: ModelContainer
    /// `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults
    private let operations: Operations
    private let maxTotalBytes: Int
    private let lockURL: URL?
    /// Seconds to wait for the lock. The wait blocks the main actor, which stopping the tunnel needs as well, so it must end
    /// even when the holder of the lock never finishes.
    private let lockTimeout: TimeInterval
    private let followUpDelay: Duration
    private var followUp: Task<Void, Never>?
    /// Not reduced by deletions made elsewhere (host limit, the app), so it is recounted before pruning.
    private var estimatedBytes: Int?
    private var hasUnmeasuredRecords = true
    /// Hosts whose history is not known to be within its limit. One stays here until pruning it succeeded, so that
    /// an exchange of another host cannot hide the failure.
    private var unprunedHosts: Set<String> = []

    nonisolated init(
        container: ModelContainer,
        defaults: UserDefaults = CaptureAuthorization.defaults,
        maxTotalBytes: Int = ProxyRecorder.maxTotalRecordedBytes,
        operations: Operations = .init(),
        lockURL: URL? = nil,
        lockTimeout: TimeInterval = 5.0,
        followUpDelay: Duration = .milliseconds(50),
    ) {
        self.followUpDelay = followUpDelay
        self.container = container
        self.defaults = defaults
        self.maxTotalBytes = maxTotalBytes
        self.operations = operations
        self.lockURL = lockURL
        self.lockTimeout = lockTimeout
    }

    /// `nil` when the history cannot be opened: the tunnel then forwards traffic without recording it.
    nonisolated static func shared(
        defaults: UserDefaults = CaptureAuthorization.defaults,
        open: () throws -> ModelContainer = ModelContainer.openShared,
    ) -> RecordStore? {
        do {
            return try RecordStore(container: open(), defaults: defaults)
        } catch {
            ProxyRecorder.setRecordingError(.storeUnavailable, in: defaults)
            return nil
        }
    }

    /// Saves one exchange and returns its record ID, or `nil` after flagging why it was not recorded. An exchange is lost
    /// when the lock stays taken for longer than `lockTimeout`.
    func save(_ message: HTTP.MessageContainer) -> UUID? {
        let host = message.request.host
        let bytes = message.request.storedByteCount + message.response.storedByteCount
        do {
            // Covers pruning too: the app may be deleting the same oldest records.
            let saved = try SharedStoreLock.withLock(lockURL: lockURL, timeout: lockTimeout) {
                saveLocked(message).map { id in
                    unprunedHosts.insert(host)
                    return (id: id, retention: enforceLimits(adding: bytes))
                }
            }
            guard let (id, retention) = saved else { return nil }
            if retention.isFailed {
                ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            } else {
                ProxyRecorder.clearRecordingError(in: defaults)
            }
            if retention.hasMore {
                scheduleFollowUp()
            }
            HistoryChangeNotifier.shared.historyDidChange()
            return id
        } catch {
            ProxyRecorder.setRecordingError(.saveFailed, in: defaults)
            return nil
        }
    }

    private func saveLocked(_ message: HTTP.MessageContainer) -> UUID? {
        let context = container.mainContext
        let host = message.request.host
        let group: RecordGroup?
        do {
            group = try operations.findGroup(host, context)
        } catch {
            // Not the same as a missing group: inserting one now could duplicate or replace the existing history.
            ProxyRecorder.setRecordingError(.fetchFailed, in: defaults)
            return nil
        }
        let record = Record(container: message)
        let id = record.id
        context.insert(record)
        if let group {
            group.records.append(record)
        } else {
            context.insert(RecordGroup(host: host, records: [record]))
        }
        do {
            try operations.save(context)
        } catch {
            // Otherwise the rejected objects stay pending and fail every later save as well.
            context.rollback()
            ProxyRecorder.setRecordingError(.saveFailed, in: defaults)
            return nil
        }
        return id
    }

    private struct Retention {
        /// A limit could not be applied. The new record is already saved, so this is not a lost exchange: it is reported
        /// separately and retried with the next one.
        var isFailed = false
        /// A limit is still exceeded after deleting as much as one pass may, or it is unknown whether it is, because
        /// records of older versions are not measured yet.
        var hasMore = false
    }

    /// One pass over every limit. A failing step does not stop the others.
    private func enforceLimits(adding bytes: Int) -> Retention {
        var retention = Retention()
        for host in unprunedHosts {
            guard let hasMore = prune({ try operations.pruneHost(host, $0) }) else {
                retention.isFailed = true
                continue
            }
            if hasMore {
                retention.hasMore = true
            } else {
                unprunedHosts.remove(host)
            }
        }
        if let hasMore = prune({ try enforceTotalLimit(adding: bytes, in: $0) }) {
            retention.hasMore = retention.hasMore || hasMore
        } else {
            retention.isFailed = true
            estimatedBytes = nil
        }
        return retention
    }

    /// Continues until every limit is met, even if no further exchange arrives. The lock is free between two passes, so
    /// the app is not kept waiting. This ends, because more is only expected after a pass that deleted or measured something.
    /// A pass that fails or cannot get the lock in time also ends it, and the next exchange tries again.
    private func scheduleFollowUp() {
        guard followUp == nil else { return }
        followUp = Task { [weak self, followUpDelay] in
            repeat {
                try? await Task.sleep(for: followUpDelay)
            } while self?.runFollowUp() == true
            self?.followUp = nil
        }
    }

    /// Returns whether another pass is needed.
    private func runFollowUp() -> Bool {
        do {
            let retention = try SharedStoreLock.withLock(lockURL: lockURL, timeout: lockTimeout) { enforceLimits(adding: 0) }
            if retention.isFailed {
                ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            }
            HistoryChangeNotifier.shared.historyDidChange()
            return retention.hasMore
        } catch {
            ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            return false
        }
    }

    /// Runs one step, or rolls it back and returns `nil` when it fails. It must use the context the records were saved with:
    /// SwiftData aborts the process when a context still knows a group that another context of the same container deleted.
    private func prune(_ step: (ModelContext) throws -> Bool) -> Bool? {
        let context = container.mainContext
        do {
            return try step(context)
        } catch {
            context.rollback()
            return nil
        }
    }

    /// Returns whether the history is still over its limit afterwards, or may be because not every record is measured yet.
    private func enforceTotalLimit(adding bytes: Int, in context: ModelContext) throws -> Bool {
        var added = bytes
        if hasUnmeasuredRecords {
            let measured = try ProxyRecorder.measureLegacyRecords(in: context)
            hasUnmeasuredRecords = measured != nil
            added += measured ?? 0
        }
        let estimate = try estimatedBytes.map { $0 + added } ?? ProxyRecorder.totalRecordedBytes(in: context)
        estimatedBytes = estimate
        guard estimate > maxTotalBytes else { return hasUnmeasuredRecords }
        let total = try ProxyRecorder.totalRecordedBytes(in: context)
        guard total > maxTotalBytes else {
            estimatedBytes = total
            return hasUnmeasuredRecords
        }
        // Leave some headroom, so a full history is not recounted for every exchange.
        let target = maxTotalBytes - maxTotalBytes / 8
        let freed = try ProxyRecorder.pruneOldest(freeing: total - target, in: context, save: operations.save)
        estimatedBytes = total - freed.bytes
        return hasUnmeasuredRecords || (freed.records > 0 && total - freed.bytes > maxTotalBytes)
    }
}
