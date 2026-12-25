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
import os
import SwiftData
import XCTest

@MainActor
public final class ProxyRecorderTests: XCTestCase {
    private enum Failure: Error { case expected }

    private let host = "example.com"

    // MARK: - Pairing

    func testPipelinedResponsesArePairedWithTheirRequestsInOrder() async throws {
        let store = try makeStore()
        let recorder = ProxyRecorder(options: [option(host)], stores: provider(store)) { true }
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
        let defaults = try makeDefaults()
        let unavailable = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected })
        let recorders = [
            ProxyRecorder(options: [option(host)], stores: unavailable) { true },
            ProxyRecorder(options: [option(host)], stores: provider(store)) { false },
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

    func testUnavailableStoreIsOpenedAgainAfterTheRetryInterval() async throws {
        let defaults = try makeDefaults()
        let container = try makeContainer()
        let opener = Opener(container: container)
        let stores = RecordStoreProvider(defaults: defaults, open: { try opener.open() }, now: { opener.now })
        let recorder = ProxyRecorder(options: [option(host)], stores: stores) { true }
        XCTAssertEqual(RecordStoreProvider.retryInterval, .seconds(10))
        XCTAssertEqual(opener.attempts, 1)

        // Within the interval nothing is opened, and every skipped exchange is flagged again.
        ProxyRecorder.clearRecordingError(in: defaults)
        opener.advance(by: .seconds(9))
        exchange("/skipped", with: recorder)
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "store_unavailable")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opener.attempts, 1)

        // A failed attempt starts a new interval.
        opener.advance(by: .seconds(1))
        exchange("/failed", with: recorder)
        try await wait { opener.attempts == 2 }
        opener.advance(by: .seconds(9))
        exchange("/skipped", with: recorder)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opener.attempts, 2)

        // The request that finds the store due is kept, and opening it does not hide the earlier losses yet.
        opener.isAvailable = true
        opener.advance(by: .seconds(1))
        recorder.requestHead(requestHead("/recorded"))
        try await wait { stores.storeOrFlag() != nil }
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "store_unavailable")
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseEnd()
        try await wait { ProxyRecorder.lastRecordingError(in: defaults) == nil }
        exchange("/next", with: recorder)
        try await wait { try self.paths(in: container.mainContext).count == 2 }
        XCTAssertEqual(try paths(in: container.mainContext), ["/recorded", "/next"])
        XCTAssertEqual(opener.attempts, 3)
    }

    func testHostsThatAreNotCapturedDoNotReportARecordingError() throws {
        let defaults = try makeDefaults()
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected })
        ProxyRecorder.clearRecordingError(in: defaults)
        exchange("/", with: ProxyRecorder(options: [option("other.example.com")], stores: stores) { true })
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    // MARK: - Hosts

    func testTheHostHeaderIsMatchedAndRecordedInItsCanonicalForm() async throws {
        for (header, configured) in [("example.com:443", host), ("Example.COM:443", host), ("example.com", "Example.com")] {
            let store = try makeStore()
            exchange("/", host: header, with: ProxyRecorder(options: [option(configured)], stores: provider(store)) { true })
            let records = try await waitForRecords(1, in: store)
            XCTAssertEqual(records.map(\.request.host), [host], header)
            // The header itself is kept as it was sent.
            XCTAssertEqual(records.first?.request.orderedHeaders.map(\.value), [header])
            XCTAssertEqual(try store.container.mainContext.fetch(FetchDescriptor<RecordGroup>()).map(\.host), [host])
        }
    }

    func testAnotherPortIsNotTheConfiguredHost() async throws {
        let store = try makeStore()
        exchange("/", host: "example.com:8443", with: ProxyRecorder(options: [option(host)], stores: provider(store)) { true })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try store.container.mainContext.fetchCount(FetchDescriptor<Record>()), 0)
    }

    func testTheConnectHostTakesPrecedenceOverTheHostHeader() async throws {
        let store = try makeStore()
        let other = "other.example.com"
        let recorder = ProxyRecorder(options: [option(host), option(other)], connectHost: "Example.com:443", stores: provider(store)) { true }
        exchange("/1", host: other, with: recorder)
        exchange("/2", host: "unknown.example.com:8443", with: recorder)
        recorder.requestHead(.init(version: .http1_0, method: .GET, uri: "/3"))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseEnd()
        let records = try await waitForRecords(3, in: store)
        XCTAssertEqual(records.map(\.path), ["/1", "/2", "/3"])
        XCTAssertEqual(records.map(\.request.host), [host, host, host])

        // A captured `Host` header does not make another connection recordable.
        exchange("/4", with: ProxyRecorder(options: [option(host)], connectHost: other, stores: provider(store)) { true })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try paths(in: store.container.mainContext), ["/1", "/2", "/3"])
    }

    // MARK: - Failures

    func testFailedSaveIsRolledBackFlaggedAndDoesNotPoisonTheNextOne() throws {
        let defaults = try makeDefaults()
        let shouldFail = TestFlag(false)
        var operations = RecordStore.Operations()
        operations.save = { context in
            if shouldFail.isOn {
                throw Failure.expected
            }
            try context.save()
        }
        let store = try makeStore(defaults: defaults, operations: operations)
        var context: ModelContext { store.container.makeContext() }

        XCTAssertNotNil(store.saveAndWait(message("/1")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))

        shouldFail.isOn = true
        // Once into the existing group and once with a new one.
        XCTAssertNil(store.saveAndWait(message("/lost")))
        XCTAssertNil(store.saveAndWait(message("/lost", host: "other.example.com")))
        XCTAssertFalse(store.hasPendingChanges)
        XCTAssertEqual(ProxyRecorder.recordingErrorKey, "mudmouth.recording.lastError")
        XCTAssertEqual(defaults.string(forKey: ProxyRecorder.recordingErrorKey), "save_failed")

        shouldFail.isOn = false
        XCTAssertNotNil(store.saveAndWait(message("/2")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        XCTAssertEqual(try paths(in: context), ["/1", "/2"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordGroup>()).map(\.records.count), [2])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), 2)
    }

    func testFailedGroupLookupIsNotTreatedAsAMissingGroup() throws {
        let defaults = try makeDefaults()
        let container = try makeContainer()
        XCTAssertNotNil(RecordStore(container: container, defaults: defaults).saveAndWait(message("/1")))

        var operations = RecordStore.Operations()
        operations.findGroup = { _, _ in throw Failure.expected }
        let failing = RecordStore(container: container, defaults: defaults, operations: operations)
        XCTAssertNil(failing.saveAndWait(message("/lost")))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "fetch_failed")
        XCTAssertFalse(failing.hasPendingChanges)
        XCTAssertEqual(try paths(in: container.mainContext), ["/1"])

        ProxyRecorder.clearRecordingError(in: defaults)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
    }

    // MARK: - Total size

    func testTotalLimitDeletesTheOldestRecordsAcrossHosts() throws {
        XCTAssertEqual(ProxyRecorder.maxTotalRecordedBytes, 268_435_456)
        let store = try makeStore(maxTotalBytes: 40_000)
        var context: ModelContext { store.container.makeContext() }
        XCTAssertNotNil(store.saveAndWait(message("/old", host: "old.example.com", size: 10_000)))
        for index in 0 ..< 3 {
            XCTAssertNotNil(store.saveAndWait(message("/\(index)", size: 9_000)))
        }
        XCTAssertEqual(try paths(in: context), ["/old", "/0", "/1", "/2"])

        XCTAssertNotNil(store.saveAndWait(message("/3", size: 9_000)))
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
            XCTAssertNotNil(store.saveAndWait(message("/\(index)", size: 100)))
        }
        var context: ModelContext { store.container.makeContext() }
        let freed = try ProxyRecorder.pruneOldest(freeing: .max, batch: 2, in: context)
        XCTAssertEqual(freed.records, 2)
        XCTAssertGreaterThan(freed.bytes, 200)
        XCTAssertEqual(try paths(in: context), ["/2", "/3", "/4"])
    }

    // MARK: - Helpers

    /// A shared store that fails to open until it is made available, and a clock that only moves on request.
    private final class Opener: Sendable {
        private struct State {
            var attempts = 0
            var isAvailable = false
            var now: ContinuousClock.Instant = .now
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let container: ModelContainer

        init(container: ModelContainer) {
            self.container = container
        }

        var attempts: Int { state.withLock { $0.attempts } }
        var now: ContinuousClock.Instant { state.withLock { $0.now } }
        var isAvailable: Bool {
            get { state.withLock { $0.isAvailable } }
            set { state.withLock { $0.isAvailable = newValue } }
        }

        func advance(by duration: Duration) {
            state.withLock { $0.now += duration }
        }

        func open() throws -> ModelContainer {
            let isAvailable = state.withLock { state in
                state.attempts += 1
                return state.isAvailable
            }
            guard isAvailable else { throw Failure.expected }
            return container
        }
    }

    private func provider(_ store: RecordStore) -> RecordStoreProvider {
        let container = store.container
        return .init(defaults: .init(), open: { container })
    }

    private func exchange(_ path: String, host: String? = nil, with recorder: ProxyRecorder) {
        recorder.requestHead(requestHead(path, host: host))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseEnd()
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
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
