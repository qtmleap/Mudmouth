//
//  ModelContainerTests+LegacyStore.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import SQLite3
import SwiftData
import XCTest

/// The store of an older version, which is in the root of the shared directory.
extension ModelContainerTests {
    func testALegacyStoreIsMovedWithItsWriteAheadLog() throws {
        let directory = try makeDirectory()
        try writeLegacyStore(to: directory)
        let files = try contents(of: directory)
        XCTAssertEqual(files.keys.sorted(), Self.storeNames)
        // The record is in the write-ahead log only, so it would be lost without that.
        let incomplete = try makeStoreURL()
        try XCTUnwrap(files["Mudmouth.sqlite"]).write(to: incomplete)
        XCTAssertNotEqual(try? hosts(in: ModelContainer.open(at: incomplete)), ["example.com"])

        // Nothing is moved before the new directory is excluded.
        let recorder = ExclusionRecorder {
            let history = directory.appendingPathComponent("History")
            let isMoved = FileManager.default.fileExists(atPath: history.appendingPathComponent("Mudmouth.sqlite").path)
            XCTAssertTrue(try !isMoved || BackupExclusion().isExcluded(history))
        }
        let container = try ModelContainer.openShared(in: .init(), directory: { directory }, backupExclusion: recorder.exclusion)
        XCTAssertEqual(container.configurations.map(\.url.path), [directory.appendingPathComponent("History/Mudmouth.sqlite").path])
        XCTAssertEqual(try hosts(in: container), ["example.com"])
        assertOnlyHistoryIsExcluded(in: directory, by: recorder)
        XCTAssertEqual(try contents(of: directory).keys.sorted(), ["mudmouth-store.lock"])
    }

    func testALegacyStoreOfThePreviousSchemaIsMoved() throws {
        let directory = try makeDirectory()
        try PreviousSchema.write(to: directory.appendingPathComponent("Mudmouth.sqlite"))
        let container = try ModelContainer.openShared(in: .init(), directory: { directory })
        XCTAssertEqual(try container.makeContext().fetch(FetchDescriptor<Record>()).map(\.path), ["/old"])
        XCTAssertEqual(try contents(of: directory).keys.sorted(), ["mudmouth-store.lock"])
    }

    func testALegacyStoreDoesNotReplaceTheCurrentOne() throws {
        let directory = try makeDirectory()
        let current = try ModelContainer.openShared(in: .init(), directory: { directory })
        current.mainContext.insert(RecordGroup(host: "current.example.com", records: []))
        try current.mainContext.save()
        try writeLegacyStore(to: directory)
        let files = try contents(of: directory)

        let container = try ModelContainer.openShared(in: .init(), directory: { directory })
        XCTAssertEqual(try hosts(in: container), ["current.example.com"])
        XCTAssertEqual(try contents(of: directory), files)
    }

