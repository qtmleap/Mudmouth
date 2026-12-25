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
    func testAFailureThatSpansAClearIsNotAdded() throws {
        let directory = try makeDirectory()
        let (tunnel, app) = (CaptureFailureLog(directory: directory), CaptureFailureLog(directory: directory))
        let generation = try tunnel.read().clearGeneration
        XCTAssertTrue(try tunnel.append(failure("/before"), generation: generation))
        // The tunnel already noticed the next failure when the app erases the log.
        XCTAssertTrue(try app.clear())
        XCTAssertFalse(try tunnel.append(failure("/spanning"), generation: generation))
        XCTAssertEqual(try tunnel.read(), .init(clearGeneration: 1))

        XCTAssertTrue(try tunnel.append(failure("/after"), generation: tunnel.read().clearGeneration))
        XCTAssertEqual(try app.read().failures.map(\.host), ["/after"])
        // Clearing an empty log counts too: a failure may be on its way.
        XCTAssertTrue(try app.clear())
        XCTAssertFalse(try app.clear())
        XCTAssertEqual(try tunnel.read(), .init(clearGeneration: 3))
    }

    func testConcurrentAppendsNeverBringBackErasedFailures() throws {
        let directory = try makeDirectory()
        let app = CaptureFailureLog(directory: directory)
        for round in 1 ... 10 {
            let erased = OSAllocatedUnfairLock(initialState: Set<UUID>())
            DispatchQueue.concurrentPerform(iterations: 24) { index in
                // Every caller has its own log, so only the lock file orders them.
                let log = CaptureFailureLog(directory: directory)
                if index == 12 {
                    _ = try? log.clear()
                    return
                }
                guard let generation = try? log.read().clearGeneration else { return }
                let failure = CaptureFailure(host: "\(index)", reason: "aborted")
                let isAdded = try? log.append(failure, generation: generation)
                // Noticed before the clear of this round, so it must be gone whether or not it was added in time.
                if isAdded != nil, generation < round {
                    erased.withLock { _ = $0.insert(failure.id) }
                }
            }
            let contents = try app.read()
            XCTAssertEqual(contents.clearGeneration, round)
            XCTAssertFalse(erased.withLock { $0.isEmpty })
            XCTAssertTrue(erased.withLock { $0.isDisjoint(with: contents.failures.map(\.id)) })
        }
    }

    func testNoConcurrentAppendIsLost() throws {
        let directory = try makeDirectory()
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            _ = try? CaptureFailureLog(directory: directory).append(.init(host: "\(index)", reason: "aborted"), generation: 0)
        }
        XCTAssertEqual(try CaptureFailureLog(directory: directory).read().failures.count, 40)
    }

    func testClearThrowsWhenNothingCouldBeErased() throws {
        let missing = try CaptureFailureLog(directory: makeDirectory().appendingPathComponent("missing"))
        XCTAssertThrowsError(try ProxyRecorder.clearRecentFailures(in: missing, defaults: makeDefaults()))
        XCTAssertEqual(ProxyRecorder.recentFailures(in: missing), [])
    }

    func testClearAlsoErasesTheFailuresOfEarlierVersions() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("[]".utf8), forKey: "mudmouth.recording.recentFailures")
        try ProxyRecorder.clearRecentFailures(in: .init(directory: makeDirectory()), defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "mudmouth.recording.recentFailures"))
    }

    func testADamagedFileIsReplaced() throws {
        let log = try CaptureFailureLog(directory: makeDirectory())
        try Data("{".utf8).write(to: log.fileURL)
        XCTAssertTrue(try log.append(failure("/"), generation: log.read().clearGeneration))
        XCTAssertEqual(try log.read().failures.count, 1)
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
