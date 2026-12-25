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
        let stores = RecordStoreProvider(defaults: defaults, open: { container })
        // The limit is shared, although every connection has its own recorder.
        let recorders = (0 ..< 2).map { _ in ProxyRecorder(options: [option(host)], stores: stores) { true } }
        XCTAssertEqual(RecordingBudget.maxExchanges, 32)
        // Nothing is saved until this test suspends.
        for index in 0 ..< 32 {
            exchange("/\(index)", with: recorders[index % 2])
        }
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        exchange("/dropped", with: recorders[0])
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "recording_overloaded")

        // Saving the ones that were already waiting must not hide the loss.
        try await wait { try self.paths(in: container).count == 32 }
        XCTAssertFalse(try paths(in: container).contains("/dropped"))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "recording_overloaded")

        exchange("/next", with: recorders[0])
        try await wait { ProxyRecorder.lastRecordingError(in: defaults) == nil }
        XCTAssertTrue(try paths(in: container).contains("/next"))
    }

    func testBudgetLimitsBytesAndIsReleased() throws {
        XCTAssertEqual(RecordingBudget.maxBytes, 16_777_216)
        let budget = RecordingBudget(maxExchanges: 3, maxBytes: 100)
        let first = try XCTUnwrap(budget.reserve(bytes: 60))
        XCTAssertNil(budget.reserve(bytes: 41))
        XCTAssertTrue(budget.hasRefused(since: first))
        let second = try XCTUnwrap(budget.reserve(bytes: 40))
        XCTAssertFalse(budget.hasRefused(since: second))
        budget.release(first)
        XCTAssertNotNil(budget.reserve(bytes: 60))
    }

    func testEveryWayAnExchangeEndsReleasesItsReservation() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let budget = RecordingBudget(maxExchanges: 1)
        let consent = Flag()
        let stores = RecordStoreProvider(defaults: defaults, open: { container }, budget: budget)
        let recorder = ProxyRecorder(options: [option(host)], stores: stores) { consent.isOn }
        let loop = EmbeddedEventLoop()

        // The end was never written.
        exchange("/unwritten", with: recorder, written: loop.makeFailedFuture(Failure.expected))
        XCTAssertEqual(ProxyRecorder.recentFailures(in: defaults).map(\.reason), ["aborted"])

        // Revoked while the end was being written, and while the exchange was waiting to be saved.
        let written = loop.makePromise(of: Void.self)
        exchange("/revoked", with: recorder, written: written.futureResult)
        consent.isOn = false
        written.succeed(())
        consent.isOn = true
        exchange("/revoked", with: recorder)
        consent.isOn = false
        XCTAssertEqual(budget.pendingExchanges, 1)
        try await wait { budget.pendingExchanges == 0 }
        consent.isOn = true

        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        exchange("/recorded", with: recorder)
        try await wait { try self.paths(in: container) == ["/recorded"] }
    }

    // MARK: - Retention

    func testFailedPruningIsReportedUntilItSucceeds() throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let isFailing = Flag()
        var prunedHosts: Set<String> = []
        var operations = RecordStore.Operations()
        operations.pruneHost = { [host] pruned, _ in
            guard pruned == host, isFailing.isOn else {
                prunedHosts.insert(pruned)
                return
            }
            throw Failure.expected
        }
        let store = RecordStore(container: container, defaults: defaults, maxTotalBytes: 20_000, operations: operations)

        // The exchange itself is recorded, and an earlier error is replaced rather than cleared.
        ProxyRecorder.setRecordingError(.saveFailed, in: defaults)
        for path in ["/1", "/2"] {
            XCTAssertNotNil(store.save(message(path)))
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
            XCTAssertFalse(container.mainContext.hasChanges)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<HTTP.Request>()), Int(path.dropFirst()))
        }
        // The limits of another host and of the whole history still apply, but do not hide the failure.
        XCTAssertNotNil(store.save(message("/3", host: "other.example.com", size: 19_000)))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
        XCTAssertEqual(prunedHosts, ["other.example.com"])
        XCTAssertNotNil(store.save(message("/large", host: "other.example.com", size: 10_000)))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
        XCTAssertEqual(try paths(in: container), ["/large"])

        isFailing.isOn = false
        XCTAssertNotNil(store.save(message("/4", host: "other.example.com")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    /// Uses the real deletions with a failing save, because rolling those back can abort the process.
    func testFailedDeletionIsRolledBackAndRetried() async throws {
        for failsOnGroup in [false, true] {
            let (defaults, container) = try (makeDefaults(), makeContainer())
            let context = container.mainContext
            let isFailing = Flag()
            isFailing.isOn = false
            var operations = RecordStore.Operations()
            operations.save = { context in
                if isFailing.isOn, context.deletedModelsArray.contains(where: { ($0 is RecordGroup) == failsOnGroup }) {
                    throw Failure.expected
                }
                try context.save()
            }
            let first = RecordStore(container: container, defaults: defaults, maxTotalBytes: 20_000, operations: operations)
            XCTAssertNotNil(first.save(message("/old", host: "old.example.com", size: 9_000)))
            XCTAssertNotNil(first.save(message("/1", size: 9_000)))
            isFailing.isOn = true
            XCTAssertNotNil(first.save(message("/2", size: 9_000)))
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "retention_failed")
            XCTAssertFalse(context.hasChanges)
            // Without its record, only the empty group is left to be deleted.
            XCTAssertEqual(try paths(in: container), failsOnGroup ? ["/2"] : ["/old", "/1", "/2"])
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), failsOnGroup ? 1 : 3)
            // SwiftData processes the changes of the main context at the end of the run loop.
            try await Task.sleep(for: .milliseconds(50))

            isFailing.isOn = false
            XCTAssertNotNil(first.save(message("/3", size: 9_000)))
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertLessThanOrEqual(try ProxyRecorder.totalRecordedBytes(in: context), 20_000)
            XCTAssertEqual(try paths(in: container).last, "/3")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), try paths(in: container).count)
        }
    }

    // MARK: - Failed exchanges

    func testFailuresOfCapturedHostsAreKeptWithoutContent() throws {
        let defaults = try makeDefaults()
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected })
        let recorder = ProxyRecorder(options: [option("Example.com"), option("off.example.com", capture: false)], stores: stores) { true }
        recorder.requestHead(requestHead("/secret?token=1"))
        recorder.exchangeFailed(host: host, reason: "upstream_reset")
        recorder.exchangeFailed(host: "off.example.com", reason: "aborted")
        recorder.exchangeFailed(host: "unknown.example.com", reason: "aborted")

        let failure = try XCTUnwrap(ProxyRecorder.recentFailures(in: defaults).first)
        XCTAssertEqual(ProxyRecorder.recentFailures(in: defaults).count, 1)
        XCTAssertEqual(failure.host, host)
        XCTAssertEqual(failure.reason, "upstream_reset")
        XCTAssertLessThan(abs(failure.date.timeIntervalSinceNow), 10)
        let stored = try XCTUnwrap(defaults.data(forKey: ProxyRecorder.recentFailuresKey))
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(entries.map { Set($0.keys) }, [["id", "host", "reason", "date"]])

        ProxyRecorder.clearRecentFailures(in: defaults)
        XCTAssertEqual(ProxyRecorder.recentFailures(in: defaults), [])
    }

    func testNoFailureIsKeptWithoutConsent() throws {
        let defaults = try makeDefaults()
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected })
        ProxyRecorder(options: [option(host)], stores: stores) { false }.exchangeFailed(host: host, reason: "aborted")
        XCTAssertNil(defaults.object(forKey: ProxyRecorder.recentFailuresKey))
    }

    func testOnlyTheLatestFailuresAreKeptAndChangesAreAnnounced() throws {
        let defaults = try makeDefaults()
        let posts = Counter()
        // Every change is announced, because the clock moves on by one interval each time.
        let notifier = HistoryChangeNotifier(post: { posts.increment() }, now: { posts.tick() }, schedule: { _, _ in })
        HistoryChangeNotifier.$shared.withValue(notifier) {
            for index in 0 ..< 60 {
                ProxyRecorder.addFailure(.init(host: "\(index).example.com", reason: "aborted"), in: defaults)
            }
            XCTAssertEqual(posts.count, 60)
            let failures = ProxyRecorder.recentFailures(in: defaults)
            XCTAssertEqual(failures.count, 50)
            XCTAssertEqual(failures.first?.host, "10.example.com")
            XCTAssertEqual(failures.last?.host, "59.example.com")
            XCTAssertEqual(Set(failures.map(\.id)).count, 50)

            ProxyRecorder.clearRecentFailures(in: defaults)
            ProxyRecorder.clearRecentFailures(in: defaults)
            XCTAssertEqual(posts.count, 61)
        }
    }

    // MARK: - Helpers

    /// Only used on the main thread.
    private final class Flag: @unchecked Sendable {
        var isOn = true
    }

    /// Only used on the main thread.
    private final class Counter: @unchecked Sendable {
        private(set) var count = 0
        private var now: ContinuousClock.Instant = .now

        func increment() {
            count += 1
        }

        func tick() -> ContinuousClock.Instant {
            now += HistoryChangeNotifier.interval
            return now
        }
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
        try container.mainContext.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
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
