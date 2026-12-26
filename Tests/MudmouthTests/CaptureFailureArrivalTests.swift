//
//  CaptureFailureArrivalTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import XCTest

/// Failures happen on an event loop, which knows only what was read before. Whether they were erased is decided later.
public final class CaptureFailureArrivalTests: XCTestCase {
    // MARK: - Without blocking

    /// Looking for the shared directory is the first thing every access does.
    func testAFailureIsAddedWithoutUsingAnyFile() throws {
        let directory = try makeDirectory()
        _ = try CaptureFailureLog(directory: directory).latestClear()
        let lookups = OSAllocatedUnfairLock(initialState: 0)
        let log = CaptureFailureLog(findSharedDirectory: {
            lookups.withLock { $0 += 1 }
            return directory
        })
        whileTheQueueIsSuspended {
            ProxyRecorder.prepareFailures(in: log)
            add((0 ..< 1_000).map(String.init), to: log)
            XCTAssertEqual(lookups.withLock { $0 }, 0)
            XCTAssertEqual(log.pending.count, CaptureFailureLog.maxFailures)
        }
        XCTAssertEqual(try log.read().failures.map(\.host), (950 ..< 1_000).map(String.init))
        // One flush for all of them, which reads the latest clear and writes once. The last one is the line above.
        XCTAssertEqual(lookups.withLock { $0 }, 3)
    }

    // MARK: - Order

    func testAClearCoversWhatArrivedBeforeItWhileNoneWasKnown() throws {
        let directory = try makeDirectory()
        let (tunnel, app) = (CaptureFailureLog(directory: directory), CaptureFailureLog(directory: directory))
        XCTAssertTrue(try app.append(failure("/stored")))
        try whileTheQueueIsSuspended {
            add(["/erased"], to: tunnel)
            XCTAssertTrue(try app.clear())
            add(["/later"], to: tunnel)
            XCTAssertNil(tunnel.pending.latestClear.clearEpoch)
        }
        XCTAssertEqual(try app.read().failures.map(\.host), ["/later"])
        XCTAssertEqual(tunnel.pending.latestClear, try app.latestClear())
    }

    func testAClearSplitsABurstWhileNothingCanBeWritten() throws {
        for isKnown in [false, true] {
            for (later, expected) in [(30, 0 ..< 30), (200, 150 ..< 200)] {
                let directory = try makeDirectory()
                let (tunnel, app) = (CaptureFailureLog(directory: directory), CaptureFailureLog(directory: directory))
                let first = try app.latestClear()
                if isKnown {
                    XCTAssertEqual(try tunnel.latestClear(), first)
                }
                try whileTheQueueIsSuspended {
                    add((0 ..< 200).map { "erased \($0)" }, to: tunnel)
                    XCTAssertFalse(try app.clear())
                    add((0 ..< later).map(String.init), to: tunnel)
                    // Nobody could tell the tunnel about the clear yet.
                    XCTAssertEqual(tunnel.pending.latestClear.clearEpoch, isKnown ? first.clearEpoch : nil)
                }
                XCTAssertEqual(try app.read().failures.map(\.host), expected.map(String.init), "\(isKnown) \(later)")
            }
        }
    }

    /// Nothing tells whether the log was cleared before both files were lost, so only what follows the new epoch is kept.
    func testAFailureFromBeforeTheMarkerWasStartedAgainIsNotAdded() throws {
        for isKnown in [false, true] {
            for isCleared in [false, true] {
                let name = "\(isKnown) \(isCleared)"
                let directory = try makeDirectory()
                let (tunnel, app) = (CaptureFailureLog(directory: directory), CaptureFailureLog(directory: directory))
                XCTAssertTrue(try app.append(failure("/stored")), name)
                if isKnown {
                    _ = try tunnel.latestClear()
                }
                try whileTheQueueIsSuspended {
                    add(["/before"], to: tunnel)
                    if isCleared {
                        XCTAssertTrue(try app.clear(), name)
                    }
                    try FileManager.default.removeItem(at: app.fileURL)
                    try FileManager.default.removeItem(at: markerURL(of: app))
                }
                XCTAssertEqual(try app.read().failures, [], name)
                XCTAssertTrue(tunnel.pending.isEmpty, name)
                // The new epoch is known now.
                add(["/new"], to: tunnel)
                ProxyRecorder.failuresQueue.sync {}
                XCTAssertEqual(try app.read().failures.map(\.host), ["/new"], name)
            }
        }
    }

