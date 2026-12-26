//
//  CaptureFailureEpochTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import XCTest

/// The number of clears starts over when both files are damaged. A failure from before must still not come back.
public final class CaptureFailureEpochTests: XCTestCase {
    func testAFailureStaysErasedWhenBothFilesWereDamaged() throws {
        let damages: [(name: String, isCountLost: Bool, apply: (URL) throws -> Void)] = [
            ("damaged", true, { try Data("damaged".utf8).write(to: $0) }),
            ("unreadable", false, { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: $0.path) }),
            ("deleted", true, { try FileManager.default.removeItem(at: $0) }),
        ]
        for damage in damages {
            for clears in 1 ... 2 {
                let log = try CaptureFailureLog(directory: makeDirectory())
                for _ in 0 ..< clears {
                    XCTAssertFalse(try log.clear())
                }
                let buffered = try PendingFailure(failure: failure("/erased"), latestClear: log.latestClear())
                try damage.apply(markerURL(of: log))
                try damage.apply(log.fileURL)

                _ = try log.clear()
                // The same number as before or a lower one, unless the file only had to be made readable.
                XCTAssertEqual(try log.latestClear().clearGeneration, damage.isCountLost ? 1 : clears + 1, damage.name)
                XCTAssertNotEqual(try log.latestClear().clearEpoch, buffered.latestClear.clearEpoch, damage.name)
                XCTAssertFalse(try log.append([buffered]), damage.name)
                XCTAssertEqual(try log.read().failures, [], damage.name)

                XCTAssertTrue(try log.append(failure("/new")), damage.name)
                XCTAssertTrue(try log.append([buffered, .init(failure: failure("/next"), latestClear: log.latestClear())]))
                XCTAssertEqual(try log.read().failures.map(\.host), ["/new", "/next"], damage.name)
            }
        }
    }

    /// Without any file nothing tells how often the log was cleared, so what was captured before the first clear must not
    /// match the state of a log that was never cleared.
    func testAFailureFromBeforeTheFirstClearStaysErasedWhenBothFilesWereLost() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        let captured = try PendingFailure(failure: failure("/erased"), latestClear: log.latestClear())
        XCTAssertEqual(captured.latestClear.clearGeneration, 0)
        XCTAssertNotNil(captured.latestClear.clearEpoch)
        // One that never knew an epoch, for example because the files were unavailable.
        let unknown = PendingFailure(failure: failure("/unknown"), latestClear: .init())

        for buffered in [captured, unknown] {
            _ = try log.clear()
            try FileManager.default.removeItem(at: markerURL(of: log))
            try FileManager.default.removeItem(at: log.fileURL)
            XCTAssertFalse(try log.append([buffered]), buffered.failure.host)
            XCTAssertFalse(try FileManager.default.fileExists(atPath: log.fileURL.path), buffered.failure.host)
            // Neither once the new epoch is known.
            XCTAssertFalse(try log.append([buffered]), buffered.failure.host)

            let next = try PendingFailure(failure: failure("/new"), latestClear: log.latestClear())
            XCTAssertEqual(next.latestClear.clearGeneration, 0)
            XCTAssertNotEqual(next.latestClear.clearEpoch, captured.latestClear.clearEpoch)
            XCTAssertTrue(try log.append([buffered, next]), buffered.failure.host)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/new"], buffered.failure.host)
        }
    }

    /// Reading starts no epoch, and neither the lock nor another process that starts one at the same time gets in the way.
    func testTheFirstEpochIsStartedOnceAndNeverReplaced() throws {
        let directory = try makeDirectory()
        let log = CaptureFailureLog(directory: directory)
        XCTAssertEqual(try log.read(), .init())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        let epochs = OSAllocatedUnfairLock<[String?]>(initialState: [])
        try SharedStoreLock.withLock(lockURL: directory.appendingPathComponent("mudmouth-failures.lock")) {
            DispatchQueue.concurrentPerform(iterations: 40) { _ in
                let epoch = try? CaptureFailureLog(directory: directory).latestClear().clearEpoch
                epochs.withLock { $0.append(epoch) }
            }
        }
        let started = try XCTUnwrap(log.latestClear().clearEpoch)
        XCTAssertEqual(epochs.withLock { $0 }, .init(repeating: started, count: 40))
        XCTAssertTrue(try log.append(failure("/new")))
        XCTAssertEqual(try log.read().clearEpoch, started)
        // No temporary file is left behind.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["mudmouth-failures.json", "mudmouth-failures.json.cleared", "mudmouth-failures.lock"],
        )
    }

    /// The files of an earlier version can only be changed with the lock, which reading the latest clear does not wait for.
    func testAddingAnEpochToTheFilesOfAnEarlierVersionDoesNotWaitForTheLock() throws {
        let directory = try makeDirectory()
        let log = CaptureFailureLog(directory: directory)
        let stored = try XCTUnwrap(String(data: JSONEncoder().encode([failure("/stored")]), encoding: .utf8))
        try Data(#"{"failures":\#(stored)}"#.utf8).write(to: log.fileURL)
        try SharedStoreLock.withLock(lockURL: directory.appendingPathComponent("mudmouth-failures.lock")) {
            XCTAssertThrowsError(try log.latestClear()) { XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout) }
        }
        XCTAssertNil(try log.read().clearEpoch)
        XCTAssertTrue(try log.append(failure("/new")))
        XCTAssertEqual(try log.read().failures.map(\.host), ["/stored", "/new"])
    }

    /// The process ended after it wrote the marker, and the log can be read again.
    func testAnInterruptedClearCoversALogWithAHigherNumberOfClears() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        for _ in 0 ..< 3 {
            XCTAssertFalse(try log.clear())
        }
        XCTAssertTrue(try log.append(failure("/erased")))
        let epoch = UUID().uuidString
        try Data(#"{"clearGeneration":1,"clearEpoch":"\#(epoch)"}"#.utf8).write(to: markerURL(of: log))
        XCTAssertEqual(try log.read(), .init(clearGeneration: 1, clearEpoch: epoch))
        XCTAssertTrue(try log.append(failure("/new")))
        XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])
        XCTAssertEqual(try log.read().clearEpoch, epoch)
    }

    func testALostMarkerIsRestoredWithTheEpochOfTheLog() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        XCTAssertFalse(try log.clear())
        let latest = try log.latestClear()
        XCTAssertNotNil(latest.clearEpoch)
        try FileManager.default.removeItem(at: markerURL(of: log))
        XCTAssertEqual(try log.latestClear(), latest)
        XCTAssertTrue(try log.append(failure("/new")))
        XCTAssertEqual(try JSONDecoder().decode(CaptureFailureLog.ClearMarker.self, from: Data(contentsOf: markerURL(of: log))), latest)
    }

    func testFilesOfEarlierVersionsWithoutAnEpochAreRead() throws {
        for hasMarker in [false, true] {
            let log = try CaptureFailureLog(directory: makeDirectory())
            let stored = try XCTUnwrap(String(data: JSONEncoder().encode([failure("/stored")]), encoding: .utf8))
            try Data(#"{"clearGeneration":3,"failures":\#(stored)}"#.utf8).write(to: log.fileURL)
            if hasMarker {
                try Data(#"{"clearGeneration":3}"#.utf8).write(to: markerURL(of: log))
            }
            XCTAssertNil(try log.read().clearEpoch)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/stored"])

            // The first failure of this version adds an epoch without erasing what is there.
            let buffered = try PendingFailure(failure: failure("/buffered"), latestClear: log.latestClear())
            XCTAssertEqual(buffered.latestClear.clearGeneration, 3)
            XCTAssertNotNil(buffered.latestClear.clearEpoch)
            XCTAssertEqual(try log.latestClear(), buffered.latestClear)
            XCTAssertEqual(try log.read().clearEpoch, buffered.latestClear.clearEpoch)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/stored"])
            // From before the epoch, and without knowing any.
            XCTAssertFalse(try log.append([.init(failure: failure("/unknown"), latestClear: .init(clearGeneration: 3), instant: 0)]))
            XCTAssertTrue(try log.append([buffered]))
            XCTAssertEqual(try log.read().failures.map(\.host), ["/stored", "/buffered"])

            // The first clear of this version.
            XCTAssertTrue(try log.clear())
            XCTAssertEqual(try log.latestClear().clearGeneration, 4)
            XCTAssertNotNil(try log.latestClear().clearEpoch)
            XCTAssertFalse(try log.append([buffered]))
            XCTAssertTrue(try log.append(failure("/new")))
            XCTAssertEqual(try log.read().failures.map(\.host), ["/new"])
        }
    }

    /// The highest number has no next one, and a negative one was never written by any version.
    func testAnImpossibleNumberOfClearsDoesNotKeepTheLogFromBeingCleared() throws {
        for (count, next) in [(Int.max, 1), (Int.max - 1, Int.max), (-1, 1), (Int.min, 1)] {
            for (isInMarker, isInLog) in [(true, false), (false, true), (true, true)] {
                for epoch in [UUID().uuidString, nil] {
                    let name = "\(count) \(isInMarker) \(isInLog) \(epoch ?? "no epoch")"
                    let log = try CaptureFailureLog(directory: makeDirectory())
                    let clear = "\"clearGeneration\":\(count)" + (epoch.map { ",\"clearEpoch\":\"\($0)\"" } ?? "")
                    if isInMarker {
                        try Data("{\(clear)}".utf8).write(to: markerURL(of: log))
                    }
                    if isInLog {
                        try Data("{\(clear),\"failures\":[]}".utf8).write(to: log.fileURL)
                    }
                    XCTAssertEqual(try log.latestClear().clearGeneration, max(0, count), name)
                    let started = try XCTUnwrap(log.latestClear().clearEpoch, name)
                    XCTAssertEqual(started, epoch ?? started, name)
                    XCTAssertTrue(try log.append(failure("/erased")), name)
                    let buffered = try PendingFailure(failure: failure("/buffered"), latestClear: log.latestClear())

                    XCTAssertTrue(try log.clear(), name)
                    let latest = try log.latestClear()
                    XCTAssertEqual(latest.clearGeneration, next, name)
                    XCTAssertNotNil(latest.clearEpoch, name)
                    XCTAssertNotEqual(latest.clearEpoch, started, name)
                    XCTAssertFalse(try log.append([buffered]), name)
                    XCTAssertNotNil(latest.startedAt, name)
                    let cleared = CaptureFailureLog.Contents(
                        clearGeneration: next, clearEpoch: latest.clearEpoch, clearStartedAt: latest.startedAt,
                    )
                    XCTAssertEqual(try log.read(), cleared, name)

                    XCTAssertTrue(try log.append(failure("/new")), name)
                    XCTAssertEqual(try log.read().failures.map(\.host), ["/new"], name)
                }
            }
        }
    }

    // MARK: - Helpers

    private func failure(_ host: String) -> CaptureFailure {
        .init(host: host, reason: "aborted")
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
