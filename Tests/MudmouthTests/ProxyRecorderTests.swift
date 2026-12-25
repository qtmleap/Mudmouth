//
//  ProxyRecorderTests.swift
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

@MainActor
public final class ProxyRecorderTests: XCTestCase {
    private enum Failure: Error { case expected }

    private let host = "example.com"

    // MARK: - Pairing

    func testPipelinedResponsesArePairedWithTheirRequestsInOrder() async throws {
        let store = try makeStore()
        let recorder = ProxyRecorder(options: [option(host)], store: store) { true }
        for path in ["/1", "/2"] {
            recorder.requestHead(requestHead(path))
            recorder.requestBody(ByteBuffer(string: "request \(path)"))
        }
        // A request without a host is not recorded but still consumes its response.
        recorder.requestHead(.init(version: .http1_1, method: .GET, uri: "/hostless"))
        recorder.requestHead(requestHead("/3"))
        for status in [HTTPResponseStatus.ok, .created, .notFound, .accepted] {
            recorder.responseHead(.init(version: .http1_1, status: status))
            recorder.responseBody(ByteBuffer(string: "response \(status.code)"))
            recorder.responseEnd()
        }
        let records = try await waitForRecords(3, in: store)
        XCTAssertEqual(records.map(\.path), ["/1", "/2", "/3"])
        XCTAssertEqual(records.map(\.code), [200, 201, 202])
        XCTAssertEqual(records.map(\.response.data), ["200", "201", "202"].map { Data("response \($0)".utf8) })
        XCTAssertEqual(records.first?.request.data, Data("request /1".utf8))
        XCTAssertEqual(try store.container.mainContext.fetchCount(FetchDescriptor<RecordGroup>()), 1)
    }

    func testWithoutAStoreOrConsentNothingIsRecordedAndNothingFails() async throws {
        let store = try makeStore()
        let recorders = [
            ProxyRecorder(options: [option(host)], container: nil),
            ProxyRecorder(options: [option(host)], store: store) { false },
        ]
        for recorder in recorders {
            recorder.requestHead(requestHead("/"))
            recorder.requestBody(ByteBuffer(string: "x"))
            recorder.responseHead(.init(version: .http1_1, status: .ok))
            recorder.responseBody(ByteBuffer(string: "x"))
            recorder.responseEnd()
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try store.container.mainContext.fetchCount(FetchDescriptor<Record>()), 0)
    }

    func testUnavailableStoreIsReportedInsteadOfThrown() throws {
        let defaults = try makeDefaults()
        XCTAssertNil(RecordStore.shared(defaults: defaults) { throw Failure.expected })
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "store_unavailable")
    }

    // MARK: - Failures

    func testFailedSaveIsRolledBackFlaggedAndDoesNotPoisonTheNextOne() throws {
        let defaults = try makeDefaults()
        let shouldFail = Toggle()
        var operations = RecordStore.Operations()
        operations.save = { context in
            if shouldFail.isOn {
                throw Failure.expected
            }
            try context.save()
        }
        let store = try makeStore(defaults: defaults, operations: operations)
        let context = store.container.mainContext

        XCTAssertNotNil(store.save(message("/1")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))

        shouldFail.isOn = true
        // Once into the existing group and once with a new one.
        XCTAssertNil(store.save(message("/lost")))
        XCTAssertNil(store.save(message("/lost", host: "other.example.com")))
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(ProxyRecorder.recordingErrorKey, "mudmouth.recording.lastError")
        XCTAssertEqual(defaults.string(forKey: ProxyRecorder.recordingErrorKey), "save_failed")

        shouldFail.isOn = false
        XCTAssertNotNil(store.save(message("/2")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        XCTAssertEqual(try paths(in: context), ["/1", "/2"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordGroup>()).map(\.records.count), [2])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), 2)
    }

    func testFailedGroupLookupIsNotTreatedAsAMissingGroup() throws {
        let defaults = try makeDefaults()
        let container = try makeContainer()
        XCTAssertNotNil(RecordStore(container: container, defaults: defaults).save(message("/1")))

        var operations = RecordStore.Operations()
        operations.findGroup = { _, _ in throw Failure.expected }
        let failing = RecordStore(container: container, defaults: defaults, operations: operations)
        XCTAssertNil(failing.save(message("/lost")))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "fetch_failed")
        XCTAssertFalse(container.mainContext.hasChanges)
        XCTAssertEqual(try paths(in: container.mainContext), ["/1"])

        ProxyRecorder.clearRecordingError(in: defaults)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    // MARK: - Total size

    func testTotalLimitDeletesTheOldestRecordsAcrossHosts() throws {
        XCTAssertEqual(ProxyRecorder.maxTotalRecordedBytes, 268_435_456)
        let store = try makeStore(maxTotalBytes: 40_000)
        let context = store.container.mainContext
        XCTAssertNotNil(store.save(message("/old", host: "old.example.com", size: 10_000)))
        for index in 0 ..< 3 {
            XCTAssertNotNil(store.save(message("/\(index)", size: 9_000)))
        }
        XCTAssertEqual(try paths(in: context), ["/old", "/0", "/1", "/2"])

        XCTAssertNotNil(store.save(message("/3", size: 9_000)))
        XCTAssertLessThanOrEqual(try ProxyRecorder.totalRecordedBytes(in: context), 35_000)
        XCTAssertEqual(try paths(in: context), ["/1", "/2", "/3"])
        // The host that lost everything is gone too, and no message is left behind.
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordGroup>()).map(\.host), [host])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), 3)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), 3)
    }

    func testPruneOldestIsBoundedPerCall() throws {
        let store = try makeStore()
        for index in 0 ..< 5 {
            XCTAssertNotNil(store.save(message("/\(index)", size: 100)))
        }
        let context = store.container.mainContext
        XCTAssertGreaterThan(try ProxyRecorder.pruneOldest(freeing: .max, batch: 2, in: context), 200)
        XCTAssertEqual(try paths(in: context), ["/2", "/3", "/4"])
    }

    // MARK: - Helpers

    @MainActor
    private final class Toggle {
        var isOn = false
    }

    private func option(_ host: String) -> ProxyOption {
        .init(host: host, paths: [], notify: false)
    }

    private func requestHead(_ path: String, host: String? = nil) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host ?? self.host])
    }

    private func message(_ path: String, host: String? = nil, size: Int = 1) -> HTTP.MessageContainer {
        let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
        response.add(ByteBuffer(repeating: 0x61, count: size))
        return .init(request: .init(head: requestHead(path, host: host)), response: response)
    }

    private func paths(in context: ModelContext) throws -> [String] {
        try context.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
    }

    private func waitForRecords(_ count: Int, in store: RecordStore) async throws -> [Record] {
        let descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.path)])
        for _ in 0 ..< 200 where try store.container.mainContext.fetchCount(descriptor) < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try store.container.mainContext.fetch(descriptor)
    }

    private func makeStore(
        defaults: UserDefaults? = nil, maxTotalBytes: Int = ProxyRecorder.maxTotalRecordedBytes, operations: RecordStore.Operations = .init(),
    ) throws -> RecordStore {
        try RecordStore(
            container: makeContainer(), defaults: defaults ?? makeDefaults(), maxTotalBytes: maxTotalBytes, operations: operations,
        )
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
