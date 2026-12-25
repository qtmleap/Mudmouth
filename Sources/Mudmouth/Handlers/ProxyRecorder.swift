//
//  ProxyRecorder.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import DequeModule
import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import SwiftData
import SwiftyLogger
import UserNotifications

/// Persists and notifies for the messages the lifecycle handler actually forwarded.
/// Lifecycle handling (`HTTPHookHandler`) and record persistence are deliberately separate.
public final class ProxyRecorder: NotificationHandler, HTTPExchangeObserving {
    /// App Group defaults key of the last reason an exchange could not be recorded.
    public static let recordingErrorKey = "mudmouth.recording.lastError"
    /// Darwin notification posted after an exchange was saved or the recording error changed, at most every 0.5 seconds.
    public static let historyDidChangeNotification = "jp.qleap.mudmouth.historyDidChange"

    private let options: [ProxyOption]
    /// Without an available store traffic is still forwarded, just not recorded.
    private let stores: RecordStoreProvider
    private let isConsentGranted: @Sendable () -> Bool
    /// One slot per outstanding exchange, in FIFO order. `nil` keeps the association for a hostless request
    /// or one that must not be recorded, so later responses never pair with the wrong request.
    private var queues: Deque<HTTP.MessageContainer?> = []

    /// Records kept for each host. Older ones are deleted when a new exchange is saved.
    static let maxRecordsPerHost = 500
    /// Bounds the work done for one exchange when an existing history is far over the limit.
    static let maxPrunedPerSave = 32
    /// Header and body bytes kept across all hosts. The oldest records are deleted beyond it.
    static let maxTotalRecordedBytes = 256 * 1_024 * 1_024

    init(
        options: [ProxyOption] = [], stores: RecordStoreProvider,
        isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
    ) {
        self.options = options
        self.stores = stores
        self.isConsentGranted = isConsentGranted
    }

    private func captureOption(for host: String) -> ProxyOption? {
        options.first { $0.capture && $0.host == host }
    }

    public func requestHead(_ head: HTTPRequestHead) {
        guard isConsentGranted(), let host = head.host, captureOption(for: host) != nil, stores.prepare() else {
            queues.append(nil)
            return
        }
        queues.append(.init(request: .init(head: head)))
    }

    public func requestBody(_ buffer: ByteBuffer) {
        queues.last??.request.add(buffer)
    }

    public func responseHead(_ head: HTTPResponseHead) {
        if let first = queues.first, var queue = first {
            queue.response = .init(head: head)
            queues[0] = queue
        }
    }

    public func responseBody(_ buffer: ByteBuffer) {
        if let first = queues.first, var message = first {
            message.response?.add(buffer)
            queues[0] = message
        }
    }

    public func responseEnd() {
        guard let pending = finishExchange() else { return }
        persist(pending)
    }

    /// Pops synchronously (FIFO), but persists only once the forwarded end was actually written.
    public func responseEnd(written: EventLoopFuture<Void>) {
        guard let pending = finishExchange() else { return }
        written.whenComplete { [self] result in
            switch result {
                case .success:
                    persist(pending)
                case .failure:
                    stores.budget.release(pending.reservation)
                    recordFailure(host: pending.message.request.host, reason: HTTPExchangeFailureReason.aborted.rawValue)
            }
        }
    }

    public func exchangeFailed(host: String, reason: String) {
        // The connection is closing, so none of the outstanding exchanges can complete any more.
        queues.removeAll()
        recordFailure(host: host, reason: reason)
    }

    /// Only hosts selected for capture are kept, and nothing once the consent was withdrawn. The selected host is stored
    /// rather than the given one, which may come from an untrusted `Host` header.
    private func recordFailure(host: String, reason: String) {
        guard isConsentGranted(),
              let option = options.first(where: { $0.capture && $0.host.lowercased() == host.lowercased() }) else { return }
        Self.addFailure(.init(host: option.host.lowercased(), reason: reason), in: stores.defaults)
    }

    private struct PendingRecord {
        let message: HTTP.MessageContainer
        let reservation: RecordingBudget.Reservation
    }

    /// Takes the oldest exchange out of the queue. `nil` when it is not recorded, or dropped because too many are waiting.
    private func finishExchange() -> PendingRecord? {
        guard let slot = queues.popFirst(), let message = slot, let response = message.response else { return nil }
        guard let reservation = stores.budget.reserve(bytes: message.request.storedByteCount + response.storedByteCount) else {
            Self.setRecordingError(.overloaded, in: stores.defaults)
            return nil
        }
        return .init(message: message, reservation: reservation)
    }

    private func persist(_ pending: PendingRecord) {
        let (message, reservation) = (pending.message, pending.reservation)
        guard isConsentGranted(), let option = captureOption(for: message.request.host), let store = stores.storeOrFlag() else {
            stores.budget.release(reservation)
            return
        }
        Task { @MainActor [isConsentGranted, stores] in
            let recordID = isConsentGranted() ? store.save(message)?.uuidString : nil
            stores.budget.release(reservation)
            // Saving cleared the error, but this exchange was already waiting when a later one was dropped.
            if stores.budget.hasRefused(since: reservation), Self.lastRecordingError(in: stores.defaults) == nil {
                Self.setRecordingError(.overloaded, in: stores.defaults)
            }
            guard let recordID, isConsentGranted(), option.notify,
                  let path = URL(string: message.request.path)?.path,
                  option.targets(keyPath: \.notify).contains(path) else { return }
            // A separate task, so that the bodies are not kept in memory until the notification was added.
            Task { await Self.notify(recordID: recordID, isConsentGranted: isConsentGranted) }
        }
    }

