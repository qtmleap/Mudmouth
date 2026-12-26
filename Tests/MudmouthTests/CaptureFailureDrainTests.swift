//
//  CaptureFailureDrainTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import SwiftData
import XCTest

/// Every run of the tunnel has its own stores but the same log of failures, so the drains of two runs may overlap.
@MainActor
public final class CaptureFailureDrainTests: XCTestCase {
    func testADrainThatEndsLeavesTheDeadlineOfTheOther() async throws {
        let (directory, log) = try makeLog()
        let (first, second) = try (makeStores(log), makeStores(log))
        let descriptor = try takeLock(in: directory)
        defer { close(descriptor) }
        ProxyRecorder.addFailure(failure, in: log)

        let start = ContinuousClock.now
        let isSecondDone = TestFlag(false)
        let secondDrain = Task {
            await second.drain(timeout: 3)
            isSecondDone.isOn = true
        }
        try await wait { log.pending.drainDeadline != nil }
        let deadline = try XCTUnwrap(log.pending.drainDeadline)
        await first.drain(timeout: 0.4)
        // The one that began last ended first. It neither replaced nor cleared what the other waits for.
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertFalse(isSecondDone.isOn)
        XCTAssertEqual(log.pending.drainDeadline, deadline)

        await secondDrain.value
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(2_700))
        XCTAssertLessThan(elapsed, .seconds(10))
        XCTAssertNil(log.pending.drainDeadline)
        // Nothing waits for the lock any more, although it is still taken, and nothing was lost.
        let isQueueFree = await ProxyRecorder.failuresQueue.finishesPendingWork(by: .now + .seconds(5))
        XCTAssertTrue(isQueueFree)
        XCTAssertEqual(log.pending.count, 1)
    }

    func testTheOtherDrainStillWritesOnceTheLockIsFree() async throws {
        let (directory, log) = try makeLog()
        let (first, second) = try (makeStores(log), makeStores(log))
        let descriptor = try takeLock(in: directory)
        ProxyRecorder.addFailure(failure, in: log)

        // Here the run that ends first also began first, so its flush is the one that is waiting.
        let firstDrain = Task { await first.drain(timeout: 0.4) }
        try await wait { log.pending.drainDeadline != nil }
        let deadline = try XCTUnwrap(log.pending.drainDeadline)
        let secondDrain = Task { await second.drain(timeout: 30) }
        try await wait { log.pending.drainDeadline != deadline }
        await firstDrain.value
        XCTAssertNotNil(log.pending.drainDeadline)
        XCTAssertEqual(try log.read().failures, [])

        close(descriptor)
        let start = ContinuousClock.now
        await secondDrain.value
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
        XCTAssertEqual(try log.read().failures.map(\.host), [failure.host])
        XCTAssertTrue(log.pending.isEmpty)
        XCTAssertNil(log.pending.drainDeadline)
    }

    /// The deadline may be gone while the lock is still waited for. That must not make the wait endless.
    func testAnAppendEndsEvenIfItsDrainIsOverBefore() async throws {
        let (directory, log) = try makeLog()
        let added = try PendingFailure(failure: failure, latestClear: log.latestClear())
        let descriptor = try takeLock(in: directory)
        defer { close(descriptor) }

        let drain = log.pending.beginDrain(until: .now + .seconds(1))
        let result = OSAllocatedUnfairLock<Result<Bool, any Error>?>(initialState: nil)
        DispatchQueue.global().async {
            let appended = Result { try log.append([added]) }
            result.withLock { $0 = appended }
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(result.withLock { $0 })
        log.pending.endDrain(drain)
        try await wait { result.withLock { $0 } != nil }
        XCTAssertThrowsError(try result.withLock { $0 }?.get()) { error in
            XCTAssertEqual(error as? SharedStoreLockError, .lockTimeout)
        }
    }

    func testTheLatestDeadlineAppliesUntilEveryDrainEnded() {
        let pending = PendingFailures()
        let now = ContinuousClock.now
        XCTAssertNil(pending.drainDeadline)
        let early = pending.beginDrain(until: now)
        let late = pending.beginDrain(until: now + .seconds(2))
        let middle = pending.beginDrain(until: now + .seconds(1))
        XCTAssertEqual(pending.drainDeadline, now + .seconds(2))
        pending.endDrain(early)
        XCTAssertEqual(pending.drainDeadline, now + .seconds(2))
        pending.endDrain(late)
        pending.endDrain(late)
        XCTAssertEqual(pending.drainDeadline, now + .seconds(1))
        pending.endDrain(middle)
        XCTAssertNil(pending.drainDeadline)
    }

    // MARK: - Helpers

    private let failure = CaptureFailure(host: "example.com", reason: "aborted")

    /// Gives up at once without a drain, and does not try again before the test is over.
    private func makeLog() throws -> (URL, CaptureFailureLog) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var log = CaptureFailureLog(directory: directory)
        log.appendTimeout = 0
        log.contentionCooldown = .seconds(60)
        // Like the tunnel, which does this before anything can fail.
        _ = try log.latestClear()
        return (directory, log)
    }

    private func makeStores(_ log: CaptureFailureLog) throws -> RecordStoreProvider {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        return try .init(defaults: XCTUnwrap(UserDefaults(suiteName: suite)), open: { container }, failures: log)
    }

    /// Keeps the lock taken, like the other process would, until the returned descriptor is closed.
    private func takeLock(in directory: URL) throws -> Int32 {
        let descriptor = open(directory.appendingPathComponent("mudmouth-failures.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return descriptor
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
