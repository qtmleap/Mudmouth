//
//  CaptureFailureGenerationTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import XCTest

/// How the clears are counted when the files are damaged, incomplete, unavailable or from an earlier version.
public final class CaptureFailureGenerationTests: XCTestCase {
    func testTheNumberOfClearsOutlivesTheLog() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        XCTAssertEqual(try log.latestClear().clearGeneration, 0)
        let first = try pending("/first", in: log)
        XCTAssertFalse(try log.clear())
        let second = try pending("/second", in: log)
        XCTAssertFalse(try log.clear())
        XCTAssertEqual(try log.latestClear().clearGeneration, 2)

        for damaged in ["damaged", nil] {
            try FileManager.default.removeItem(at: log.fileURL)
            try damaged.map { try Data($0.utf8).write(to: log.fileURL) }
            XCTAssertFalse(try log.append([first, second]))
            XCTAssertTrue(try log.append([first, second, pending("/new", in: log)]))
            XCTAssertEqual(try log.read().clearGeneration, 2)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])
        }

        // Without the marker the log still knows, so the count does not start over.
        try Data("damaged".utf8).write(to: markerURL(of: log))
        XCTAssertTrue(try log.clear())
        XCTAssertEqual(try log.latestClear().clearGeneration, 3)
        XCTAssertFalse(try log.append([first, second]))
    }

    func testAFailureStaysErasedWhileTheMarkerIsDamaged() throws {
        for damaged in ["", "{", "{}", "damaged", #"{"clearGeneration":"1"}"#] {
            let log = try CaptureFailureLog(directory: makeDirectory())
            let buffered = try bufferAcrossClear(in: log) { try Data(damaged.utf8).write(to: markerURL(of: log)) }
            try assertNothingIsAddedUntilCleared(log, buffered: buffered, damaged)
        }
    }

    func testAFailureStaysErasedWhileTheMarkerCannotBeRead() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        let buffered = try bufferAcrossClear(in: log) {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markerURL(of: log).path)
        }
        try assertNothingIsAddedUntilCleared(log, buffered: buffered, "unreadable")
    }

    func testAFailureStaysErasedAfterTheMarkerWasDeleted() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        let buffered = try bufferAcrossClear(in: log) { try FileManager.default.removeItem(at: markerURL(of: log)) }
        XCTAssertTrue(log.pending.isEmpty)
        XCTAssertEqual(try log.read().failures, [])
        XCTAssertEqual(try log.read().clearGeneration, 1)

        try? FileManager.default.removeItem(at: markerURL(of: log))
        // The log still knows, so a new failure is told apart from the erased one.
        XCTAssertEqual(try log.latestClear().clearGeneration, 1)
        XCTAssertFalse(try log.append([buffered]))
        try FileManager.default.removeItem(at: markerURL(of: log))
        XCTAssertTrue(try log.append([buffered, pending("/new", in: log)]))
        XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])

        // Adding a failure wrote the marker again, which now outlives the log.
        try FileManager.default.removeItem(at: log.fileURL)
        XCTAssertEqual(try log.latestClear().clearGeneration, 1)
        XCTAssertFalse(try log.append([buffered]))
    }

    /// Neither process writes such a marker, but a restored one may be older than the log.
    func testAMarkerBehindTheLogDoesNotLowerTheNumberOfClears() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        let buffered = try bufferAcrossClear(in: log) { try Data(#"{"clearGeneration":0}"#.utf8).write(to: markerURL(of: log)) }
        XCTAssertEqual(try log.read().failures, [])
        XCTAssertEqual(try log.read().clearGeneration, 1)
        XCTAssertEqual(try log.latestClear().clearGeneration, 1)
        XCTAssertTrue(try log.append([buffered, pending("/new", in: log)]))
        XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])
    }

    func testFailuresOfAnInterruptedClearAreNotRead() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        XCTAssertTrue(try log.append(failure("/erased")))
        // The process ended after it counted the clear, but before it replaced the log.
        try Data(#"{"clearGeneration":1}"#.utf8).write(to: markerURL(of: log))
        XCTAssertEqual(try log.read(), .init(clearGeneration: 1))
        XCTAssertTrue(try log.append(failure("/new")))
        XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])
    }

    func testTheFailuresOfEarlierVersionsAreKeptUntilTheyAreCleared() throws {
        for field in ["", #""clearedAt":788400000,"#, #""clearGeneration":3,"#] {
            let log = try CaptureFailureLog(directory: makeDirectory())
            let stored = try XCTUnwrap(String(data: JSONEncoder().encode([failure("/stored")]), encoding: .utf8))
            try Data("{\(field)\"failures\":\(stored)}".utf8).write(to: log.fileURL)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/stored"], field)
            let spanning = try pending("/spanning", in: log)
            XCTAssertTrue(try log.append(failure("/new")), field)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/stored", "/new"], field)
            XCTAssertTrue(try log.clear(), field)
            XCTAssertFalse(try log.append([spanning]), field)
            XCTAssertTrue(try log.append(failure("/later")), field)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/later"], field)
        }
    }

    /// The latest clear is not known when the failures happen, but that it was earlier can be told as soon as it is.
    func testAFailureThatCannotReadTheLatestClearIsComparedByTime() throws {
        let directory = try makeDirectory()
        XCTAssertFalse(try CaptureFailureLog(directory: directory).clear())
        let found = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let log = CaptureFailureLog(findSharedDirectory: { found.withLock { $0 } })
        ProxyRecorder.addFailure(failure("/erased"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertFalse(try CaptureFailureLog(directory: directory).clear())
        ProxyRecorder.addFailure(failure("/unknown"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(log.pending.count, 2)
        found.withLock { $0 = directory }
        ProxyRecorder.addFailure(failure("/new"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(try log.read().failures.map(\.host), ["/unknown", "/new"])

        // The last known clear is enough as long as there was no other one.
        found.withLock { $0 = nil }
        ProxyRecorder.addFailure(failure("/unavailable"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        found.withLock { $0 = directory }
        ProxyRecorder.addFailure(failure("/next"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertEqual(try log.read().failures.map(\.host), ["/unknown", "/new", "/unavailable", "/next"])
    }

    // MARK: - Helpers

    /// Buffers a failure, clears the log and lets `damage` change the files before the failure is flushed.
    private func bufferAcrossClear(in log: CaptureFailureLog, damage: () throws -> Void) throws -> PendingFailure {
        let buffered = try pending("/erased", in: log)
        ProxyRecorder.failuresQueue.suspend()
        ProxyRecorder.addFailure(buffered.failure, in: log)
        let result = Result {
            XCTAssertFalse(try log.clear())
            try damage()
        }
        ProxyRecorder.failuresQueue.resume()
        ProxyRecorder.failuresQueue.sync {}
        try result.get()
        return buffered
    }

    private func assertNothingIsAddedUntilCleared(_ log: CaptureFailureLog, buffered: PendingFailure, _ message: String) throws {
        XCTAssertEqual(log.pending.count, 1, message)
        XCTAssertThrowsError(try log.latestClear().clearGeneration, message)
        XCTAssertThrowsError(try log.append([buffered]), message)
        XCTAssertThrowsError(try log.read(), message)
        let stored = try JSONDecoder().decode(CaptureFailureLog.Contents.self, from: Data(contentsOf: log.fileURL))
        XCTAssertEqual(stored.failures, [], message)
        XCTAssertEqual(stored.clearGeneration, 1, message)

        XCTAssertFalse(try log.clear(), message)
        XCTAssertEqual(try log.latestClear().clearGeneration, 2, message)
        XCTAssertFalse(try log.append([buffered]), message)
        // Flushes the erased one as well.
        ProxyRecorder.addFailure(failure("/new"), in: log)
        ProxyRecorder.failuresQueue.sync {}
        XCTAssertTrue(log.pending.isEmpty, message)
        XCTAssertEqual(try log.read().failures.map(\.host), ["/new"], message)
    }

    private func failure(_ host: String, at date: Date = .init()) -> CaptureFailure {
        .init(host: host, reason: "aborted", date: date)
    }

    /// A failure that happens now, but is written later.
    private func pending(_ host: String, in log: CaptureFailureLog) throws -> PendingFailure {
        try .init(failure: failure(host), latestClear: log.latestClear())
    }

    private func markerURL(of log: CaptureFailureLog) throws -> URL {
        try log.fileURL.appendingPathExtension("cleared")
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