    @MainActor
    private static func notify(recordID: String, isConsentGranted: @Sendable () -> Bool) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard isConsentGranted(), settings.authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("UNNOTIFICATION_REQUEST_TITLE", bundle: .module, comment: "")
        content.body = NSLocalizedString("UNNOTIFICATION_REQUEST_BODY", bundle: .module, comment: "")
        content.userInfo = ["recordID": recordID]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        try? await center.add(UNNotificationRequest(identifier: recordID, content: content, trigger: trigger))
        if !isConsentGranted() {
            center.removePendingNotificationRequests(withIdentifiers: [recordID])
            center.removeDeliveredNotifications(withIdentifiers: [recordID])
        }
    }
}

// MARK: - Recording status

public extension ProxyRecorder {
    /// Why recording does not work as expected: a fixed category that never contains captured data. An exchange was not
    /// recorded, or (`retention_failed`) old records could not be deleted. `nil` once an exchange was recorded without
    /// a problem again.
    static func lastRecordingError() -> String? {
        lastRecordingError(in: CaptureAuthorization.defaults)
    }

    static func clearRecordingError() {
        clearRecordingError(in: CaptureAuthorization.defaults)
    }
}

extension ProxyRecorder {
    enum RecordingError: String {
        case storeUnavailable = "store_unavailable"
        case fetchFailed = "fetch_failed"
        case saveFailed = "save_failed"
        /// Exchanges arrived faster than they could be saved, so some were dropped.
        case overloaded = "recording_overloaded"
        /// The exchange was saved, but the history could not be kept within its limits.
        case retentionFailed = "retention_failed"
    }

    static func lastRecordingError(in defaults: UserDefaults) -> String? {
        defaults.string(forKey: recordingErrorKey)
    }

    static func setRecordingError(_ error: RecordingError, in defaults: UserDefaults) {
        // Called for every skipped exchange, so avoid writing the same reason again.
        if lastRecordingError(in: defaults) != error.rawValue {
            defaults.set(error.rawValue, forKey: recordingErrorKey)
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }

    static func clearRecordingError(in defaults: UserDefaults) {
        // Called for every recorded exchange, so avoid writing when there is nothing to clear.
        if defaults.object(forKey: recordingErrorKey) != nil {
            defaults.removeObject(forKey: recordingErrorKey)
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }
}

// MARK: - History limits

extension ProxyRecorder {
    /// Deletes the oldest records of a host beyond `limit`, at most `batch` of them.
    static func pruneHistory(
        forHost host: String,
        keeping limit: Int = maxRecordsPerHost,
        batch: Int = maxPrunedPerSave,
        in context: ModelContext,
    ) throws {
        let predicate = #Predicate<Record> { $0.request.host == host }
        let excess = try context.fetchCount(FetchDescriptor<Record>(predicate: predicate)) - limit
        guard excess > 0 else { return }
        var descriptor = FetchDescriptor<Record>(predicate: predicate, sortBy: [SortDescriptor(\Record.capturedAt)])
        descriptor.fetchLimit = min(excess, batch)
        for record in try context.fetch(descriptor) {
            try delete(record, in: context)
        }
    }

    /// Deletes the oldest records of any host until `bytes` are freed, at most `batch` of them. Returns the freed bytes.
    static func pruneOldest(
        freeing bytes: Int,
        batch: Int = maxPrunedPerSave,
        in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() },
    ) throws -> Int {
        var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\Record.capturedAt)])
        descriptor.fetchLimit = batch
        var freed = 0
        var hosts: Set<String> = []
        for record in try context.fetch(descriptor) {
            guard freed < bytes else { break }
            freed += record.storedByteCount
            hosts.insert(record.request.host)
            try delete(record, in: context, save: save)
        }
        // Unlike the limit of one host, this one can remove everything a host had.
        for host in hosts where try context.fetchCount(FetchDescriptor<Record>(predicate: #Predicate { $0.request.host == host })) == 0 {
            for group in try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })) {
                context.delete(group)
            }
        }
        try save(context)
        return freed
    }

    /// Sums the stored sizes only; no message is loaded.
    static func totalRecordedBytes(in context: ModelContext) throws -> Int {
        var descriptor = FetchDescriptor<Record>()
        descriptor.propertiesToFetch = [\.storedByteCount]
        return try context.fetch(descriptor).reduce(0) { $0 + $1.storedByteCount }
    }

    /// Records saved by older versions have no size yet. Measuring loads their bodies, so only a few are done at a time.
    /// Returns the bytes that were found, or `nil` when no such record is left.
    static func measureLegacyRecords(batch: Int = 4, in context: ModelContext) throws -> Int? {
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.storedByteCount == 0 })
        descriptor.fetchLimit = batch
        let records = try context.fetch(descriptor)
        guard !records.isEmpty else { return nil }
        for record in records {
            record.storedByteCount = max(1, record.request.storedByteCount + record.response.storedByteCount)
            record.cachedStatusCode = Int(record.response.code)
            record.cachedStatusPhrase = record.response.phrase
        }
        try context.save()
        return records.reduce(0) { $0 + $1.storedByteCount }
    }

    private static func delete(
        _ record: Record, in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() },
    ) throws {
        // Delete the messages explicitly too: they hold the captured secrets and must not be orphaned.
        let (request, response) = (record.request, record.response)
        // Load them first. SwiftData aborts the process when a failed deletion of an object that was never loaded is
        // rolled back ("Unexpected backing data for snapshot creation").
        _ = (request.id, response.id)
        context.delete(record)
        context.delete(request)
        context.delete(response)
        // Deleting loads both bodies, so save each one to avoid holding several in memory.
        try save(context)
    }
}
