//
//  RetentionFollowUpTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import os
import SwiftData
import XCTest

/// The limits must be met even when one pass cannot delete enough and no further exchange arrives.
@MainActor
public final class RetentionFollowUpTests: XCTestCase {
    func testTotalLimitIsMetWithoutAnotherExchange() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        var context: ModelContext { container.makeContext() }
        let small = message("/small").request.storedByteCount + message("/small").response.storedByteCount
        let large = message("/large", size: 100 * small)
        let largeBytes = large.request.storedByteCount + large.response.storedByteCount
        // After 32 of the 80 small records are gone, the large one still does not fit next to the rest.
        let limit = largeBytes + 40 * small
        XCTAssertGreaterThan(limit - limit / 8, largeBytes)
        let store = RecordStore(container: container, defaults: defaults, maxTotalBytes: limit, followUpDelay: .milliseconds(1))
        for _ in 0 ..< 80 {
            XCTAssertNotNil(store.saveAndWait(message("/small")))
        }
        XCTAssertNotNil(store.saveAndWait(large, isPausing: true))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Record>()), 49)
        XCTAssertGreaterThan(try ProxyRecorder.totalRecordedBytes(in: context), limit)
        // It is not finished yet, but nothing went wrong.
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        store.writer.queue.resume()

        try await wait { try ProxyRecorder.totalRecordedBytes(in: context) <= limit }
        XCTAssertEqual(try newestPath(in: context), "/large")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), try context.fetchCount(FetchDescriptor<Record>()))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    func testHostLimitIsMetWithoutAnotherExchangeAndTheLockIsFreeInBetween() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        var context: ModelContext { container.makeContext() }
        let lockURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
        addTeardownBlock { try? FileManager.default.removeItem(at: lockURL) }
        let unlimited = RecordStore(container: container, defaults: defaults, lockURL: lockURL)
        for index in 0 ..< 100 {
            XCTAssertNotNil(unlimited.saveAndWait(message("/\(index)")))
        }
        let passes = OSAllocatedUnfairLock(initialState: 0)
        var operations = RecordStore.Operations()
        operations.pruneHost = { host, context in
            passes.withLock { $0 += 1 }
            return try ProxyRecorder.pruneHistory(forHost: host, keeping: 5, in: context)
        }
        let store = RecordStore(
            container: container, defaults: defaults, operations: operations, lockURL: lockURL, followUpDelay: .milliseconds(1),
        )
        XCTAssertNotNil(store.saveAndWait(message("/last"), isPausing: true))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Record>()), 101 - ProxyRecorder.maxPrunedPerSave)
        // Would never return if the lock was kept until every record is gone.
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL) { passes.withLock { $0 } }, 1)
        store.writer.queue.resume()

        try await wait { try context.fetchCount(FetchDescriptor<Record>()) == 5 }
        XCTAssertEqual(try newestPath(in: context), "/last")
        // Exactly as many as needed, and none after the limit was met.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(passes.withLock { $0 }, 3)
    }

    /// Records of older versions have no size yet, and only a few of them are measured in one pass.
    func testLegacyRecordsAreMeasuredAndPrunedWithoutAnotherExchange() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        var context: ModelContext { container.makeContext() }
        let unlimited = RecordStore(container: container, defaults: defaults)
        for index in 0 ..< 20 {
            XCTAssertNotNil(unlimited.saveAndWait(message("/\(index)", size: 10_000)))
        }
        let legacy = container.makeContext()
        for record in try legacy.fetch(FetchDescriptor<Record>()) {
            record.storedByteCount = 0
        }
        try legacy.save()

        // Far more than one pass measures, so the first one cannot know that the limit is exceeded.
        let limit = 100_000
        let store = RecordStore(container: container, defaults: defaults, maxTotalBytes: limit, followUpDelay: .milliseconds(1))
        XCTAssertNotNil(store.saveAndWait(message("/last", size: 10_000), isPausing: true))
        XCTAssertEqual(try unmeasuredCount(in: context), 16)
        XCTAssertLessThan(try ProxyRecorder.totalRecordedBytes(in: context), limit)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Record>()), 21)
        store.writer.queue.resume()

        try await wait {
            try unmeasuredCount(in: context) == 0 && ProxyRecorder.totalRecordedBytes(in: context) <= limit
        }
        // The sizes that count are the real ones, and no more was deleted than the limit and its headroom require.
        let current = container.makeContext()
        let records = try current.fetch(FetchDescriptor<Record>())
        let bytes = records.reduce(0) { $0 + $1.request.storedByteCount + $1.response.storedByteCount }
        XCTAssertLessThanOrEqual(bytes, limit)
        XCTAssertGreaterThan(bytes, limit / 2)
        XCTAssertEqual(try newestPath(in: context), "/last")
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    func testAFailingFollowUpStopsAndIsReported() async throws {
        let (defaults, container) = try (makeDefaults(), makeContainer())
        let passes = OSAllocatedUnfairLock(initialState: 0)
        var operations = RecordStore.Operations()
        operations.pruneHost = { _, _ in
            let pass = passes.withLock { passes in
                passes += 1
                return passes
            }
            guard pass == 1 else { throw CocoaError(.fileWriteOutOfSpace) }
            return true
        }
        let store = RecordStore(container: container, defaults: defaults, operations: operations, followUpDelay: .milliseconds(1))
        XCTAssertNotNil(store.saveAndWait(message("/"), isPausing: true))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        store.writer.queue.resume()
        try await wait { ProxyRecorder.lastRecordingError(in: defaults) == "retention_failed" }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(passes.withLock { $0 }, 2)
    }

    // MARK: - Helpers

    private func message(_ path: String, size: Int = 1) -> HTTP.MessageContainer {
        let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
        response.add(ByteBuffer(repeating: 0x61, count: size))
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: ["Host": "example.com"])
        return .init(request: .init(head: head), response: response)
    }

    private func unmeasuredCount(in context: ModelContext) throws -> Int {
        try context.fetchCount(FetchDescriptor<Record>(predicate: #Predicate { $0.storedByteCount == 0 }))
    }

    private func newestPath(in context: ModelContext) throws -> String? {
        try context.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).last?.path
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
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
