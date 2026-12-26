//
//  RecordStore.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

/// Writes captured exchanges and keeps the history within its limits. Shared by every connection of one tunnel run.
///
/// Everything that touches the history runs on the queue of `writer`, because it may block for as long as another process
/// holds the lock. The main actor, which stops the tunnel and watches the consent, must never wait for that.
final class RecordStore: @unchecked Sendable {
    /// The steps whose failure must be handled, replaceable so tests can fail them.
    struct Operations: Sendable {
        var findGroup: @Sendable (String, ModelContext) throws -> RecordGroup? = { host, context in
            try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }

        var save: @Sendable (ModelContext) throws -> Void = { try $0.save() }

        /// Returns whether the host is still over its limit afterwards.
        var pruneHost: @Sendable (String, ModelContext) throws -> Bool = { host, context in
            try ProxyRecorder.pruneHistory(forHost: host, in: context)
        }
    }

    static let defaultLockTimeout: TimeInterval = 5.0

    let container: ModelContainer
    let writer: HistoryWriter
    /// `UserDefaults` is documented as thread-safe.
    private let defaults: UserDefaults
    private let operations: Operations
    private let maxTotalBytes: Int
    private let lockURL: URL?
    private let epochs: HistoryEpochCache
    /// Seconds to wait for the lock. The exchanges that wait meanwhile use up the recording budget, so it must end even
    /// when the holder of the lock never finishes.
    private let lockTimeout: TimeInterval
    /// How long the lock is not waited for again after that took too long. Otherwise every queued exchange would wait
    /// for the full timeout, one after the other.
    private let contentionCooldown: Duration
    private let followUpDelay: Duration
    /// Not part of the writer, which the next run of the tunnel uses again.
    private let pendingSaves = PendingSaves()

    // Only accessed on the queue of the writer.
    private var cooldownEnd: ContinuousClock.Instant?
    private var isFollowUpScheduled = false
    /// Not reduced by deletions made elsewhere (host limit, the app), so it is recounted before pruning.
    private var estimatedBytes: Int?
    private var hasUnmeasuredRecords = true
    /// Hosts whose history is not known to be within its limit. One stays here until pruning it succeeded, so that
    /// an exchange of another host cannot hide the failure.
    private var unprunedHosts: Set<String> = []

    /// - Parameter epochs: The ones of the tunnel run, which uses them for the exchanges it enqueues here.
    /// - Parameter epochURL: The file to use without `epochs`. It is read immediately then.
    init(
        container: ModelContainer,
        defaults: UserDefaults = CaptureAuthorization.defaults,
        maxTotalBytes: Int = ProxyRecorder.maxTotalRecordedBytes,
        operations: Operations = .init(),
        lockURL: URL? = nil,
        lockTimeout: TimeInterval = defaultLockTimeout,
        contentionCooldown: Duration = .seconds(2),
        followUpDelay: Duration = .milliseconds(50),
        epochs: HistoryEpochCache? = nil,
        epochURL: URL? = nil,
    ) {
        self.epochs = epochs ?? .init(storage: .init(epochURL: epochURL))
        self.contentionCooldown = contentionCooldown
        self.followUpDelay = followUpDelay
        self.container = container
        writer = .shared(for: container)
        self.defaults = defaults
        self.maxTotalBytes = maxTotalBytes
        self.operations = operations
        self.lockURL = lockURL
        self.lockTimeout = lockTimeout
    }

    /// `nil` when the history cannot be opened: the tunnel then forwards traffic without recording it.
    static func shared(
        defaults: UserDefaults = CaptureAuthorization.defaults,
        lockURL: URL? = nil,
        lockTimeout: TimeInterval = defaultLockTimeout,
        epochs: HistoryEpochCache? = nil,
        open: () throws -> ModelContainer = ModelContainer.openShared,
    ) -> RecordStore? {
        do {
            return try RecordStore(
                container: open(), defaults: defaults, lockURL: lockURL, lockTimeout: lockTimeout, epochs: epochs,
            )
        } catch {
            ProxyRecorder.setRecordingError(.storeUnavailable, in: defaults)
            return nil
        }
    }

