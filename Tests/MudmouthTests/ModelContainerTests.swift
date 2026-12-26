//
//  ModelContainerTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import SwiftData
import XCTest

/// Works on temporary files only; the shared App Group store is never opened or removed here.
@MainActor
public final class ModelContainerTests: XCTestCase {
    private enum Failure: Error { case expected }

    func testTheSharedStoreIsExcludedFromBackupBeforeItIsCreated() throws {
        let url = try makeStoreURL()
        let directory = url.deletingLastPathComponent()
        XCTAssertFalse(try BackupExclusion().isExcluded(directory))
        let isStoreMissing = OSAllocatedUnfairLock(initialState: false)
        var exclusion = BackupExclusion()
        exclusion.isExcluded = { directory in
            isStoreMissing.withLock { $0 = !FileManager.default.fileExists(atPath: url.path) }
            return try BackupExclusion().isExcluded(directory)
        }

        let container = try ModelContainer.openShared(in: .init(), directory: { directory }, backupExclusion: exclusion)
        XCTAssertEqual(container.configurations.map(\.url), [url])
        XCTAssertTrue(isStoreMissing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try BackupExclusion().isExcluded(directory))
    }

    func testTheSharedStoreIsNotOpenedWithoutBackupExclusion() throws {
        let url = try makeStoreURL()
        let directory = url.deletingLastPathComponent()
        let cache = SharedContainerCache()
        func open(_ exclusion: BackupExclusion) throws -> ModelContainer {
            try ModelContainer.openShared(in: cache, directory: { directory }, backupExclusion: exclusion)
        }

        XCTAssertThrowsError(try open(.init(exclude: { _ in throw Failure.expected }))) { XCTAssertTrue($0 is Failure) }
        XCTAssertThrowsError(try open(.init(exclude: { _ in }, isExcluded: { _ in throw Failure.expected }))) { XCTAssertTrue($0 is Failure) }
        // Reported as a success, but without any effect on the disk.
        XCTAssertThrowsError(try open(.init(exclude: { _ in }))) { error in
            XCTAssertEqual(error as? SharedStoreError, .backupExclusionFailed)
            XCTAssertNotEqual(error.localizedDescription, "ERROR_BACKUP_EXCLUSION_FAILED")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        // The failures are not kept, so a later attempt succeeds and its container is reused.
        let container = try open(.init())
        XCTAssertIdentical(try open(.init(exclude: { _ in throw Failure.expected })), container)
    }

    func testUnreadableStoreThrowsAndIsUsableAfterRemoval() throws {
        let url = try makeStoreURL()
        try Data(repeating: 0x5A, count: 8_192).write(to: url)
        XCTAssertThrowsError(try ModelContainer.open(at: url))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Opening must never delete the store")

        try ModelContainer.removeStore(at: url)
        let container = try ModelContainer.open(at: url)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Record>()), 0)
    }

    func testRemoveStoreDeletesOnlyTheStoreAndItsSiblings() throws {
        let url = try makeStoreURL()
        let other = url.deletingLastPathComponent().appendingPathComponent("Other.sqlite")
        for path in [url.path, url.path + "-wal", url.path + "-shm", other.path] {
            try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        }
        try ModelContainer.removeStore(at: url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["Other.sqlite"])
        // Nothing left to remove is not an error.
        XCTAssertNoThrow(try ModelContainer.removeStore(at: url))
    }

    func testStoreOfThePreviousVersionIsMigrated() throws {
        let url = try makeStoreURL()
        try PreviousSchema.write(to: url)

        // The context does not keep its container alive.
        let container = try ModelContainer.open(at: url)
        let context = container.mainContext
        let record = try XCTUnwrap(context.fetch(FetchDescriptor<Record>()).first)
        XCTAssertEqual(record.path, "/old")
        XCTAssertEqual(record.host?.host, "example.com")
        XCTAssertEqual(record.storedByteCount, 0)
        XCTAssertNil(record.cachedStatusCode)
        XCTAssertNil(record.cachedStatusPhrase)
        XCTAssertEqual(record.code, 200)
        XCTAssertEqual(record.phrase, "OK")
        XCTAssertNil(record.request.rawHeadersData)
        XCTAssertFalse(record.request.isBodyTruncated)
        XCTAssertFalse(record.response.isBodyTruncated)
        XCTAssertEqual(record.request.orderedHeaders, [HeaderField(name: "Host", value: "example.com")])
        XCTAssertEqual(record.response.cookies.values.map(\.key), ["a", "b"])

        let expected = record.request.header.count + 4 + record.response.header.count + 2
        XCTAssertEqual(try ProxyRecorder.measureLegacyRecords(in: context), expected)
        XCTAssertNil(try ProxyRecorder.measureLegacyRecords(in: context))
        XCTAssertEqual(record.cachedStatusCode, 200)
        XCTAssertEqual(record.cachedStatusPhrase, "OK")
        XCTAssertEqual(try ProxyRecorder.totalRecordedBytes(in: context), expected)
        // New captures join the migrated history.
        XCTAssertNotNil(RecordStore(container: container, defaults: .init()).saveAndWait(.init(
            request: .init(head: .init(version: .http1_1, method: .GET, uri: "/new", headers: ["Host": "example.com"])),
            response: .init(head: .init(version: .http1_1, status: .ok)),
        )))
        XCTAssertEqual(try context.fetch(FetchDescriptor<RecordGroup>()).map(\.records.count), [2])
    }

    func testResettingWaitsForTheLockAndDeletesNothingWithoutIt() throws {
        let url = try makeStoreURL()
        let directory = url.deletingLastPathComponent()
        let cache = SharedContainerCache()
        let opened = try ModelContainer.openShared(in: cache, directory: { directory })
        opened.mainContext.insert(RecordGroup(host: "example.com", records: []))
        try opened.mainContext.save()

        // Another process is writing.
        let lockURL = directory.appendingPathComponent("mudmouth-store.lock")
        let lock = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try ModelContainer.resetSharedStore(in: cache, directory: directory, lockTimeout: 0.1)) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // The store is still there, so it must not be opened a second time either.
        XCTAssertIdentical(try ModelContainer.openShared(in: cache, directory: { directory }), opened)
        XCTAssertEqual(try opened.makeContext().fetchCount(FetchDescriptor<RecordGroup>()), 1)

        // It finishes while the reset is waiting.
        let isReleased = TestFlag(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            isReleased.isOn = true
            close(lock)
        }
        try ModelContainer.resetSharedStore(in: cache, directory: directory)
        XCTAssertTrue(isReleased.isOn)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + suffix), suffix)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        let reopened = try ModelContainer.openShared(in: cache, directory: { directory })
        XCTAssertNotIdentical(reopened, opened)
        XCTAssertEqual(try reopened.makeContext().fetchCount(FetchDescriptor<RecordGroup>()), 0)
    }

    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("Mudmouth.sqlite")
    }
}

