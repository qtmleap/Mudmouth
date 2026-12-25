//
//  CaptureFailureLogTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import XCTest

/// Two logs of one directory share nothing but the files, exactly like the app and the packet tunnel.
public final class CaptureFailureLogTests: XCTestCase {
    // MARK: - Reading

    func testAMissingFileHasNoFailures() throws {
        let directory = try makeDirectory()
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: .init(directory: directory)), [])
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: .init(directory: directory.appendingPathComponent("missing"))), [])
    }

    func testAnEmptyLogHasNoFailures() throws {
        let directory = try makeDirectory()
        let log = CaptureFailureLog(fileURL: directory.appendingPathComponent("log.json"), lockURL: directory.appendingPathComponent("lock"))
        XCTAssertFalse(try log.clear())
        XCTAssertTrue(try FileManager.default.fileExists(atPath: log.fileURL.path))
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log), [])
        // The second one was written by earlier versions.
        for empty in ["{}", #"{"clearGeneration":3,"failures":[]}"#] {
            try Data(empty.utf8).write(to: log.fileURL)
            XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log), [], empty)
        }
    }

    func testAnUnreadableFileIsNotMistakenForAnEmptyLog() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        try FileManager.default.createDirectory(at: log.fileURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try ProxyRecorder.loadRecentFailures(in: log)) { XCTAssertFalse($0 is DecodingError) }
        XCTAssertEqual(ProxyRecorder.recentFailures(in: log), [])
        // There may be something to keep, so a new failure does not replace it.
        XCTAssertThrowsError(try log.append(failure("/")))
        XCTAssertThrowsError(try log.clear())
    }

    func testAFileWithoutPermissionIsKeptUntilItIsCleared() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        XCTAssertTrue(try log.append(failure("/kept")))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: log.fileURL.path)
        XCTAssertThrowsError(try ProxyRecorder.loadRecentFailures(in: log))
        XCTAssertThrowsError(try log.append(failure("/lost")))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.fileURL.path)
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log).map(\.host), ["/kept"])

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: log.fileURL.path)
        XCTAssertTrue(try log.clear())
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log), [])
    }

    func testADamagedFileIsReportedUntilItIsReplaced() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        for damaged in ["", "{", "[]", #"{"failures":[{"host":"example.com"}]}"#] {
            try Data(damaged.utf8).write(to: log.fileURL)
            XCTAssertThrowsError(try ProxyRecorder.loadRecentFailures(in: log), damaged) { XCTAssertTrue($0 is DecodingError) }
            XCTAssertEqual(ProxyRecorder.recentFailures(in: log), [])
            XCTAssertTrue(try log.append(failure("/")))
            XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log).count, 1)

            try Data(damaged.utf8).write(to: log.fileURL)
            XCTAssertTrue(try log.clear())
            XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log), [])
        }
    }

    // MARK: - Clearing

    func testAFailureThatSpansAClearIsNotAdded() throws {
        let directory = try makeDirectory()
        let (tunnel, app) = (CaptureFailureLog(directory: directory), CaptureFailureLog(directory: directory))
        XCTAssertTrue(try tunnel.append(failure("/before")))
        // The tunnel already noticed the next failure when the app erases the log.
        let spanning = failure("/spanning")
        XCTAssertTrue(try app.clear())
        XCTAssertFalse(try tunnel.append(spanning))
        XCTAssertEqual(try tunnel.read().failures, [])

        let next = failure("/next")
        XCTAssertTrue(try tunnel.append(failure("/after")))
        XCTAssertEqual(try app.read().failures.map(\.host), ["/after"])
        // Clearing an empty log counts too: a failure may be on its way.
        XCTAssertTrue(try app.clear())
        XCTAssertFalse(try app.clear())
        XCTAssertFalse(try tunnel.append(next))
    }

    func testAFailureQueuedBeforeAClearIsNotAddedAfterIt() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        // While the queue is suspended, only the caller could touch the disk.
        ProxyRecorder.failuresQueue.suspend()
        ProxyRecorder.addFailure(failure("/queued"), in: log)
        XCTAssertFalse(try FileManager.default.fileExists(atPath: log.fileURL.path))
        let isCleared = Result { try log.clear() }
        ProxyRecorder.addFailure(failure("/later"), in: log)
        ProxyRecorder.failuresQueue.resume()
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertFalse(try isCleared.get())
        XCTAssertEqual(try log.read().failures.map(\.host), ["/later"])
    }

    func testFailuresAreAddedAfterTheClockWasSetBack() throws {
        let directory = try makeDirectory()
        XCTAssertFalse(try CaptureFailureLog(directory: directory) { .init(timeIntervalSinceNow: 3_600) }.clear())
        XCTAssertTrue(try CaptureFailureLog(directory: directory).append(failure("/")))
    }

    func testConcurrentAppendsNeverBringBackErasedFailures() throws {
        let directory = try makeDirectory()
        let app = CaptureFailureLog(directory: directory)
        for _ in 1 ... 10 {
            // Noticed before the clear of this round, so all must be gone whether or not they were added in time.
            let failures = (0 ..< 24).map { failure("\($0)") }
            DispatchQueue.concurrentPerform(iterations: failures.count) { index in
                // Every caller has its own log, so only the lock file orders them.
                let log = CaptureFailureLog(directory: directory)
                if index == 12 {
                    _ = try? log.clear()
                } else {
                    _ = try? log.append(failures[index])
                }
            }
            XCTAssertEqual(try app.read().failures, [])
            XCTAssertNotNil(try app.read().clearedAt)
        }
    }

    func testNoConcurrentAppendIsLost() throws {
        let directory = try makeDirectory()
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            _ = try? CaptureFailureLog(directory: directory).append(.init(host: "\(index)", reason: "aborted"))
        }
        XCTAssertEqual(try CaptureFailureLog(directory: directory).read().failures.count, 40)
    }

    func testClearThrowsWhenNothingCouldBeErased() throws {
        let missing = try CaptureFailureLog(directory: makeDirectory().appendingPathComponent("missing"))
        XCTAssertThrowsError(try ProxyRecorder.clearRecentFailures(in: missing, defaults: makeDefaults()))
        XCTAssertEqual(ProxyRecorder.recentFailures(in: missing), [])
    }

    func testClearGivesUpWhileTheLockStaysTaken() throws {
        let directory = try makeDirectory()
        let log = CaptureFailureLog(directory: directory)
        XCTAssertTrue(try log.append(failure("/kept")))
        try SharedStoreLock.withLock(lockURL: directory.appendingPathComponent("mudmouth-failures.lock")) {
            XCTAssertThrowsError(try ProxyRecorder.clearRecentFailures(in: log, defaults: makeDefaults(), timeout: 0.05)) { error in
                XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
            }
        }
        XCTAssertEqual(try log.read().failures.map(\.host), ["/kept"])
        XCTAssertTrue(try log.clear())
    }

    func testClearAlsoErasesTheFailuresOfEarlierVersions() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("[]".utf8), forKey: "mudmouth.recording.recentFailures")
        try ProxyRecorder.clearRecentFailures(in: .init(directory: makeDirectory()), defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "mudmouth.recording.recentFailures"))
    }

    // MARK: - Contention

    func testFailuresDuringProlongedContentionAreBoundedAndWrittenAfterwards() throws {
        let directory = try makeDirectory()
        var log = CaptureFailureLog(directory: directory)
        log.appendTimeout = 0.05
        log.contentionCooldown = .milliseconds(200)
        let descriptor = try takeLock(in: directory)

        let start = ContinuousClock.now
        for index in 0 ..< 70 {
            ProxyRecorder.addFailure(failure("\(index)"), in: log)
        }
        // The first attempt is over. One wait per failure would have taken 3.5 seconds.
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(log.pending.count, 50)
        // The queue is free during the cooldown, and further failures do not make it wait again.
        let resumed = ContinuousClock.now
        for index in 70 ..< 140 {
            ProxyRecorder.addFailure(failure("\(index)"), in: log)
        }
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertLessThan(resumed.duration(to: .now), .seconds(1))
        // Several attempts fail, none of which loses anything.
        usleep(700_000)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(log.pending.count, 50)
        XCTAssertEqual(try log.read().failures, [])

        close(descriptor)
        waitUntil { log.pending.isEmpty }
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(try log.read().failures.map(\.host), (90 ..< 140).map(String.init))

        // Back to normal: nothing waits for a cooldown any more.
        ProxyRecorder.addFailure(failure("next"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(try log.read().failures.map(\.host), (91 ..< 140).map(String.init) + ["next"])
        try ProxyRecorder.clearRecentFailures(in: log, defaults: makeDefaults())
        XCTAssertEqual(try log.read().failures, [])
    }

    func testAClearCoversFailuresThatStillWaitForTheCooldown() throws {
        let directory = try makeDirectory()
        var log = CaptureFailureLog(directory: directory)
        log.appendTimeout = 0
        log.contentionCooldown = .milliseconds(300)
        let descriptor = try takeLock(in: directory)
        for index in 0 ..< 70 {
            ProxyRecorder.addFailure(failure("\(index)"), in: log)
        }
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(log.pending.count, 50)
        close(descriptor)
        try ProxyRecorder.clearRecentFailures(in: CaptureFailureLog(directory: directory), defaults: makeDefaults())
        ProxyRecorder.addFailure(failure("/later"), in: log)
        waitUntil { log.pending.isEmpty }
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(try log.read().failures.map(\.host), ["/later"])
    }

    func testFailuresWithoutASharedContainerAreWrittenWithTheNextOne() throws {
        let directory = try makeDirectory()
        let found = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let log = CaptureFailureLog(findSharedDirectory: { found.withLock { $0 } })
        for index in 0 ..< 60 {
            ProxyRecorder.addFailure(failure("\(index)"), in: log)
        }
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(log.pending.count, 50)
        found.withLock { $0 = directory }
        ProxyRecorder.addFailure(failure("60"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertTrue(log.pending.isEmpty)
        XCTAssertEqual(try log.read().failures.map(\.host), (11 ... 60).map(String.init))
    }

    // MARK: - Shared container

    func testAnUnavailableSharedContainerIsReportedUntilItIsFound() throws {
        let directory = try makeDirectory()
        let defaults = try makeDefaults()
        let real = CaptureFailureLog(directory: directory)
        XCTAssertTrue(try real.append(failure("/real")))

        let found = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let log = CaptureFailureLog(findSharedDirectory: { found.withLock { $0 } })
        let temporaryFile = FileManager.default.temporaryDirectory.appendingPathComponent("mudmouth-failures.json")
        try? FileManager.default.removeItem(at: temporaryFile)
        assertUnavailable(try ProxyRecorder.loadRecentFailures(in: log))
        assertUnavailable(try ProxyRecorder.clearRecentFailures(in: log, defaults: defaults))
        assertUnavailable(try log.append(failure("/lost")))
        XCTAssertEqual(ProxyRecorder.recentFailures(in: log), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
        XCTAssertEqual(try real.read().failures.map(\.host), ["/real"])

        found.withLock { $0 = directory }
        XCTAssertEqual(try ProxyRecorder.loadRecentFailures(in: log).map(\.host), ["/real"])
        XCTAssertTrue(try log.append(failure("/added")))
        XCTAssertEqual(try real.read().failures.map(\.host), ["/real", "/added"])
        try ProxyRecorder.clearRecentFailures(in: log, defaults: defaults)
        XCTAssertEqual(try real.read().failures, [])
        XCTAssertNotNil(try real.read().clearedAt)

        // A success is not kept either.
        found.withLock { $0 = nil }
        assertUnavailable(try ProxyRecorder.loadRecentFailures(in: log))
    }

    // MARK: - Helpers

    private func assertUnavailable(_ expression: @autoclosure () throws -> some Any, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), line: line) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .sharedContainerUnavailable, line: line)
        }
    }

    /// Keeps the lock taken, like the other process would, until the returned descriptor is closed.
    private func takeLock(in directory: URL) throws -> Int32 {
        let descriptor = open(directory.appendingPathComponent("mudmouth-failures.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return descriptor
    }

    private func waitUntil(line: UInt = #line, _ condition: () -> Bool) {
        for _ in 0 ..< 500 where !condition() {
            usleep(10_000)
        }
        XCTAssertTrue(condition(), line: line)
    }

    private func failure(_ host: String) -> CaptureFailure {
        .init(host: host, reason: "aborted")
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