    /// Saves one exchange after the ones enqueued before, without blocking the caller. `completion` runs on the queue.
    /// Once the store is drained, the exchange is lost, which is flagged and counted.
    /// - Parameter arrival: When the request arrived. An erasure of the history between then and the save covers the exchange.
    ///   Required on an event loop: if omitted, the exchange counts as captured now, and the caller waits until the small file
    ///   of the epoch is read, or written when it is missing.
    func enqueue(
        _ message: HTTP.MessageContainer,
        arrival: HistoryArrival? = nil,
        isCounted: Bool = false,
        isConsentGranted: @escaping @Sendable () -> Bool,
        completion: @escaping @Sendable (UUID?) -> Void,
    ) {
        let notifier = HistoryChangeNotifier.shared
        let arrival = arrival ?? epochs.currentArrival()
        let pending = PendingSaves.Save(
            message: message,
            arrival: arrival,
            isCounted: isCounted,
            isConsentGranted: isConsentGranted,
            // The user does not want an erased exchange any more, just like one without consent.
            // Not when that is unknown, also because there is no file any more: such an exchange is not saved either, but as a
            // loss, so that a lost or damaged file does not go unnoticed.
            isWanted: { [epochs] in isConsentGranted() && !arrival.isErased(asOf: try? epochs.current()) },
            completion: { id in HistoryChangeNotifier.$shared.withValue(notifier) { completion(id) } },
        )
        // Often finds nothing left to do, because the one before saved this exchange too.
        let isAccepted = pendingSaves.add(pending) {
            writer.queue.async { [self] in
                HistoryChangeNotifier.$shared.withValue(notifier) { saveWaiting() }
            }
        }
        if !isAccepted {
            giveUp([pending])
        }
    }

    /// Saves the exchanges that wait, up to the limits of one batch, and completes each of them, oldest first. An exchange
    /// is lost, flagged and counted when the lock stays taken for longer than `lockTimeout`, or until the deadline of a drain,
    /// or when it is unknown whether the history was erased since. Without consent or after an erasure nothing is saved,
    /// which is not a loss.
    private func saveWaiting() {
        let saves = pendingSaves.start(limit: SaveBatch.maxExchanges, maxBytes: SaveBatch.maxBytes)
        let wanted = saves.filter { $0.isWanted() }
        var outcomes: [Int: SaveBatch.Outcome] = [:]
        var retention = Retention()
        if !wanted.isEmpty {
            do {
                // Covers pruning too: the app may be deleting the same oldest records.
                try withStoreLock {
                    outcomes = saveLocked(wanted)
                    let saved = wanted.filter { outcomes[$0.id]?.recordID != nil }
                    guard !saved.isEmpty else { return }
                    unprunedHosts.formUnion(saved.map(\.message.request.host))
                    retention = enforceLimits(adding: saved.reduce(0) { $0 + $1.byteCount })
                }
            } catch {
                outcomes = .init(uniqueKeysWithValues: wanted.map { ($0.id, .lost(.saveFailed)) })
            }
        }
        for save in saves {
            finish(save, outcome: outcomes[save.id] ?? .unwanted, retention: retention)
        }
        // Only now, because it may start an epoch after the file was lost, which would hide that these exchanges are a loss.
        epochs.refresh()
        if retention.hasMore {
            scheduleFollowUp()
        }
        if outcomes.values.contains(where: { $0.recordID != nil }) {
            HistoryChangeNotifier.shared.historyDidChange()
        }
    }

    private func saveLocked(_ saves: [PendingSaves.Save]) -> [Int: SaveBatch.Outcome] {
        let epoch = try? epochs.current()
        let batch = SaveBatch(saving: saves, in: writer.context, epoch: epoch, operations: operations) { [pendingSaves] in
            pendingSaves.isPending($0.id)
        }
        for save in saves where batch.outcomes[save.id]?.recordID != nil {
            // A drain that ends while the limits are enforced must not count it as lost.
            pendingSaves.finish(save.id)
        }
        return batch.outcomes
    }

    private func finish(_ save: PendingSaves.Save, outcome: SaveBatch.Outcome, retention: Retention) {
        let isPending = pendingSaves.finish(save.id)
        switch outcome {
            case .saved where retention.isFailed:
                ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            case .saved:
                ProxyRecorder.clearRecordingError(in: defaults)
            case let .lost(reason):
                // An exchange that must not be recorded any more is not a loss, however the attempt ended.
                // A drain that gave up on this one has counted it already.
                if isPending, save.isWanted() {
                    ProxyRecorder.flagLostExchange(reason, isCounted: save.isCounted, in: defaults)
                }
            case .unwanted:
                break
        }
        save.completion(outcome.recordID)
    }

