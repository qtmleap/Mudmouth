//
//  SaveBatchTests.swift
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

/// Exchanges that wait together are saved together, but each has an outcome of its own.
@MainActor
public final class SaveBatchTests: XCTestCase {
    private enum Failure: Error { case expected }

    private let host = "example.com"

    // MARK: - Bursts

    func testABurstAtTheHostLimitTakesFewTransactions() throws {
        let rig = try makeRig(records: ProxyRecorder.maxRecordsPerHost)
        let saves = OSAllocatedUnfairLock(initialState: 0)
        var operations = RecordStore.Operations()
        operations.save = { context in
            saves.withLock { $0 += 1 }
            try context.save()
        }
        let store = rig.makeStore(operations: operations)
        let results = saveTogether((0 ..< 64).map { message("/\($0)") }, in: store)

        XCTAssertEqual(results.compactMap(\.self).count, 64)
        XCTAssertEqual(saves.withLock { $0 }, 64 / SaveBatch.maxExchanges)
        XCTAssertLessThanOrEqual(SaveBatch.maxExchanges, ProxyRecorder.maxPrunedPerSave)
        try assertHostIsAtItsLimit(in: rig, newest: 64)
    }

    /// The real limits of a tunnel. One transaction for each exchange could not keep up with this.
    func testNothingIsDroppedInABurstAtTheHostLimit() async throws {
        let rig = try makeRig(records: ProxyRecorder.maxRecordsPerHost)
        let stores = RecordStoreProvider(
            defaults: rig.defaults, open: { [container = rig.container] in container }, lockURL: rig.lockURL, epochURL: rig.epochURL,
        )
        let recorder = ProxyRecorder(options: [.init(host: host, paths: [], notify: false)], stores: stores) { true }
        for index in 0 ..< 64 {
            recorder.requestHead(requestHead("/\(index)"))
            recorder.responseHead(.init(version: .http1_1, status: .ok))
            recorder.responseBody(ByteBuffer(repeating: 0x61, count: 4_096))
            recorder.responseEnd()
            try await Task.sleep(for: .milliseconds(5))
        }
        for _ in 0 ..< 1_000 where stores.budget.pendingExchanges > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let error = ProxyRecorder.lastRecordingError(in: rig.defaults)
        let dropped = ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count
        XCTAssertNil(error, "\(error ?? "") after \(dropped) dropped exchanges")
        XCTAssertEqual(stores.budget.pendingExchanges, 0)
        XCTAssertEqual(stores.budget.retainedBytes, 0)
        try assertHostIsAtItsLimit(in: rig, newest: 64)
    }

    // MARK: - Outcomes

