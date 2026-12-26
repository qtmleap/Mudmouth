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
        let descriptor = try takeLock(at: lockURL)
        defer { close(descriptor) }

        for timeout in [0.1, 0, -1] {
            let start = ContinuousClock.now
            XCTAssertThrowsError(
                try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout) { XCTFail("Must not run") },
            ) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
                XCTAssertNotEqual(error.localizedDescription, "ERROR_SHARED_STORE_LOCK_TIMEOUT")
            }
            let elapsed = start.duration(to: .now) / .seconds(1)
            XCTAssertGreaterThanOrEqual(elapsed, max(0, timeout))
            XCTAssertLessThan(elapsed, 2)
        }

        // Released while another caller is already waiting.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { flock(descriptor, LOCK_UN) }
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: 10) { 42 }, 42)
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: 0) { 42 }, 42)
    }

    /// Values that do not fit in a `Duration` wait as well.
    func testAnUnlimitedTimeoutWaitsForTheLock() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        for timeout in [TimeInterval.infinity, .greatestFiniteMagnitude] {
            let descriptor = try takeLock(at: lockURL)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { close(descriptor) }
            XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout) { 42 }, 42)
        }
    }

    func testWaitingForATakenLockCanBeCancelled() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        for timeout in [10, nil] as [TimeInterval?] {
            let descriptor = try takeLock(at: lockURL)
            // Ends the wait if it cannot be cancelled, so the test fails instead of hanging.
            let release = DispatchWorkItem { flock(descriptor, LOCK_UN) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: release)
            let cancelledAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { cancelledAt.withLock { $0 = .now } }
            XCTAssertThrowsError(
                try SharedStoreLock.withLock(
                    lockURL: lockURL, timeout: timeout, shouldCancel: { cancelledAt.withLock { $0 != nil } },
                ) { XCTFail("Must not run") },
            ) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .cancelled)
                XCTAssertNotEqual(error.localizedDescription, "ERROR_SHARED_STORE_LOCK_CANCELLED")
            }
            let elapsed = try XCTUnwrap(cancelledAt.withLock { $0 }).duration(to: .now)
            XCTAssertLessThan(elapsed, .milliseconds(200))
            release.cancel()
            close(descriptor)
        }
    }

    func testNothingRunsWhenAlreadyCancelled() throws {
        let lockURL = try makeDirectory().appendingPathComponent("test.lock")
        for timeout in [10, 0, nil] as [TimeInterval?] {
            XCTAssertThrowsError(
                try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: { true }) { XCTFail("Must not run") },
            ) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .cancelled)
            }
            XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: { false }) { 42 }, 42)
        }
    }

    func testSavingGivesUpWhileTheLockStaysTaken() throws {
        let stores = try makeStores(lockTimeout: 0.1)
        let descriptor = try takeLock(at: stores.lockURL)
        defer { close(descriptor) }

        let start = ContinuousClock.now
        XCTAssertNil(stores.tunnel.saveAndWait(message("/lost")))
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(100))
        XCTAssertLessThan(elapsed, .seconds(2))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: stores.defaults), "save_failed")
        try assertConsistent(at: stores.url, paths: [])

        // Nothing of the lost exchange is left behind to be saved with the next one.
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertNotNil(stores.tunnel.saveAndWait(message("/next")))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: stores.defaults))
        try assertConsistent(at: stores.url, paths: ["/next"])
    }

    func testFollowUpPruningGivesUpWhileTheLockStaysTaken() async throws {
        let passes = OSAllocatedUnfairLock(initialState: 0)
        var operations = RecordStore.Operations()
        operations.pruneHost = { _, _ in
            passes.withLock { passes in
                passes += 1
                return passes == 1
            }
        }
        let stores = try makeStores(operations: operations, lockTimeout: 0.1)
        XCTAssertNotNil(stores.tunnel.saveAndWait(message("/first"), isPausing: true))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: stores.defaults))
        let descriptor = try takeLock(at: stores.lockURL)
        defer { close(descriptor) }
        stores.tunnel.writer.queue.resume()

        let start = ContinuousClock.now
        while ProxyRecorder.lastRecordingError(in: stores.defaults) == nil, start.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: stores.defaults), "retention_failed")
        XCTAssertEqual(passes.withLock { $0 }, 1)

        // The host is still known to be over its limit, so the next exchange continues.
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertNotNil(stores.tunnel.saveAndWait(message("/other", host: "other.example.com")))
        XCTAssertEqual(passes.withLock { $0 }, 3)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: stores.defaults))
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
        XCTAssertNil(RecordStore(container: container, defaults: defaults, lockURL: lockURL).saveAndWait(message("/lost")))
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "save_failed")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Record>()), 0)
    }

    /// The app clears the history between two exchanges of a tunnel that already used the deleted objects.
    func testSavingContinuesAfterAnotherContainerDeletedTheHistory() throws {
        let stores = try makeStores()
        for index in 0 ..< 3 {
            XCTAssertNotNil(stores.tunnel.saveAndWait(message("/\(index)")))
        }
        // Only a part of the host's records, then all of them together with their group.
        for (batch, expected) in [(2, ["/2", "/partial"]), (10, ["/all"])] {
            XCTAssertGreaterThan(try Self.deleteOldest(batch, in: stores.app, lockURL: stores.lockURL), 0)
            XCTAssertNotNil(stores.tunnel.saveAndWait(message(expected.last ?? "")))
            try assertConsistent(at: stores.url, paths: expected)
        }
    }

    func testTwoContainersSaveAndDeleteConcurrently() throws {
        // Every save prunes the oldest records, which are the ones being deleted by the other container.
        let stores = try makeStores(maxTotalBytes: 20_000)
        let isSaving = OSAllocatedUnfairLock(initialState: true)
        let result = OSAllocatedUnfairLock<Result<Int, any Error>?>(initialState: nil)
        let deleter = DispatchGroup()
        Self.startDeleting(at: stores.url, lockURL: stores.lockURL, while: isSaving, result: result, group: deleter)
        var failures = 0
        for index in 0 ..< 150 {
            if stores.tunnel.saveAndWait(message("/\(index)", host: "\(index % 3).example.com", size: 4_000)) == nil {
                failures += 1
            }
        }
        isSaving.withLock { $0 = false }
        XCTAssertEqual(deleter.wait(timeout: .now() + 30), .success)
        let deleted = try XCTUnwrap(result.withLock { $0 }).get()
        XCTAssertEqual(failures, 0)
        XCTAssertGreaterThan(deleted, 0)
        XCTAssertNotNil(stores.tunnel.saveAndWait(message("/last")))
        try assertConsistent(at: stores.url)
    }

    // MARK: - Helpers

    private struct Stores {
        let url: URL
        let lockURL: URL
        let defaults: UserDefaults
        let tunnel: RecordStore
        let app: ModelContainer
    }

    private func makeStores(
        maxTotalBytes: Int = ProxyRecorder.maxTotalRecordedBytes,
        operations: RecordStore.Operations = .init(),
        lockTimeout: TimeInterval = 5,
    ) throws -> Stores {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = try makeDirectory()
        let url = directory.appendingPathComponent("Mudmouth.sqlite")
        let lockURL = directory.appendingPathComponent("test.lock")
        let tunnel = try RecordStore(
            container: ModelContainer.open(at: url),
            defaults: defaults,
            maxTotalBytes: maxTotalBytes,
            operations: operations,
            lockURL: lockURL,
            lockTimeout: lockTimeout,
        )
        return try .init(url: url, lockURL: lockURL, defaults: defaults, tunnel: tunnel, app: ModelContainer.open(at: url))
    }

    /// Keeps the lock taken, like another process would, until the returned descriptor is unlocked or closed.
    private func takeLock(at lockURL: URL) throws -> Int32 {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return descriptor
    }

    /// Deletes from a thread and a container of its own until `isSaving` is `false`, then stores how many records that were.
    /// Not a `Task`: the region-based isolation checker of Xcode 26.6 does not understand one that does this.
    private nonisolated static func startDeleting(
        at url: URL,
        lockURL: URL,
        while isSaving: OSAllocatedUnfairLock<Bool>,
        result: OSAllocatedUnfairLock<Result<Int, any Error>?>,
        group: DispatchGroup,
    ) {
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            let outcome = Result { try deleteRepeatedly(at: url, lockURL: lockURL, while: isSaving) }
            result.withLock { $0 = outcome }
        }
    }

    private nonisolated static func deleteRepeatedly(
        at url: URL, lockURL: URL, while isSaving: OSAllocatedUnfairLock<Bool>,
    ) throws -> Int {
        let app = try ModelContainer.open(at: url)
        var deleted = 0
        while isSaving.withLock({ $0 }) {
            deleted += try deleteOldest(2, in: app, lockURL: lockURL)
            Thread.sleep(forTimeInterval: 0.001)
        }
        return deleted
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
