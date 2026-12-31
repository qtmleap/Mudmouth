//
//  ErasureCancellationTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import SwiftData
import XCTest

/// An erasure whose caller ran out of time, for example in the background, must not begin afterwards.
@MainActor
public final class ErasureCancellationTests: XCTestCase {
    private enum Failure: Error { case expected }

    // MARK: - History

    func testAResetCancelledWhileTheLockIsTakenChangesNothing() throws {
        let rig = try makeHistory()
        try assertCancelledWhileWaiting(forLockAt: rig.lockURL) { shouldCancel in
            try ModelContainer.resetSharedStore(in: rig.cache, directory: rig.directory, shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
    }

    func testAResetCancelledRightAfterTakingTheLockChangesNothing() throws {
        let rig = try makeHistory()
        try assertCancelledAfterTakingTheLock { shouldCancel in
            try ModelContainer.resetSharedStore(in: rig.cache, directory: rig.directory, shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
    }

    /// The store lock is free, but somebody in this process is still opening the store.
    func testAResetCancelledWhileTheStoreIsBeingOpenedChangesNothing() throws {
        let rig = try makeHistory()
        let cache = SharedContainerCache()
        let isCancelled = TestFlag(false)
        let (isOpening, isAsked) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        DispatchQueue.global().async {
            _ = try? cache.container {
                isOpening.signal()
                _ = isAsked.wait(timeout: .now() + 5)
                // Long enough for the reset to get as far as waiting for this.
                usleep(200_000)
                isCancelled.isOn = true
                throw Failure.expected
            }
        }
        XCTAssertEqual(isOpening.wait(timeout: .now() + 5), .success)
        assertCancelled {
            try ModelContainer.resetSharedStore(in: cache, directory: rig.directory, shouldCancel: {
                isAsked.signal()
                return isCancelled.isOn
            })
        }
        try assertUnchanged(rig)
    }

    func testAResetThatIsNotCancelledErasesTheHistory() throws {
        let rig = try makeHistory()
        try ModelContainer.resetSharedStore(in: rig.cache, directory: rig.directory, shouldCancel: { false })
        XCTAssertNotEqual(try HistoryErasureEpoch.currentMarker(epochURL: rig.epochURL), rig.marker)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.storeURL.path + suffix), suffix)
        }
    }

    // MARK: - Failures

    func testAClearCancelledWhileTheLockIsTakenChangesNothing() throws {
        let rig = try makeFailures()
        try assertCancelledWhileWaiting(forLockAt: rig.lockURL) { shouldCancel in
            _ = try rig.log.clear(shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
        try assertCancelledWhileWaiting(forLockAt: rig.lockURL) { shouldCancel in
            try ProxyRecorder.clearRecentFailures(in: rig.log, defaults: rig.defaults, shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
    }

    func testAClearCancelledRightAfterTakingTheLockChangesNothing() throws {
        let rig = try makeFailures()
        try assertCancelledAfterTakingTheLock { shouldCancel in
            _ = try rig.log.clear(shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
        try assertCancelledAfterTakingTheLock { shouldCancel in
            try ProxyRecorder.clearRecentFailures(in: rig.log, defaults: rig.defaults, shouldCancel: shouldCancel)
        }
        try assertUnchanged(rig)
    }

    func testAClearThatIsNotCancelledErasesTheFailures() throws {
        let rig = try makeFailures()
        try ProxyRecorder.clearRecentFailures(in: rig.log, defaults: rig.defaults, shouldCancel: { false })
        XCTAssertEqual(try rig.log.read().failures, [])
        XCTAssertNotEqual(try Data(contentsOf: rig.markerURL), rig.marker)
        XCTAssertNil(rig.defaults.object(forKey: ProxyRecorder.legacyFailuresKey))
    }

    // MARK: - Helpers

    private struct History {
        let directory: URL
        let cache: SharedContainerCache
        let container: ModelContainer
        let marker: HistoryErasureEpoch.Marker

        var storeURL: URL { directory.appendingPathComponent("History/Mudmouth.sqlite") }
        var lockURL: URL { directory.appendingPathComponent("mudmouth-store.lock") }
        var epochURL: URL { HistoryErasureEpoch.url(in: directory) }
    }

    private struct Failures {
        let directory: URL
        let log: CaptureFailureLog
        let defaults: UserDefaults
        let marker: Data
        let contents: Data

        var lockURL: URL { directory.appendingPathComponent("mudmouth-failures.lock") }
        var markerURL: URL { directory.appendingPathComponent("mudmouth-failures.json.cleared") }
    }

    private func makeHistory() throws -> History {
        let directory = try makeDirectory()
        let cache = SharedContainerCache()
        let container = try ModelContainer.openShared(in: cache, directory: { directory })
        container.mainContext.insert(RecordGroup(host: "example.com", records: []))
        try container.mainContext.save()
        let marker = try HistoryErasureEpoch.ensureCurrentMarker(epochURL: HistoryErasureEpoch.url(in: directory))
        return .init(directory: directory, cache: cache, container: container, marker: marker)
    }

    private func makeFailures() throws -> Failures {
        let directory = try makeDirectory()
        let log = CaptureFailureLog(directory: directory)
        XCTAssertTrue(try log.append(.init(host: "/kept", reason: "aborted")))
        let suiteName = "MudmouthTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(Data("[]".utf8), forKey: ProxyRecorder.legacyFailuresKey)
        return try .init(
            directory: directory,
            log: log,
            defaults: defaults,
            marker: Data(contentsOf: directory.appendingPathComponent("mudmouth-failures.json.cleared")),
            contents: Data(contentsOf: log.fileURL),
        )
    }

    private func assertUnchanged(_ rig: History, line: UInt = #line) throws {
        XCTAssertEqual(try HistoryErasureEpoch.currentMarker(epochURL: rig.epochURL), rig.marker, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.storeURL.path), line: line)
        // The store is still there, so it must not be opened a second time either.
        XCTAssertIdentical(try ModelContainer.openShared(in: rig.cache, directory: { rig.directory }), rig.container, line: line)
        XCTAssertEqual(try rig.container.makeContext().fetchCount(FetchDescriptor<RecordGroup>()), 1, line: line)
        assertFree(rig.lockURL, line: line)
    }

    private func assertUnchanged(_ rig: Failures, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: rig.markerURL), rig.marker, line: line)
        XCTAssertEqual(try Data(contentsOf: rig.log.fileURL), rig.contents, line: line)
        XCTAssertEqual(try rig.log.read().failures.map(\.host), ["/kept"], line: line)
        XCTAssertNotNil(rig.defaults.object(forKey: ProxyRecorder.legacyFailuresKey), line: line)
        assertFree(rig.lockURL, line: line)
    }

    private func assertFree(_ lockURL: URL, line: UInt) {
        XCTAssertEqual(try SharedStoreLock.withLock(lockURL: lockURL, timeout: 0) { 42 }, 42, line: line)
    }

    /// The other process releases the lock right after the caller ran out of time, so the lock could be taken then.
    private func assertCancelledWhileWaiting(
        forLockAt lockURL: URL, line: UInt = #line, _ erase: (@escaping () -> Bool) throws -> Void,
    ) throws {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0, line: line)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0, line: line)
        let isCancelled = TestFlag(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            isCancelled.isOn = true
            close(descriptor)
        }
        var answers = [Bool]()
        assertCancelled(line: line) {
            try erase {
                answers.append(isCancelled.isOn)
                return answers.last == true
            }
        }
        // It did wait, and was not asked again after it was cancelled.
        XCTAssertGreaterThan(answers.count, 1, line: line)
        XCTAssertEqual(answers.filter(\.self).count, 1, line: line)
    }

    /// A free lock is taken at the first attempt, so the second time it is asked the lock is held.
    private func assertCancelledAfterTakingTheLock(line: UInt = #line, _ erase: (@escaping () -> Bool) throws -> Void) throws {
        var count = 0
        assertCancelled(line: line) {
            try erase {
                count += 1
                return count > 1
            }
        }
        XCTAssertEqual(count, 2, line: line)
    }

    private func assertCancelled(line: UInt = #line, _ erase: () throws -> Void) {
        XCTAssertThrowsError(try erase(), line: line) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .cancelled, line: line)
        }
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
