//
//  RecordingBudgetTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import SwiftData
import XCTest

/// What is held in memory while exchanges are in flight or wait to be saved, and what was lost because of it.
@MainActor
public final class RecordingBudgetTests: XCTestCase {
    private let host = "example.com"

    // MARK: - Budget

    func testBudgetLimitsBytesAndSlotsAndIsReleasedOnce() {
        XCTAssertEqual(RecordingBudget.maxBytes, 16_777_216)
        let budget = RecordingBudget(maxExchanges: 1, maxBytes: 100, exchangeOverhead: 0)
        let (first, second) = (budget.makeReservation(), budget.makeReservation())
        XCTAssertTrue(first.add(bytes: 40))
        XCTAssertTrue(first.add(bytes: 20))
        XCTAssertFalse(second.add(bytes: 41))
        XCTAssertTrue(second.add(bytes: 40))
        XCTAssertTrue(first.enqueue())
        XCTAssertFalse(budget.hasRefused(since: first))
        XCTAssertFalse(second.enqueue())
        XCTAssertTrue(budget.hasRefused(since: first))
        first.release()
        first.release()
        XCTAssertFalse(first.add(bytes: 1))
        XCTAssertEqual(budget.retainedBytes, 40)
        XCTAssertEqual(budget.pendingExchanges, 0)
        second.release()
        XCTAssertEqual(budget.retainedBytes, 0)
    }

    func testEveryExchangeIsChargedForItsOverheadOnce() {
        XCTAssertEqual(RecordingBudget.maxExchanges, 256)
        XCTAssertEqual(RecordingBudget.exchangeOverhead, 2_048)
        let budget = RecordingBudget(maxBytes: 3 * 2_048)
        let reservations = (0 ..< 3).map { _ in budget.makeReservation() }
        XCTAssertEqual(budget.retainedBytes, 0)
        XCTAssertTrue(reservations[0].add(bytes: 1))
        XCTAssertTrue(reservations[0].add(bytes: 1))
        XCTAssertTrue(reservations[1].add(bytes: 1))
        XCTAssertEqual(budget.retainedBytes, 2 * 2_048 + 3)
        // The overhead does not fit any more, however small the exchange is. A refused one is not charged.
        XCTAssertFalse(reservations[2].add(bytes: 1))
        XCTAssertEqual(budget.retainedBytes, 2 * 2_048 + 3)
        reservations[0].release()
        XCTAssertTrue(reservations[2].add(bytes: 1))
        reservations.forEach { $0.release() }
        XCTAssertEqual(budget.retainedBytes, 0)
    }

    func testBodyIsCutOffForGoodWhenTheBudgetIsExhausted() async throws {
        let rig = try makeRig(maxBytes: 10_000)
        let recorder = rig.makeRecorder()
        start("/large", with: recorder)
        recorder.responseBody(ByteBuffer(repeating: 0x61, count: 6_000))
        let blocker = rig.stores.budget.makeReservation()
        XCTAssertTrue(blocker.add(bytes: 3_000))
        recorder.responseBody(ByteBuffer(repeating: 0x62, count: 2_000))
        // More would fit again, but the recorded body must not have a gap. The request body cannot be lost twice.
        blocker.release()
        recorder.responseBody(ByteBuffer(repeating: 0x63, count: 10))
        recorder.requestBody(ByteBuffer(repeating: 0x64, count: 9_000))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 1)
        recorder.responseEnd()

