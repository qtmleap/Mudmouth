//
//  RecordingHealthTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOEmbedded
import NIOHTTP1
import os
import SwiftData
import XCTest

/// Losses that must be visible: dropped recordings, failed pruning and exchanges that never completed.
@MainActor
public final class RecordingHealthTests: XCTestCase {
    private enum Failure: Error { case expected }

    private let host = "example.com"

    // MARK: - Pending recordings

    func testOverloadDropsTheIncomingExchangeAndStaysVisible() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let stores = RecordStoreProvider(defaults: defaults, open: { container }, budget: .init(maxExchanges: 32))
        // The limit is shared, although every connection has its own recorder.
        let recorders = (0 ..< 2).map { _ in ProxyRecorder(options: [option(host)], stores: stores) { true } }
        // Nothing is saved until the queue is resumed.
        let queue = try XCTUnwrap(stores.storeOrFlag()).writer.queue
        queue.suspend()
        for index in 0 ..< 32 {
            exchange("/\(index)", with: recorders[index % 2])
        }
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        exchange("/dropped", with: recorders[0])
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "recording_overloaded")
        queue.resume()

        // Saving the ones that were already waiting must not hide the loss.
        try await wait { stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try paths(in: container).count, 32)
        XCTAssertFalse(try paths(in: container).contains("/dropped"))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "recording_overloaded")

        exchange("/next", with: recorders[0])
        try await wait { ProxyRecorder.lastRecordingError(in: defaults) == nil }
        XCTAssertTrue(try paths(in: container).contains("/next"))
    }

    func testEveryWayAnExchangeEndsReleasesItsReservation() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let failures = try makeFailureLog()
        let budget = RecordingBudget(maxExchanges: 1)
        let consent = TestFlag(true)
        let stores = RecordStoreProvider(defaults: defaults, open: { container }, budget: budget, failures: failures)
        ProxyRecorder.failuresQueue.sync {}
        let recorder = ProxyRecorder(options: [option(host)], stores: stores) { consent.isOn }
        let loop = EmbeddedEventLoop()

        // The end was never written.
        exchange("/unwritten", with: recorder, written: loop.makeFailedFuture(Failure.expected))
        XCTAssertEqual(storedFailures(in: failures).map(\.reason), ["aborted"])
        XCTAssertEqual(budget.retainedBytes, 0)

        // Revoked while the end was being written, and while the exchange was waiting to be saved.
        let written = loop.makePromise(of: Void.self)
        exchange("/revoked", with: recorder, written: written.futureResult)
        consent.isOn = false
        written.succeed(())
        consent.isOn = true
        let queue = try XCTUnwrap(stores.storeOrFlag()).writer.queue
        queue.suspend()
        exchange("/revoked", with: recorder)
        consent.isOn = false
        XCTAssertEqual(budget.pendingExchanges, 1)
        queue.resume()
        try await wait { budget.pendingExchanges == 0 }
        XCTAssertEqual(budget.retainedBytes, 0)
        consent.isOn = true

        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        exchange("/recorded", with: recorder)
        try await wait { try self.paths(in: container) == ["/recorded"] }
    }

    // MARK: - Retention

    func testFailedPruningIsReportedUntilItSucceeds() throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let isFailing = TestFlag(true)
        let prunedHosts = OSAllocatedUnfairLock(initialState: Set<String>())
        var operations = RecordStore.Operations()
        operations.pruneHost = { [host] pruned, _ in
            guard pruned == host, isFailing.isOn else {
                prunedHosts.withLock { _ = $0.insert(pruned) }
                return false
            }
            throw Failure.expected
        }
        let store = RecordStore(container: container, defaults: defaults, maxTotalBytes: 20_000, operations: operations)

        // The exchange itself is recorded, and an earlier error is replaced rather than cleared.
        ProxyRecorder.setRecordingError(.saveFailed, in: defaults)
        for path in ["/1", "/2"] {
            XCTAssertNotNil(store.saveAndWait(message(path)))
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
            XCTAssertFalse(store.hasPendingChanges)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<HTTP.Request>()), Int(path.dropFirst()))
        }
        // The limits of another host and of the whole history still apply, but do not hide the failure.
        XCTAssertNotNil(store.saveAndWait(message("/3", host: "other.example.com", size: 19_000)))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
        XCTAssertEqual(prunedHosts.withLock { $0 }, ["other.example.com"])
        XCTAssertNotNil(store.saveAndWait(message("/large", host: "other.example.com", size: 10_000)))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
        XCTAssertEqual(try paths(in: container), ["/large"])

        isFailing.isOn = false
        XCTAssertNotNil(store.saveAndWait(message("/4", host: "other.example.com")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    /// Uses the real deletions with a failing save, because rolling those back can abort the process.
    func testFailedDeletionIsRolledBackAndRetried() throws {
        for failsOnGroup in [false, true] {
            let (defaults, container) = try (makeDefaults(), makeContainer())
            var context: ModelContext { container.makeContext() }
            let isFailing = TestFlag(false)
            var operations = RecordStore.Operations()
            operations.save = { context in
                if isFailing.isOn, context.deletedModelsArray.contains(where: { ($0 is RecordGroup) == failsOnGroup }) {
                    throw Failure.expected
                }
                try context.save()
            }
            let first = RecordStore(container: container, defaults: defaults, maxTotalBytes: 20_000, operations: operations)
            XCTAssertNotNil(first.saveAndWait(message("/old", host: "old.example.com", size: 9_000)))
            XCTAssertNotNil(first.saveAndWait(message("/1", size: 9_000)))
            isFailing.isOn = true
            XCTAssertNotNil(first.saveAndWait(message("/2", size: 9_000)))
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
            XCTAssertFalse(first.hasPendingChanges)
            // Without its record, only the empty group is left to be deleted.
            XCTAssertEqual(try paths(in: container), failsOnGroup ? ["/2"] : ["/old", "/1", "/2"])
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), failsOnGroup ? 1 : 3)

            isFailing.isOn = false
            XCTAssertNotNil(first.saveAndWait(message("/3", size: 9_000)))
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
            XCTAssertLessThanOrEqual(try ProxyRecorder.totalRecordedBytes(in: context), 20_000)
            XCTAssertEqual(try paths(in: container).last, "/3")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), try paths(in: container).count)
        }
    }

    // MARK: - Failed exchanges

    func testFailuresOfCapturedHostsAreKeptWithoutContent() throws {
        let (defaults, failures) = try (makeDefaults(), makeFailureLog())
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected }, failures: failures)
        // The latest clear is known by then.
        ProxyRecorder.failuresQueue.sync {}
        let recorder = ProxyRecorder(options: [option("Example.com"), option("off.example.com", capture: false)], stores: stores) { true }
        recorder.requestHead(requestHead("/secret?token=1"))
        recorder.exchangeFailed(host: host, reason: "upstream_reset")
        recorder.exchangeFailed(host: "off.example.com", reason: "aborted")
        recorder.exchangeFailed(host: "unknown.example.com", reason: "aborted")

        XCTAssertEqual(storedFailures(in: failures).count, 1)
        let failure = try XCTUnwrap(storedFailures(in: failures).first)
        XCTAssertEqual(failure.host, host)
        XCTAssertEqual(failure.reason, "upstream_reset")
        XCTAssertLessThan(abs(failure.date.timeIntervalSinceNow), 10)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: failures.fileURL)) as? [String: Any])
        let entries = try XCTUnwrap(stored["failures"] as? [[String: Any]])
        XCTAssertEqual(entries.map { Set($0.keys) }, [["id", "host", "reason", "date"]])

        try ProxyRecorder.clearRecentFailures(in: failures, defaults: defaults)
        XCTAssertEqual(storedFailures(in: failures), [])
    }

    func testNoFailureIsKeptWithoutConsent() throws {
        let (defaults, failures) = try (makeDefaults(), makeFailureLog())
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected }, failures: failures)
        ProxyRecorder(options: [option(host)], stores: stores) { false }.exchangeFailed(host: host, reason: "aborted")
        XCTAssertEqual(storedFailures(in: failures), [])
        XCTAssertFalse(try FileManager.default.fileExists(atPath: failures.fileURL.path))
    }

    func testOnlyTheLatestFailuresAreKeptAndChangesAreAnnounced() throws {
        let (defaults, failures) = try (makeDefaults(), makeFailureLog())
        let posts = Counter()
        // Every write is announced, because the clock moves on by one interval each time.
        let notifier = HistoryChangeNotifier(post: { posts.increment() }, now: { posts.tick() }, schedule: { _, _ in })
        try HistoryChangeNotifier.$shared.withValue(notifier) {
            _ = try failures.latestClear()
            // Failures that arrive before the queue gets to them are written and announced together.
            ProxyRecorder.failuresQueue.suspend()
            for index in 0 ..< 60 {
                ProxyRecorder.addFailure(.init(host: "\(index).example.com", reason: "aborted"), in: failures)
            }
            ProxyRecorder.failuresQueue.resume()
            let stored = storedFailures(in: failures)
            XCTAssertEqual(posts.count, 1)
            XCTAssertEqual(stored.count, 50)
            XCTAssertEqual(stored.first?.host, "10.example.com")
            XCTAssertEqual(stored.last?.host, "59.example.com")
            XCTAssertEqual(Set(stored.map(\.id)).count, 50)

            try ProxyRecorder.clearRecentFailures(in: failures, defaults: defaults)
            try ProxyRecorder.clearRecentFailures(in: failures, defaults: defaults)
            XCTAssertEqual(posts.count, 2)
        }
    }

    // MARK: - Helpers

    /// Failures are announced on their own queue.
    private final class Counter: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (count: 0, now: ContinuousClock.now))

        var count: Int { state.withLock { $0.count } }

        func increment() {
            state.withLock { $0.count += 1 }
        }

        func tick() -> ContinuousClock.Instant {
            state.withLock {
                $0.now += HistoryChangeNotifier.interval
                return $0.now
            }
        }
    }

    /// Failures are added on their own queue, so wait for the ones reported so far.
    private func storedFailures(in log: CaptureFailureLog) -> [CaptureFailure] {
        ProxyRecorder.failuresQueue.sync {}
        return ProxyRecorder.recentFailures(in: log)
    }

    private func makeFailureLog() throws -> CaptureFailureLog {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return .init(directory: directory)
    }

    private func exchange(_ path: String, with recorder: ProxyRecorder, written: EventLoopFuture<Void>? = nil) {
        recorder.requestHead(requestHead(path))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        if let written {
            recorder.responseEnd(written: written)
        } else {
            recorder.responseEnd()
        }
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
    }

    private func option(_ host: String, capture: Bool = true) -> ProxyOption {
        .init(host: host, paths: [], capture: capture, notify: false)
    }

    private func requestHead(_ path: String, host: String? = nil) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host ?? self.host])
    }

    private func message(_ path: String, host: String? = nil, size: Int = 1) -> HTTP.MessageContainer {
        let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
        response.add(ByteBuffer(repeating: 0x61, count: size))
        return .init(request: .init(head: requestHead(path, host: host)), response: response)
    }

    private func paths(in container: ModelContainer) throws -> [String] {
        try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }
}