    func testAnExchangeThatCannotBeSavedDoesNotCostTheOthers() throws {
        let rig = try makeRig(records: 1)
        var operations = RecordStore.Operations()
        operations.save = { context in
            if context.insertedModelsArray.contains(where: { ($0 as? Record)?.path == "/bad" }) {
                throw Failure.expected
            }
            try context.save()
        }
        operations.findGroup = { host, context in
            guard host != "unknown.example.com" else { throw Failure.expected }
            return try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }
        let store = rig.makeStore(operations: operations)
        let results = saveTogether([
            message("/1", size: 10), message("/bad"), message("/lost", host: "unknown.example.com"),
            message("/2", host: "new.example.com"), message("/3", host: "new.example.com"),
        ], in: store)

        XCTAssertEqual(results.map { $0 != nil }, [true, false, false, true, true])
        XCTAssertFalse(store.hasPendingChanges)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
        let context = rig.container.makeContext()
        let records = try context.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)]))
        XCTAssertEqual(records.map(\.path), ["/old/0", "/1", "/2", "/3"])
        XCTAssertEqual(records.dropFirst().map(\.id), results.compactMap(\.self))
        XCTAssertEqual(records[1].response.data, Data(repeating: 0x61, count: 10))
        XCTAssertEqual(records[1].request.orderedHeaders, [.init(name: "Host", value: host)])
        XCTAssertEqual(records.map { $0.host?.host }, [host, host, "new.example.com", "new.example.com"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordGroup>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), 4)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), 4)
    }

    func testAWithdrawalOrAnErasureOnlyAffectsItsOwnExchanges() throws {
        let rig = try makeRig()
        let (isGranted, isWithdrawing) = (TestFlag(true), TestFlag(true))
        var operations = RecordStore.Operations()
        operations.findGroup = { host, context in
            // After the consent was checked, but before the transaction.
            if isWithdrawing.isOn {
                isGranted.isOn = false
            }
            return try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }
        let store = rig.makeStore(operations: operations)
        let results = OSAllocatedUnfairLock(initialState: [String]())
        func enqueue(_ path: String, isConsentGranted: @escaping @Sendable () -> Bool = { true }) {
            store.enqueue(message(path), isConsentGranted: isConsentGranted) { id in
                results.withLock { $0.append(id == nil ? "no \(path)" : path) }
            }
        }
        store.writer.queue.suspend()
        enqueue("/erased")
        XCTAssertNoThrow(try HistoryErasureEpoch.advance(epochURL: rig.epochURL))
        enqueue("/withdrawn") { isGranted.isOn }
        enqueue("/1")
        enqueue("/denied") { false }
        enqueue("/2")
        store.writer.queue.resume()
        XCTAssertFalse(store.hasPendingChanges)

        XCTAssertEqual(results.withLock { $0 }, ["no /erased", "no /withdrawn", "/1", "no /denied", "/2"])
        XCTAssertEqual(try rig.paths(), ["/1", "/2"])
        XCTAssertEqual(try rig.container.makeContext().fetchCount(FetchDescriptor<HTTP.Request>()), 2)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
    }

    // MARK: - Memory

    /// The bodies of one transaction are all in memory at the same time.
    func testLargeExchangesAreNotSavedOrDeletedTogether() throws {
        let rig = try makeRig()
        let saves = OSAllocatedUnfairLock(initialState: 0)
        var operations = RecordStore.Operations()
        operations.save = { context in
            saves.withLock { $0 += 1 }
            try context.save()
        }
        let store = rig.makeStore(operations: operations)
        // Two of them fit into one transaction, a third does not. The small one still fits next to the last two.
        let size = SaveBatch.maxBytes * 2 / 5
        let results = saveTogether((0 ..< 4).map { message("/\($0)", size: size) } + [message("/small")], in: store)
        XCTAssertEqual(results.compactMap(\.self).count, 5)
        XCTAssertEqual(saves.withLock { $0 }, 2)

        // One more transaction is only for the group without records.
        saves.withLock { $0 = 0 }
        let context = rig.container.makeContext()
        XCTAssertEqual(try ProxyRecorder.pruneOldest(freeing: .max, in: context, save: operations.save).records, 5)
        XCTAssertEqual(saves.withLock { $0 }, 2 + 1)
        XCTAssertEqual(try rig.paths(), [])
    }

    // MARK: - Helpers

    private struct Rig {
        let defaults: UserDefaults
        let container: ModelContainer
        let lockURL: URL
        let epochURL: URL

        func makeStore(operations: RecordStore.Operations) -> RecordStore {
            .init(container: container, defaults: defaults, operations: operations, lockURL: lockURL, lockTimeout: 30, epochURL: epochURL)
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    private func assertHostIsAtItsLimit(in rig: Rig, newest count: Int, line: UInt = #line) throws {
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0, line: line)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults), line: line)
        let paths = try rig.paths()
        XCTAssertEqual(paths.count, ProxyRecorder.maxRecordsPerHost, line: line)
        XCTAssertEqual(paths.first, "/old/\(count)", line: line)
        XCTAssertEqual(paths.suffix(count), (0 ..< count).map { "/\($0)" }[...], line: line)
        // No message is left behind.
        let context = rig.container.makeContext()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), paths.count, line: line)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), paths.count, line: line)
    }

    /// Returns the ID of each record once all are completed. None is started before the last one was enqueued.
    private func saveTogether(_ messages: [HTTP.MessageContainer], in store: RecordStore) -> [UUID?] {
        let results = OSAllocatedUnfairLock(initialState: [UUID?]())
        let isCompleted = DispatchSemaphore(value: 0)
        store.writer.queue.suspend()
        for message in messages {
            store.enqueue(message, isConsentGranted: { true }, completion: { id in
                results.withLock { $0.append(id) }
                isCompleted.signal()
            })
        }
        store.writer.queue.resume()
        for _ in messages {
            XCTAssertEqual(isCompleted.wait(timeout: .now() + 60), .success)
        }
        return results.withLock { $0 }
    }

    /// A store on the disk, like the one of the tunnel, that already has `records` of the host.
    private func makeRig(records: Int = 0) throws -> Rig {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let container = try ModelContainer.open(at: directory.appendingPathComponent("test.sqlite"))
        if records > 0 {
            let context = container.makeContext()
            context.insert(RecordGroup(host: host, records: (0 ..< records).map { index in
                let record = Record(container: message("/old/\(index)", size: 4_096))
                record.capturedAt = Date(timeIntervalSinceNow: TimeInterval(index - records - 60))
                return record
            }))
            try context.save()
        }
        return try .init(
            defaults: XCTUnwrap(UserDefaults(suiteName: suite)),
            container: container,
            lockURL: directory.appendingPathComponent("test.lock"),
            epochURL: directory.appendingPathComponent("epoch.json"),
        )
    }

    private func requestHead(_ path: String, host: String? = nil) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host ?? self.host])
    }

    private func message(_ path: String, host: String? = nil, size: Int = 1) -> HTTP.MessageContainer {
        let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
        response.add(ByteBuffer(repeating: 0x61, count: size))
        return .init(request: .init(head: requestHead(path, host: host)), response: response)
    }
}
