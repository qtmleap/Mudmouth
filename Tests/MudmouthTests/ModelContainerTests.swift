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
        let directory = try makeDirectory()
        let url = directory.appendingPathComponent("History/Mudmouth.sqlite")
        let isStoreMissing = OSAllocatedUnfairLock(initialState: false)
        let recorder = ExclusionRecorder { isStoreMissing.withLock { $0 = !FileManager.default.fileExists(atPath: url.path) } }

        let container = try ModelContainer.openShared(in: .init(), directory: { directory }, backupExclusion: recorder.exclusion)
        XCTAssertEqual(container.configurations.map(\.url.path), [url.path])
        XCTAssertTrue(isStoreMissing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        assertOnlyHistoryIsExcluded(in: directory, by: recorder)
        // The sandbox of a device denies this for the root of the App Group container.
        XCTAssertFalse(try BackupExclusion().isExcluded(directory))
        XCTAssertTrue(try BackupExclusion().isExcluded(directory.appendingPathComponent("History")))
    }

    func testTheSharedStoreIsNeitherOpenedNorMovedWithoutBackupExclusion() throws {
        for hasLegacyStore in [false, true] {
            let directory = try makeDirectory()
            if hasLegacyStore {
                try writeLegacyStore(to: directory)
            }
            let files = try contents(of: directory)
            let cache = SharedContainerCache()
            func open(_ exclusion: BackupExclusion) throws -> ModelContainer {
                try ModelContainer.openShared(in: cache, directory: { directory }, backupExclusion: exclusion)
            }

            XCTAssertThrowsError(try open(.init(exclude: { _ in throw Failure.expected }))) { XCTAssertTrue($0 is Failure) }
            XCTAssertThrowsError(try open(.init(exclude: { _ in }, isExcluded: { _ in throw Failure.expected }))) {
                XCTAssertTrue($0 is Failure)
            }
            // Reported as a success, but without any effect on the disk.
            XCTAssertThrowsError(try open(.init(exclude: { _ in }))) { error in
                XCTAssertEqual(error as? SharedStoreError, .backupExclusionFailed)
                XCTAssertNotEqual(error.localizedDescription, "ERROR_BACKUP_EXCLUSION_FAILED")
            }
            XCTAssertNil(cache.opened)
            XCTAssertEqual(try contents(of: directory.appendingPathComponent("History")), [:])
            // Opening the store takes the lock, whose file stays.
            XCTAssertEqual(try contents(of: directory).filter { $0.key != "mudmouth-store.lock" }, files)

            // The failures are not kept, so a later attempt succeeds and its container is reused.
            let container = try open(.init())
            XCTAssertEqual(try hosts(in: container), hasLegacyStore ? ["example.com"] : [])
            XCTAssertIdentical(try open(.init(exclude: { _ in throw Failure.expected })), container)
        }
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
        let directory = try makeDirectory()
        let url = directory.appendingPathComponent("History/Mudmouth.sqlite")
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
}

// MARK: - Helpers

extension ModelContainerTests {
    static let storeNames = ["Mudmouth.sqlite", "Mudmouth.sqlite-shm", "Mudmouth.sqlite-wal"]
    static let markerName = ".migrating-legacy"

    /// Excludes for real, and remembers for which directories that was attempted or checked.
    struct ExclusionRecorder {
        let urls = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let exclusion: BackupExclusion

        /// - Parameter onCheck: Runs when the exclusion is about to be read back.
        init(onCheck: @escaping @Sendable () throws -> Void) {
            exclusion = .init(exclude: { [urls] url in
                urls.withLock { $0.append(url) }
                try BackupExclusion().exclude(url)
            }, isExcluded: { [urls] url in
                urls.withLock { $0.append(url) }
                try onCheck()
                return try BackupExclusion().isExcluded(url)
            })
        }
    }

    func assertOnlyHistoryIsExcluded(in directory: URL, by recorder: ExclusionRecorder, line: UInt = #line) {
        let urls = recorder.urls.withLock { $0 }
        XCTAssertFalse(urls.isEmpty, line: line)
        for url in urls {
            XCTAssertNotEqual(url.standardizedFileURL.path, directory.standardizedFileURL.path, line: line)
            XCTAssertEqual(url, directory.appendingPathComponent("History", isDirectory: true), line: line)
        }
    }

    /// Leaves the files as they are when the process ends without closing the store: the record is not in the SQLite file yet.
    func writeLegacyStore(to directory: URL) throws {
        let url = try makeStoreURL()
        let container = try ModelContainer.open(at: url)
        container.mainContext.insert(RecordGroup(host: "example.com", records: []))
        try container.mainContext.save()
        try withExtendedLifetime(container) {
            for name in Self.storeNames {
                let source = url.deletingLastPathComponent().appendingPathComponent(name)
                try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(name))
            }
        }
    }

    func hosts(in container: ModelContainer) throws -> [String] {
        try container.makeContext().fetch(FetchDescriptor<RecordGroup>()).map(\.host)
    }

    /// The files of a directory by name, without its subdirectories.
    func contents(of directory: URL) throws -> [String: Data] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        return try urls.reduce(into: [:]) { files, url in
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true {
                files[url.lastPathComponent] = try Data(contentsOf: url)
            }
        }
    }

    func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func makeStoreURL() throws -> URL {
        try makeDirectory().appendingPathComponent("Mudmouth.sqlite")
    }
}
