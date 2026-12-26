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
    /// Darwin notification posted after the history, the failures, the dropped exchanges or the recording error changed,
    /// at most every 0.5 seconds.
    public static let historyDidChangeNotification = "jp.qleap.mudmouth.historyDidChange"

    private let options: [ProxyOption]
    private let connectHost: () -> String?
    /// Without an available store traffic is still forwarded, just not recorded.
    private let stores: RecordStoreProvider
    private let isConsentGranted: @Sendable () -> Bool
    /// One slot per outstanding exchange, in FIFO order. `nil` keeps the association for a hostless request
    /// or one that must not be recorded, so later responses never pair with the wrong request.
    private var queues: Deque<PendingRecord?> = []

    /// An exchange with the budget it uses. Dropping it returns the budget, however the exchange ends.
    private struct PendingRecord {
        var message: HTTP.MessageContainer
        let reservation: RecordingBudget.Reservation
        /// Erasing the history from then on covers the exchange too, even while the request or its response is still on the way.
        let arrival: HistoryArrival
        /// A part of a body did not fit into the budget. Such an exchange is counted only once.
        var isIncomplete = false
    }

    /// Records kept for each host. Older ones are deleted when a new exchange is saved.
    static let maxRecordsPerHost = 500
    /// Bounds the work done at once when the history is far over a limit. The rest follows in further passes.
    static let maxPrunedPerSave = 32
    /// Header and body bytes kept across all hosts. The oldest records are deleted beyond it.
    static let maxTotalRecordedBytes = 256 * 1_024 * 1_024

    /// - Parameter connectHost: The authenticated CONNECT host. It takes precedence over the untrusted `Host` header and
    ///   is evaluated for every request, because the recorder of a connection is created before its CONNECT arrives.
    init(
        options: [ProxyOption] = [], connectHost: @autoclosure @escaping () -> String? = nil, stores: RecordStoreProvider,
        isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
    ) {
        self.options = options
        self.connectHost = connectHost
        self.stores = stores
        self.isConsentGranted = isConsentGranted
    }

    /// - Parameter host: In its canonical form.
    private func captureOption(for host: String) -> ProxyOption? {
        options.first { $0.capture && $0.host.lowercased() == host }
    }

    /// The host of a request that may be recorded.
    private func recordableHost(of head: HTTPRequestHead) -> String? {
        guard isConsentGranted(), let host = connectHost()?.canonicalHost ?? head.host, captureOption(for: host) != nil else { return nil }
        return host
    }

    /// Never waits for the disk, because every connection of the tunnel is served by the event loop this runs on.
    public func requestArrived(_ head: HTTPRequestHead) -> (any Sendable)? {
        recordableHost(of: head).map { _ in stores.epochs.arrival() }
    }

    /// For a request that is forwarded as soon as it arrives.
    public func requestHead(_ head: HTTPRequestHead) {
        requestHead(head, arrival: requestArrived(head))
    }

    /// - Parameter arrival: Without one, or without a known epoch, it is unknown which erasures cover the request, so it is not recorded.
    public func requestHead(_ head: HTTPRequestHead, arrival: (any Sendable)?) {
        guard let host = recordableHost(of: head), let arrival = arrival as? HistoryArrival, stores.prepare() else {
            queues.append(nil)
            return
        }
        guard arrival.epoch != nil else {
            queues.append(nil)
            Self.flagLostExchange(.saveFailed, in: stores.defaults)
            return
        }
        let request = HTTP.Request(head: head, host: host)
        let reservation = stores.budget.makeReservation()
        guard reservation.add(bytes: request.storedByteCount) else {
            queues.append(nil)
            dropExchange()
            return
        }
        queues.append(.init(message: .init(request: request), reservation: reservation, arrival: arrival))
    }

    public func requestBody(_ buffer: ByteBuffer) {
        guard let last = queues.last, var pending = last else { return }
        retain(buffer, in: pending.message.request, of: &pending)
        queues[queues.count - 1] = pending
    }

    public func responseHead(_ head: HTTPResponseHead) {
        guard let first = queues.first, var pending = first else { return }
        let response = HTTP.Response(head: head)
        guard pending.reservation.add(bytes: response.storedByteCount) else {
            queues[0] = nil
            dropExchange(isCounted: pending.isIncomplete)
            return
        }
        pending.message.response = response
        queues[0] = pending
    }

    public func responseBody(_ buffer: ByteBuffer) {
        guard let first = queues.first, var pending = first, let response = pending.message.response else { return }
        retain(buffer, in: response, of: &pending)
        queues[0] = pending
    }

    /// Keeps a part of a body as far as the budget allows. After one part was refused the rest of that body is not kept
    /// either, because it would have a gap. Forwarding is not affected.
    private func retain(_ buffer: ByteBuffer, in body: some RecordedBody, of pending: inout PendingRecord) {
        guard !body.isBodyTruncated else { return }
        guard pending.reservation.add(bytes: body.recordableByteCount(of: buffer)) else {
            body.isBodyTruncated = true
            if !pending.isIncomplete {
                pending.isIncomplete = true
                Self.addDroppedExchange(in: stores.defaults)
            }
            return
        }
        body.add(buffer)
    }

    private func dropExchange(isCounted: Bool = false) {
        Self.flagLostExchange(.overloaded, isCounted: isCounted, in: stores.defaults)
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
                    pending.reservation.release()
                    recordFailure(host: pending.message.request.host, reason: HTTPExchangeFailureReason.aborted.rawValue)
            }
        }
    }

    public func exchangeFailed(host: String, reason: String) {
        // The connection is closing, so none of the outstanding exchanges can complete any more.
        queues.removeAll()
        recordFailure(host: host, reason: reason)
    }

    /// Only hosts selected for capture are kept, and nothing once the consent was withdrawn.
    private func recordFailure(host: String, reason: String) {
        let host = host.canonicalHost
        guard isConsentGranted(), captureOption(for: host) != nil else { return }
        Self.addFailure(.init(host: host, reason: reason), in: stores.failures)
    }

    /// Takes the oldest exchange out of the queue. `nil` when it is not recorded, or dropped because too many are waiting.
    private func finishExchange() -> PendingRecord? {
        guard let slot = queues.popFirst(), let pending = slot, pending.message.response != nil else { return nil }
        guard pending.reservation.enqueue() else {
            dropExchange(isCounted: pending.isIncomplete)
            return nil
        }
        return pending
    }

    private func persist(_ pending: PendingRecord) {
        let (message, reservation) = (pending.message, pending.reservation)
        guard isConsentGranted(), let option = captureOption(for: message.request.host),
              let store = stores.storeOrFlag(isCounted: pending.isIncomplete)
        else {
            reservation.release()
            return
        }
        // Read now, because the messages belong to the context of the store once they are saved.
        let requestPath = message.request.path
        store.enqueue(
            message, arrival: pending.arrival, isCounted: pending.isIncomplete, isConsentGranted: isConsentGranted,
        ) { [isConsentGranted, stores] recordID in
            reservation.release()
            // Saving cleared the error, but this exchange was already waiting when a later one was dropped.
            if stores.budget.hasRefused(since: reservation), Self.lastRecordingError(in: stores.defaults) == nil {
                Self.setRecordingError(.overloaded, in: stores.defaults)
            }
            guard let recordID, isConsentGranted(), option.notify,
                  let path = URL(string: requestPath)?.path,
                  option.targets(keyPath: \.notify).contains(path) else { return }
            // A separate task, so that the bodies are not kept in memory until the notification was added.
            Task { await Self.notify(recordID: recordID.uuidString, isConsentGranted: isConsentGranted) }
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

    /// Reports an exchange that was not recorded. The error is gone after the next one that is recorded, which can happen
    /// before anyone saw it, so the loss is counted as well.
    /// - Parameter isCounted: The exchange was counted before.
    static func flagLostExchange(_ error: RecordingError, isCounted: Bool = false, in defaults: UserDefaults) {
        if !isCounted {
            addDroppedExchange(in: defaults)
        }
        setRecordingError(error, in: defaults)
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
    /// Deletes the oldest records of a host beyond `limit`, at most `batch` of them. Returns whether there are more.
    static func pruneHistory(
        forHost host: String,
        keeping limit: Int = maxRecordsPerHost,
        batch: Int = maxPrunedPerSave,
        in context: ModelContext,
    ) throws -> Bool {
        let predicate = #Predicate<Record> { $0.request.host == host }
        let excess = try context.fetchCount(FetchDescriptor<Record>(predicate: predicate)) - limit
        guard excess > 0 else { return false }
        var descriptor = FetchDescriptor<Record>(predicate: predicate, sortBy: [SortDescriptor(\Record.capturedAt)])
        descriptor.fetchLimit = min(excess, batch)
        let records = try context.fetch(descriptor)
        try delete(records, in: context)
        return !records.isEmpty && excess > records.count
    }

    /// Deletes the oldest records of any host until `bytes` are freed, at most `batch` of them.
    static func pruneOldest(
        freeing bytes: Int,
        batch: Int = maxPrunedPerSave,
        in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() },
    ) throws -> (records: Int, bytes: Int) {
        var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\Record.capturedAt)])
        descriptor.fetchLimit = batch
        var freed = (records: 0, bytes: 0)
        var hosts: Set<String> = []
        var records: [Record] = []
        for record in try context.fetch(descriptor) {
            guard freed.bytes < bytes else { break }
            freed.records += 1
            freed.bytes += record.storedByteCount
            if let host = record.host?.host {
                hosts.insert(host)
            }
            records.append(record)
        }
        try delete(records, in: context, save: save)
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

    /// Deletes the records in as few transactions as possible. Deleting loads both bodies, so one transaction ends once it
    /// holds about as much as a single exchange can have: the tunnel has a small memory limit.
    private static func delete(
        _ records: [Record], in context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() },
    ) throws {
        var bytes = 0
        for record in records {
            // Records of older versions are not measured yet, so they may be as large as possible.
            let size = record.storedByteCount > 0 ? record.storedByteCount : SaveBatch.maxBytes
            if bytes > 0, bytes + size > SaveBatch.maxBytes {
                try save(context)
                bytes = 0
            }
            bytes += size
            delete(record, in: context)
        }
        if bytes > 0 {
            try save(context)
        }
    }

    private static func delete(_ record: Record, in context: ModelContext) {
        // Delete the messages explicitly too: they hold the captured secrets and must not be orphaned.
        let (request, response) = (record.request, record.response)
        // Load them first. SwiftData aborts the process when a failed deletion of an object that was never loaded is
        // rolled back ("Unexpected backing data for snapshot creation").
        _ = (request.id, response.id)
        context.delete(record)
        context.delete(request)
        context.delete(response)
    }
}
