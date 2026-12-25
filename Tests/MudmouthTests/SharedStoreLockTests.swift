//
//  SharedStoreLockTests.swift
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

/// Every call opens the lock file again, so two threads exclude each other exactly like two processes do.
@MainActor
public final class SharedStoreLockTests: XCTestCase {
    private enum Failure: Error { case expected }

    func testOnlyOneHolderAtATime() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        let state = OSAllocatedUnfairLock(initialState: (holders: 0, most: 0, finished: 0))
        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            try? SharedStoreLock.withLock(lockURL: lockURL) {
                state.withLock {
                    $0.holders += 1
                    $0.most = max($0.most, $0.holders)
                }
                usleep(500)
                state.withLock {
                    $0.holders -= 1
                    $0.finished += 1
                }
            }
        }
        XCTAssertEqual(state.withLock { $0.most }, 1)
        XCTAssertEqual(state.withLock { $0.finished }, 40)
    }

    func testResultAndErrorsPassThroughAndTheLockIsReleased() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        XCTAssertThrowsError(try SharedStoreLock.withLock(lockURL: lockURL) { throw Failure.expected }) { error in
            XCTAssertTrue(error is Failure)
        }
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL) { 42 }, 42)
    }

    func testWaitingForATakenLockTimesOut() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        for timeout in [0.1, 0, -1] {
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(
                try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout) { XCTFail("Must not run") },
            ) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
                XCTAssertNotEqual(error.localizedDescription, "ERROR_SHARED_STORE_LOCK_TIMEOUT")
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertGreaterThanOrEqual(elapsed, max(0, timeout))
            XCTAssertLessThan(elapsed, 2)
        }

        // Released while another caller is already waiting.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { flock(descriptor, LOCK_UN) }
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: 10) { 42 }, 42)
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: 0) { 42 }, 42)
    }

    func testTheDefaultLockIsNeverSubstituted() throws {
        XCTAssertThrowsError(try SharedStoreLock.defaultURL { nil }) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .sharedContainerUnavailable)
            XCTAssertNotEqual(error.localizedDescription, "ERROR_APP_GROUP_UNAVAILABLE")
        }
        let directory = try makeDirectory()
        XCTAssertEqual(try SharedStoreLock.defaultURL { directory }, directory.appendingPathComponent("mudmouth-store.lock"))
        // Whether the test process may use the App Group depends on the runtime, but the outcome has to match.
        if SharedStoreLock.findSharedDirectory() == nil {
            XCTAssertThrowsError(try SharedStoreLock.withLock { XCTFail("Must not run") }) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .sharedContainerUnavailable)
            }
        } else {
            XCTAssertEqual(try SharedStoreLock.withLock { 42 }, 42)
        }
    }

    func testNothingRunsOrIsRecordedWithoutTheLock() throws {
        let directory = try makeDirectory()
        let lockURL = directory.appendingPathComponent("missing/test.lock")
        XCTAssertThrowsError(try SharedStoreLock.withLock(lockURL: lockURL) { XCTFail("Must not run") }) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOENT)
        }

        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let container = try ModelContainer.open(at: directory.appendingPathComponent("Mudmouth.sqlite"))
        XCTAssertNil(RecordStore(container: container, defaults: defaults, lockURL: lockURL).save(message("/lost")))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "save_failed")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Record>()), 0)
    }

    /// The app clears the history between two exchanges of a tunnel that already used the deleted objects.
    func testSavingContinuesAfterAnotherContainerDeletedTheHistory() throws {
        let stores = try makeStores()
        for index in 0 ..< 3 {
            XCTAssertNotNil(stores.tunnel.save(message("/\(index)")))
        }
        // Only a part of the host's records, then all of them together with their group.
        for (batch, expected) in [(2, ["/2", "/partial"]), (10, ["/all"])] {
            XCTAssertGreaterThan(try Self.deleteOldest(batch, in: stores.app, lockURL: stores.lockURL), 0)
            XCTAssertNotNil(stores.tunnel.save(message(expected.last ?? "")))
            try assertConsistent(at: stores.url, paths: expected)
        }
    }

    func testTwoContainersSaveAndDeleteConcurrently() async throws {
        // Every save prunes the oldest records, which are the ones being deleted by the other container.
        let stores = try makeStores(maxTotalBytes: 20_000)
        let (app, lockURL) = (stores.app, stores.lockURL)
        let isSaving = OSAllocatedUnfairLock(initialState: true)
        let deleter = Task.detached {
            var deleted = 0
            while isSaving.withLock({ $0 }) {
                deleted += try Self.deleteOldest(2, in: app, lockURL: lockURL)
                try await Task.sleep(for: .milliseconds(1))
            }
            return deleted
        }
        var failures = 0
        for index in 0 ..< 150 {
            if stores.tunnel.save(message("/\(index)", host: "\(index % 3).example.com", size: 4_000)) == nil {
                failures += 1
            }
            await Task.yield()
        }
        isSaving.withLock { $0 = false }
        let deleted = try await deleter.value
        XCTAssertEqual(failures, 0)
        XCTAssertGreaterThan(deleted, 0)
        XCTAssertNotNil(stores.tunnel.save(message("/last")))
        try assertConsistent(at: stores.url)
    }

    // MARK: - Helpers

    private struct Stores {
        let url: URL
        let lockURL: URL
        let tunnel: RecordStore
        let app: ModelContainer
    }

    private func makeStores(maxTotalBytes: Int = ProxyRecorder.maxTotalRecordedBytes) throws -> Stores {
        let directory = try makeDirectory()
        let url = directory.appendingPathComponent("Mudmouth.sqlite")
        let lockURL = directory.appendingPathComponent("test.lock")
        let tunnel = try RecordStore(
            container: ModelContainer.open(at: url), defaults: .init(), maxTotalBytes: maxTotalBytes, lockURL: lockURL,
        )
        return try .init(url: url, lockURL: lockURL, tunnel: tunnel, app: ModelContainer.open(at: url))
    }

    /// One batch of what the app does when the history is cleared.
    private nonisolated static func deleteOldest(_ limit: Int, in container: ModelContainer, lockURL: URL) throws -> Int {
        try SharedStoreLock.withLock(lockURL: lockURL) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])
            descriptor.fetchLimit = limit
            let records = try context.fetch(descriptor)
            for record in records {
                let (request, response) = (record.request, record.response)
                context.delete(record)
                context.delete(request)
                context.delete(response)
            }
            try context.save()
            for group in try context.fetch(FetchDescriptor<RecordGroup>()) where group.records.isEmpty {
                context.delete(group)
            }
            try context.save()
            return records.count
        }
    }

    /// Reads the file with a new container, so nothing cached by the other ones hides a damaged history.
    private func assertConsistent(at url: URL, paths: [String]? = nil) throws {
        let container = try ModelContainer.open(at: url)
        let context = container.mainContext
        let records = try context.fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)]))
        if let paths {
            XCTAssertEqual(records.map(\.path), paths)
        }
        XCTAssertEqual(records.map { $0.host?.host }, records.map(\.request.host))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), records.count)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), records.count)
        let groups = try context.fetch(FetchDescriptor<RecordGroup>())
        XCTAssertEqual(groups.reduce(0) { $0 + $1.records.count }, records.count)
        XCTAssertFalse(groups.contains(where: \.records.isEmpty))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func message(_ path: String, host: String = "example.com", size: Int = 1) -> HTTP.MessageContainer {
        let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
        response.add(ByteBuffer(repeating: 0x61, count: size))
        return .init(request: .init(head: .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host])), response: response)
    }
}