    /// Waits for the lock of the history, but only looks once whether it is free while the last wait is known to have
    /// been in vain. A drain waits until its deadline instead, which all exchanges share, and then throws
    /// `SharedStoreLockError.cancelled`.
    private func withStoreLock<T>(_ body: () throws -> T) throws -> T {
        let isCoolingDown = cooldownEnd.map { ContinuousClock.now < $0 } ?? false
        let timeout: TimeInterval? = pendingSaves.lockDeadline == nil ? (isCoolingDown ? 0 : lockTimeout) : nil
        // Asked again for every attempt, because the drain may begin while this is waiting.
        let shouldCancel = { [pendingSaves] in pendingSaves.lockDeadline.map { $0 <= .now } ?? false }
        do {
            return try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: shouldCancel) {
                cooldownEnd = nil
                return try body()
            }
        } catch SharedStoreLockError.lockTimeout {
            // Not extended by the attempts made meanwhile, so the lock is waited for again at some point.
            if !isCoolingDown {
                cooldownEnd = .now + contentionCooldown
            }
            throw SharedStoreLockError.lockTimeout
        }
    }

    private struct Retention {
        /// A limit could not be applied. The new records are already saved, so this is not a lost exchange: it is reported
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
    /// A pass that fails or cannot get the lock in time also ends it, and the next exchange tries again. So does a drain:
    /// the next run of the tunnel continues.
    private func scheduleFollowUp() {
        guard !isFollowUpScheduled, pendingSaves.lockDeadline == nil else { return }
        isFollowUpScheduled = true
        let notifier = HistoryChangeNotifier.shared
        writer.queue.asyncAfter(deadline: .now() + (followUpDelay / .seconds(1))) { [weak self] in
            HistoryChangeNotifier.$shared.withValue(notifier) {
                self?.continueFollowUp()
            }
        }
    }

    private func continueFollowUp() {
        isFollowUpScheduled = false
        if pendingSaves.lockDeadline == nil, runFollowUp() {
            scheduleFollowUp()
        }
    }

    /// Returns whether another pass is needed.
    private func runFollowUp() -> Bool {
        do {
            let retention = try withStoreLock { enforceLimits(adding: 0) }
            if retention.isFailed {
                ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            }
            HistoryChangeNotifier.shared.historyDidChange()
            return retention.hasMore
        } catch SharedStoreLockError.cancelled {
            // Nothing is wrong with the history, the tunnel is stopping.
            return false
        } catch {
            ProxyRecorder.setRecordingError(.retentionFailed, in: defaults)
            return false
        }
    }

    /// Runs one step, or rolls it back and returns `nil` when it fails. It must use the context the records were saved with:
    /// SwiftData aborts the process when a context still knows a group that another context of the same container deleted.
    private func prune(_ step: (ModelContext) throws -> Bool) -> Bool? {
        let context = writer.context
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

// MARK: - Shutdown

extension RecordStore {
    /// Accepts no more exchanges and waits until the ones before are saved, but not beyond `deadline`. Used when the tunnel
    /// stops, because its process may be suspended or end right afterwards.
    ///
    /// Every exchange that is given up is counted as dropped before this returns. That includes one whose save is still
    /// running at `deadline`: whether it succeeds is unknown then, and a loss must not go unnoticed.
    /// - Parameter lockDeadline: When to stop waiting for the lock of the history. Somewhat before `deadline`, so that the
    ///   save that is running can end by itself.
    func drain(lockDeadline: ContinuousClock.Instant, deadline: ContinuousClock.Instant) async {
        pendingSaves.close(lockDeadline: lockDeadline)
        if await writer.queue.finishesPendingWork(by: lockDeadline) {
            return
        }
        let abandoned = pendingSaves.abandon(includingStarted: false)
        // The history may have been erased while they waited. The file may also be what the queue is stuck with.
        await epochs.update(by: deadline)
        giveUp(abandoned)
        if await writer.queue.finishesPendingWork(by: deadline) {
            return
        }
        giveUp(pendingSaves.abandon(includingStarted: true))
    }

    /// Without consent or after an erasure nothing would have been saved, which is not a loss. Also called on the event loop, so
    /// only an erasure that is known already counts.
    private func giveUp(_ saves: [PendingSaves.Save]) {
        let epoch = epochs.latest
        for save in saves where save.isConsentGranted() && !save.arrival.isErased(asOf: epoch) {
            ProxyRecorder.flagLostExchange(.saveFailed, isCounted: save.isCounted, in: defaults)
        }
        // The others are completed when their attempt ends.
        for save in saves where !save.isStarted {
            writer.queue.async { [completion = save.completion] in completion(nil) }
        }
    }
}
