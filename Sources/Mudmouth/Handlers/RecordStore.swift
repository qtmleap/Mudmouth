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

        var pruneHost: @MainActor (String, ModelContext) throws -> Void = { host, context in
            try ProxyRecorder.pruneHistory(forHost: host, in: context)
        }
    }

    nonisolated let container: ModelContainer
    /// `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults
    private let operations: Operations
    private let maxTotalBytes: Int
    private let lockURL: URL?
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
    ) {
        self.container = container
        self.defaults = defaults
        self.maxTotalBytes = maxTotalBytes
        self.operations = operations
        self.lockURL = lockURL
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

    /// Saves one exchange and returns its record ID, or `nil` after flagging why it was not recorded.
    func save(_ message: HTTP.MessageContainer) -> UUID? {
        let host = message.request.host
        let bytes = message.request.storedByteCount + message.response.storedByteCount
        do {
            // Covers pruning too: the app may be deleting the same oldest records.
            let saved = try SharedStoreLock.withLock(lockURL: lockURL) {
                saveLocked(message).map { (id: $0, isRetained: enforceLimits(savedHost: host, bytes: bytes)) }
            }
            guard let (id, isRetained) = saved else { return nil }
            if isRetained {
                ProxyRecorder.clearRecordingError(in: defaults)
            } else {
                ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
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

    /// Returns whether every limit could be applied. The new record is already saved, so a failure is not a lost
    /// exchange: it is reported separately and retried with the next one. A failing step does not stop the others.
    private func enforceLimits(savedHost host: String, bytes: Int) -> Bool {
        unprunedHosts.insert(host)
        for host in unprunedHosts where prune({ try operations.pruneHost(host, $0) }) {
            unprunedHosts.remove(host)
        }
        let isTotalEnforced = prune { try enforceTotalLimit(adding: bytes, in: $0) }
        if !isTotalEnforced {
            estimatedBytes = nil
        }
        return isTotalEnforced && unprunedHosts.isEmpty
    }

    /// Runs one step and rolls it back when it fails. It must use the context the records were saved with: SwiftData aborts
    /// the process when a context still knows a group that another context of the same container deleted.
    private func prune(_ step: (ModelContext) throws -> Void) -> Bool {
        let context = container.mainContext
        do {
            try step(context)
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    private func enforceTotalLimit(adding bytes: Int, in context: ModelContext) throws {
        var added = bytes
        if hasUnmeasuredRecords {
            let measured = try ProxyRecorder.measureLegacyRecords(in: context)
            hasUnmeasuredRecords = measured != nil
            added += measured ?? 0
        }
        let estimate = try estimatedBytes.map { $0 + added } ?? ProxyRecorder.totalRecordedBytes(in: context)
        estimatedBytes = estimate
        guard estimate > maxTotalBytes else { return }
        let total = try ProxyRecorder.totalRecordedBytes(in: context)
        guard total > maxTotalBytes else {
            estimatedBytes = total
            return
        }
        // Leave some headroom, so a full history is not recounted for every exchange.
        let target = maxTotalBytes - maxTotalBytes / 8
        estimatedBytes = try total - ProxyRecorder.pruneOldest(freeing: total - target, in: context, save: operations.save)
    }
}