    func testAnInterruptedMoveLosesNothingAndIsContinued() throws {
        let directory = try makeDirectory()
        try writeLegacyStore(to: directory)
        let files = try contents(of: directory)
        let log = directory.appendingPathComponent("Mudmouth.sqlite-wal")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: log.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: log.path) }
        let cache = SharedContainerCache()
        XCTAssertThrowsError(try ModelContainer.openShared(in: cache, directory: { directory }))
        XCTAssertNil(cache.opened)
        let remaining = try contents(of: directory)
        for name in ["Mudmouth.sqlite", "Mudmouth.sqlite-wal"] {
            XCTAssertEqual(remaining[name], files[name], name)
        }
        let history = directory.appendingPathComponent("History")
        XCTAssertEqual(try contents(of: history).keys.sorted(), [Self.markerName, "Mudmouth.sqlite-shm"])

        // This time the process ended right before the last step.
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: log.path)
        try FileManager.default.moveItem(at: log, to: history.appendingPathComponent("Mudmouth.sqlite-wal"))
        let container = try ModelContainer.openShared(in: cache, directory: { directory })
        XCTAssertEqual(try hosts(in: container), ["example.com"])
        XCTAssertEqual(try contents(of: directory).keys.sorted(), ["mudmouth-store.lock"])
        XCTAssertNil(try contents(of: history)[Self.markerName])
    }

    func testALegacyStoreIsNotPairedWithTheWriteAheadLogOfAnotherStore() throws {
        let directory = try makeDirectory()
        // Closed properly, so everything is in the SQLite file.
        let legacyURL = directory.appendingPathComponent("Mudmouth.sqlite")
        try writeClosedStore(to: legacyURL, host: "legacy.example.com")
        // Left by a store that is gone. Its log is valid, so SQLite would apply it to whatever it is next to.
        let other = try makeDirectory()
        try writeLegacyStore(to: other)
        let history = directory.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        for name in ["Mudmouth.sqlite-shm", "Mudmouth.sqlite-wal"] {
            try FileManager.default.moveItem(at: other.appendingPathComponent(name), to: history.appendingPathComponent(name))
        }
        let paired = try makeStoreURL()
        try FileManager.default.copyItem(at: legacyURL, to: paired)
        try FileManager.default.copyItem(atPath: history.path + "/Mudmouth.sqlite-wal", toPath: paired.path + "-wal")
        let pairedHosts = try? hosts(in: ModelContainer.open(at: paired))
        XCTAssertNotEqual(pairedHosts, ["legacy.example.com"], "The log must be one that does damage")

        let container = try ModelContainer.openShared(in: .init(), directory: { directory })
        XCTAssertEqual(try hosts(in: container), ["legacy.example.com"])
        XCTAssertEqual(try contents(of: directory).keys.sorted(), ["mudmouth-store.lock"])
        XCTAssertNil(try contents(of: history)[Self.markerName])
    }

    func testTheMarkerOfACompletedMoveIsNotKept() throws {
        let directory = try makeDirectory()
        _ = try ModelContainer.openShared(in: .init(), directory: { directory })
        // The process ended between the last step and the removal of the marker.
        let marker = directory.appendingPathComponent("History").appendingPathComponent(Self.markerName)
        try Data().write(to: marker)
        _ = try ModelContainer.openShared(in: .init(), directory: { directory })
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testAStoreThatCannotBeLookedUpIsNotTakenForMissing() throws {
        let directory = try makeDirectory()
        try writeLegacyStore(to: directory)
        let legacyURL = directory.appendingPathComponent("Mudmouth.sqlite")
        try denyLookup(of: legacyURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path), "Must look like a missing file")

        let cache = SharedContainerCache()
        XCTAssertThrowsError(try ModelContainer.openShared(in: cache, directory: { directory })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EACCES)
        }
        XCTAssertNil(cache.opened)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("History").path))

        try allowLookup(of: legacyURL)
        XCTAssertEqual(try hosts(in: ModelContainer.openShared(in: cache, directory: { directory })), ["example.com"])
    }

    func testOnlyAnOpenContainerIsReturnedWithoutTheLock() throws {
        let directory = try makeDirectory()
        let cache = SharedContainerCache()
        // There is nothing to move, but another process may be resetting the store.
        let lock = Darwin.open(directory.appendingPathComponent("mudmouth-store.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try ModelContainer.openShared(in: cache, directory: { directory }, lockTimeout: 0.1)) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertNil(cache.opened)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("History").path))

        let isReleased = TestFlag(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            isReleased.isOn = true
            flock(lock, LOCK_UN)
        }
        let container = try ModelContainer.openShared(in: cache, directory: { directory }, lockTimeout: 30)
        XCTAssertTrue(isReleased.isOn, "Must wait for the lock")

        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0, "Must not be held once the store is open")
        defer { close(lock) }
        // Would throw at once if it needed the lock.
        XCTAssertIdentical(try ModelContainer.openShared(in: cache, directory: { directory }, lockTimeout: 0), container)
    }

    func testMovingALegacyStoreWaitsForTheLockWithoutLockingTheCache() throws {
        let directory = try makeDirectory()
        try writeLegacyStore(to: directory)
        let files = try contents(of: directory)
        let lock = Darwin.open(directory.appendingPathComponent("mudmouth-store.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        let cache = SharedContainerCache()
        XCTAssertThrowsError(try ModelContainer.openShared(in: cache, directory: { directory }, lockTimeout: 0.1)) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertEqual(try contents(of: directory).filter { $0.key != "mudmouth-store.lock" }, files)

        let result = OSAllocatedUnfairLock<Result<ModelContainer, any Error>?>(initialState: nil)
        let (isStarted, isFinished) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        DispatchQueue.global().async {
            let opened = Result {
                let findDirectory = {
                    isStarted.signal()
                    return directory
                }
                return try ModelContainer.openShared(in: cache, directory: findDirectory, lockTimeout: 30)
            }
            result.withLock { $0 = opened }
            isFinished.signal()
        }
        XCTAssertEqual(isStarted.wait(timeout: .now() + 10), .success)
        usleep(200_000)
        // A reset that holds the store lock needs the cache next, and must get it.
        let started = ContinuousClock.now
        XCTAssertNil(cache.opened)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertTrue(result.withLock { $0 == nil }, "Must wait for the lock")

        // The other process moves the store itself before it releases the lock.
        let history = directory.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        for name in Self.storeNames.reversed() {
            try FileManager.default.moveItem(at: directory.appendingPathComponent(name), to: history.appendingPathComponent(name))
        }
        close(lock)
        XCTAssertEqual(isFinished.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(try hosts(in: XCTUnwrap(result.withLock { $0 }).get()), ["example.com"])
    }

    func testResettingRemovesTheStoresAtBothLocations() throws {
        let directory = try makeDirectory()
        let history = directory.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        for url in [directory, history] {
            for name in Self.storeNames + ["Other.sqlite"] {
                try Data("x".utf8).write(to: url.appendingPathComponent(name))
            }
        }
        try Data().write(to: history.appendingPathComponent(Self.markerName))
        try ModelContainer.resetSharedStore(in: .init(), directory: directory)
        XCTAssertEqual(try contents(of: history).keys.sorted(), ["Other.sqlite"])
        XCTAssertEqual(try contents(of: directory).keys.sorted(), ["Other.sqlite", "mudmouth-history-epoch.json", "mudmouth-store.lock"])

        // Neither of them comes back.
        XCTAssertEqual(try hosts(in: ModelContainer.openShared(in: .init(), directory: { directory })), [])
    }

    // MARK: - Helpers

    /// Leaves everything in the SQLite file, without a write-ahead log next to it.
    private func writeClosedStore(to url: URL, host: String) throws {
        try autoreleasepool {
            let container = try ModelContainer.open(at: url)
            container.mainContext.insert(RecordGroup(host: host, records: []))
            try container.mainContext.save()
        }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil), SQLITE_OK)
        for suffix in ["-shm", "-wal"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    /// Makes `lstat` fail with `EACCES`, while the directory and the other files in it stay accessible.
    private func denyLookup(of url: URL) throws {
        // The group is `everyone`.
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:readattr,readsecurity\n"
        let list = try XCTUnwrap(acl_from_text(text))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        XCTAssertEqual(acl_set_file(url.path, ACL_TYPE_EXTENDED, list), 0, String(cString: strerror(errno)))
    }

    private func allowLookup(of url: URL) throws {
        let list = try XCTUnwrap(acl_init(1))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        XCTAssertEqual(acl_set_file(url.path, ACL_TYPE_EXTENDED, list), 0, String(cString: strerror(errno)))
    }
}