    func testAnEpochThatCannotBeComparedByTimeOnlyMatchesItself() {
        let epoch = UUID().uuidString
        // From an earlier version, from before the device was started again, and one that starts right now.
        let starts: [UInt64?] = [nil, .max, 5]
        for startedAt in starts {
            let marker = CaptureFailureLog.ClearMarker(clearGeneration: 1, clearEpoch: epoch, startedAt: startedAt)
            XCTAssertTrue(PendingFailure(failure: failure("/"), latestClear: marker, instant: 5).isLater(than: marker))
            for other in [nil, "other"] {
                let outdated = PendingFailure(failure: failure("/"), latestClear: .init(clearGeneration: 1, clearEpoch: other), instant: 5)
                XCTAssertFalse(outdated.isLater(than: marker))
            }
        }
        let later = PendingFailure(failure: failure("/"), latestClear: .init(), instant: 6)
        XCTAssertTrue(later.isLater(than: .init(clearEpoch: epoch, startedAt: 5)))
        XCTAssertFalse(later.isLater(than: .init(startedAt: 5)))
    }

    // MARK: - Files

    func testBothFilesTellWhenTheEpochStarted() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        for clears in 0 ... 1 {
            let before = HistoryErasureEpoch.now()
            if clears > 0 {
                XCTAssertTrue(try log.clear())
            }
            let latest = try log.latestClear()
            let startedAt = try XCTUnwrap(latest.startedAt)
            XCTAssertGreaterThanOrEqual(startedAt, before)
            XCTAssertLessThanOrEqual(startedAt, HistoryErasureEpoch.now())
            XCTAssertTrue(try log.append(failure("/kept")))
            XCTAssertEqual(try log.read().clearStartedAt, startedAt)
            try FileManager.default.removeItem(at: markerURL(of: log))
            XCTAssertEqual(try log.latestClear(), latest)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/kept"])
        }
    }

    /// An earlier version keeps the epoch, but not the time it does not know about.
    func testAFileWithoutTheTimeStillBelongsToTheSameClear() throws {
        for isMissingInMarker in [false, true] {
            let log = try CaptureFailureLog(directory: makeDirectory())
            XCTAssertTrue(try log.append(failure("/kept")))
            let latest = try log.latestClear()
            let url = try isMissingInMarker ? markerURL(of: log) : log.fileURL
            var content = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertNotNil(content.removeValue(forKey: isMissingInMarker ? "startedAt" : "clearStartedAt"))
            try JSONSerialization.data(withJSONObject: content).write(to: url)
            XCTAssertEqual(try log.read().failures.map(\.host), ["/kept"])
            XCTAssertEqual(try log.read().clearStartedAt, latest.startedAt)
            XCTAssertTrue(try log.append(failure("/new")))
            XCTAssertEqual(try log.read().failures.map(\.host), ["/kept", "/new"])
            // Both have it again.
            XCTAssertEqual(try log.latestClear(), latest)
        }
    }

    // MARK: - Helpers

    /// Runs `body` while the queue does nothing, like one that waits for the disk, and then everything it was given.
    private func whileTheQueueIsSuspended(_ body: () throws -> Void) rethrows {
        ProxyRecorder.failuresQueue.suspend()
        defer {
            ProxyRecorder.failuresQueue.resume()
            ProxyRecorder.failuresQueue.sync {}
        }
        try body()
    }

    private func add(_ hosts: [String], to log: CaptureFailureLog) {
        for host in hosts {
            ProxyRecorder.addFailure(failure(host), in: log)
        }
    }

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