/// The models as they were before ordered headers, the truncation flag and the stored size.
private enum PreviousSchema {
    @Model
    final class RecordGroup {
        @Attribute(.unique) var host: String
        @Relationship(deleteRule: .cascade, inverse: \PreviousSchema.Record.host) var records: [PreviousSchema.Record]

        init(host: String, records: [PreviousSchema.Record]) {
            self.host = host
            self.records = records
        }
    }

    @Model
    final class Record {
        @Attribute(.unique) var id = UUID()
        var capturedAt: Date = Date()
        var method: String
        var path: String
        var host: PreviousSchema.RecordGroup?
        @Relationship(deleteRule: .cascade) var request: PreviousSchema.Request
        @Relationship(deleteRule: .cascade) var response: PreviousSchema.Response

        init(method: String, path: String, request: PreviousSchema.Request, response: PreviousSchema.Response) {
            self.method = method
            self.path = path
            self.request = request
            self.response = response
        }
    }

    @Model
    final class Request {
        @Attribute(.unique) var id = UUID()
        var version = "HTTP/1.1"
        var host: String
        var path: String
        var header: Data
        var method = "GET"
        var data: Data?

        init(host: String, path: String, header: Data, data: Data?) {
            self.host = host
            self.path = path
            self.header = header
            self.data = data
        }
    }

    @Model
    final class Response {
        @Attribute(.unique) var id = UUID()
        var header: Data
        var data: Data?
        var code: UInt = 200
        var phrase = "OK"

        init(header: Data, data: Data?) {
            self.header = header
            self.data = data
        }
    }

    @MainActor
    static func write(to url: URL) throws {
        let container = try ModelContainer(
            for: PreviousSchema.RecordGroup.self, PreviousSchema.Record.self,
            configurations: ModelConfiguration(url: url, cloudKitDatabase: .none),
        )
        let record = try PreviousSchema.Record(
            method: "GET", path: "/old",
            request: .init(
                host: "example.com", path: "/old", header: JSONSerialization.data(withJSONObject: ["Host": "example.com"]), data: Data("body".utf8),
            ),
            response: .init(
                header: JSONSerialization.data(withJSONObject: ["Set-Cookie": "a=1; Path=/; b=2; Secure"]), data: Data("ok".utf8),
            ),
        )
        container.mainContext.insert(PreviousSchema.RecordGroup(host: "example.com", records: [record]))
        try container.mainContext.save()
    }
}