        try await wait { rig.stores.budget.retainedBytes == 0 }
        let record = try XCTUnwrap(rig.records().first)
        XCTAssertEqual(record.response.data, Data(repeating: 0x61, count: 6_000))
        XCTAssertTrue(record.response.isBodyTruncated)
        XCTAssertTrue(record.request.isBodyTruncated)
        XCTAssertNil(record.request.data)
    }

    func testTheFixedBodyLimitIsNotADrop() throws {
        let rig = try makeRig(maxBytes: 4 * HTTP.maxRecordedBodySize)
        let recorder = rig.makeRecorder()
        start("/", with: recorder)
        let before = rig.stores.budget.retainedBytes
        for _ in 0 ..< 3 {
            recorder.responseBody(ByteBuffer(repeating: 0x61, count: HTTP.maxRecordedBodySize * 2 / 3))
        }
        XCTAssertEqual(rig.stores.budget.retainedBytes - before, HTTP.maxRecordedBodySize)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
    }

    func testUnfinishedExchangesReturnTheirBytes() throws {
        let rig = try makeRig(maxBytes: 100_000)
        let budget = rig.stores.budget
        func retained(after end: (ProxyRecorder) -> Void) -> Int {
            // Released with the recorder at the latest, like a connection that just disappears.
            autoreleasepool {
                let recorder = rig.makeRecorder()
                start("/", with: recorder)
                recorder.responseBody(ByteBuffer(repeating: 0x61, count: 5_000))
                recorder.requestHead(requestHead("/pipelined"))
                recorder.requestBody(ByteBuffer(repeating: 0x61, count: 5_000))
                XCTAssertGreaterThan(budget.retainedBytes, 10_000)
                end(recorder)
            }
            return budget.retainedBytes
        }
        XCTAssertEqual(retained { _ in }, 0)
        XCTAssertEqual(retained { recorder in
            recorder.exchangeFailed(host: "other.example.com", reason: "aborted")
            XCTAssertEqual(budget.retainedBytes, 0)
        }, 0)
    }

    /// Nothing can be saved while the queue is suspended, so everything that is saved later was held at once.
    func testConcurrentConnectionsNeverHoldMoreThanTheBudget() async throws {
        let maxBytes = 200_000
        let rig = try makeRig(maxBytes: maxBytes)
        let (budget, makeRecorder) = (rig.stores.budget, rig.makeRecorder)
        let host = host
        let queue = try XCTUnwrap(rig.stores.storeOrFlag()).writer.queue
        queue.suspend()
        DispatchQueue.concurrentPerform(iterations: 8) { connection in
            let recorder = makeRecorder()
            for index in 0 ..< 3 {
                recorder.requestHead(.init(version: .http1_1, method: .POST, uri: "/\(connection)/\(index)", headers: ["Host": host]))
                recorder.requestBody(ByteBuffer(repeating: 0x61, count: 3_000))
                recorder.responseHead(.init(version: .http1_1, status: .ok))
                for _ in 0 ..< 10 {
                    recorder.responseBody(ByteBuffer(repeating: 0x62, count: 2_000))
                    XCTAssertLessThanOrEqual(budget.retainedBytes, maxBytes)
                }
                // Some are aborted in the middle, which makes room for the others.
                if index == 1 {
                    recorder.exchangeFailed(host: "other.example.com", reason: "aborted")
                } else {
                    recorder.responseEnd()
                }
            }
        }
        let held = budget.retainedBytes
        queue.resume()
        XCTAssertGreaterThan(held, maxBytes / 2)
        try await wait { budget.pendingExchanges == 0 }
        let records = try rig.records()
        XCTAssertEqual(records.reduce(0) { $0 + $1.request.storedByteCount + $1.response.storedByteCount }, held)
        XCTAssertLessThanOrEqual(held, maxBytes)
        XCTAssertTrue(records.contains(where: \.response.isBodyTruncated))
        XCTAssertEqual(budget.retainedBytes, 0)
    }

    // MARK: - Dropped exchanges

    func testADropStaysVisibleAfterAnImmediateRecovery() async throws {
        let rig = try makeRig(maxBytes: 5_000)
        let recorder = rig.makeRecorder()
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults), .init(count: 0, lastDropDate: nil))
        let blocker = rig.stores.budget.makeReservation()
        XCTAssertTrue(blocker.add(bytes: 5_000))
        // The clock stands still, so the drop and the recovery fall into one notification interval.
        let now = ContinuousClock.now
        let notifier = HistoryChangeNotifier(post: {}, now: { now }, schedule: { _, _ in })
        try await HistoryChangeNotifier.$shared.withValue(notifier) {
            start("/dropped", with: recorder)
            recorder.responseEnd()
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "recording_overloaded")
            blocker.release()
            start("/recorded", with: recorder)
            recorder.responseEnd()
            try await wait { ProxyRecorder.lastRecordingError(in: rig.defaults) == nil }
        }
        XCTAssertEqual(try rig.records().map(\.path), ["/recorded"])
        let summary = ProxyRecorder.droppedExchangeSummary(in: rig.defaults)
        XCTAssertEqual(summary.count, 1)
        XCTAssertLessThan(try abs(XCTUnwrap(summary.lastDropDate).timeIntervalSinceNow), 10)
    }

    func testOnlyDropsAfterTheAcknowledgementAreReported() throws {
        let defaults = try makeDefaults()
        ProxyRecorder.addDroppedExchange(in: defaults)
        ProxyRecorder.addDroppedExchange(in: defaults)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 2)
        ProxyRecorder.acknowledgeDroppedExchanges(in: defaults)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults), .init(count: 0, lastDropDate: nil))
        let date = Date(timeIntervalSince1970: 1_000)
        ProxyRecorder.addDroppedExchange(at: date, in: defaults)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults), .init(count: 1, lastDropDate: date))
        // The total itself is never reset.
        XCTAssertEqual(defaults.integer(forKey: ProxyRecorder.droppedExchangeCountKey), 3)
    }

    func testConcurrentDropsAreAllCounted() throws {
        nonisolated(unsafe) let defaults = try makeDefaults()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in ProxyRecorder.addDroppedExchange(in: defaults) }
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 100)
    }

    // MARK: - Helpers

    @MainActor
    private struct Rig {
        let defaults: UserDefaults
        let container: ModelContainer
        let stores: RecordStoreProvider
        let makeRecorder: @Sendable () -> ProxyRecorder

        func records() throws -> [Record] {
            try container.mainContext.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)]))
        }
    }

    private func makeRig(maxBytes: Int) throws -> Rig {
        let defaults = try makeDefaults()
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        // Without the overhead, so that the tests can count the bytes they record.
        let budget = RecordingBudget(maxBytes: maxBytes, exchangeOverhead: 0)
        let stores = RecordStoreProvider(defaults: defaults, open: { container }, budget: budget)
        // No failure is kept, because the tests only report hosts that are not captured.
        let host = host
        return .init(defaults: defaults, container: container, stores: stores) {
            ProxyRecorder(options: [.init(host: host, paths: [], notify: false)], stores: stores) { true }
        }
    }

    private func start(_ path: String, with recorder: ProxyRecorder) {
        recorder.requestHead(requestHead(path))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
    }

    private func requestHead(_ path: String) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host])
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }
}
