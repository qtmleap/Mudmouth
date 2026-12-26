//
//  RecordingContentionTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import os
import SwiftData
import XCTest

/// Exchanges that are lost while saving must stay visible, and waiting for the history must not keep the main actor from
/// stopping the tunnel or outlast a withdrawn consent.
@MainActor
public final class RecordingContentionTests: XCTestCase {
    private enum Failure: Error { case expected }

    private let host = "example.com"

    // MARK: - Lost exchanges

    func testAFailedSaveStaysCountedAfterAnImmediateRecovery() throws {
        let rig = try makeRig()
        let (isSaveFailing, isFetchFailing) = (TestFlag(false), TestFlag(false))
        var operations = RecordStore.Operations()
        operations.save = { context in
            guard !isSaveFailing.isOn else { throw Failure.expected }
            try context.save()
        }
        operations.findGroup = { host, context in
            guard !isFetchFailing.isOn else { throw Failure.expected }
            return try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }
        let store = RecordStore(
            container: rig.container, defaults: rig.defaults, operations: operations, lockURL: rig.lockURL, lockTimeout: 0.1,
        )
        let failures: [(reason: String, begin: () throws -> () -> Void)] = [
            ("save_failed", { isSaveFailing.isOn = true; return { isSaveFailing.isOn = false } }),
            ("fetch_failed", { isFetchFailing.isOn = true; return { isFetchFailing.isOn = false } }),
            ("save_failed", { [self] in let lock = try takeLock(at: rig.lockURL); return { close(lock) } }),
        ]
        for (index, failure) in failures.enumerated() {
            let end = try failure.begin()
            XCTAssertNil(store.saveAndWait(message("/lost")))
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), failure.reason)
            end()
            XCTAssertNotNil(store.saveAndWait(message("/\(index)")))
            // Recording works again, but the loss was not seen by anyone yet.
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, index + 1)
        }
        XCTAssertNotNil(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).lastDropDate)
        XCTAssertEqual(try rig.paths(), ["/0", "/1", "/2"])
    }

    func testExchangesWithoutAStoreAreCounted() throws {
        let defaults = try makeDefaults()
        let stores = RecordStoreProvider(defaults: defaults, open: { throw Failure.expected })
        // Nothing was captured yet when the store failed to open.
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 0)
        let recorder = ProxyRecorder(options: [.init(host: host, paths: [], notify: false)], stores: stores) { true }
        exchange("/1", with: recorder)
        exchange("/2", with: recorder)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 2)
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: defaults), "store_unavailable")
    }

    func testAnIncompleteExchangeThatIsNotSavedEitherIsCountedOnce() async throws {
        let rig = try makeRig(lockTimeout: 0.1, budget: .init(maxBytes: 5_000))
        let lock = try takeLock(at: rig.lockURL)
        defer { close(lock) }
        let recorder = rig.makeRecorder { true }
        recorder.requestHead(requestHead("/"))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseBody(ByteBuffer(repeating: 0x61, count: 6_000))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 1)
        recorder.responseEnd()
        try await wait { rig.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "save_failed")
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 1)
    }

    // MARK: - Contention

    func testQueuedSavesShareOneWaitAndTheMainActorStaysResponsive() async throws {
        let count = 32
        let rig = try makeRig(lockTimeout: 1, budget: .init(maxExchanges: count))
        let lock = try takeLock(at: rig.lockURL)
        defer { close(lock) }
        let recorder = rig.makeRecorder { true }
        let start = ContinuousClock.now
        for index in 0 ..< count {
            exchange("/\(index)", with: recorder)
        }
        XCTAssertEqual(rig.stores.budget.pendingExchanges, count)
        let longestPause = try await longestMainActorPause { rig.stores.budget.pendingExchanges > 0 }
        let elapsed = start.duration(to: .now)

        XCTAssertGreaterThanOrEqual(elapsed, .seconds(1))
        // One after the other they would have taken 32 seconds.
        XCTAssertLessThan(elapsed, .seconds(10))
        XCTAssertLessThan(longestPause, .milliseconds(500))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, count)
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "save_failed")
        XCTAssertEqual(rig.stores.budget.retainedBytes, 0)

        // A lock that is free again is taken at once, without waiting for the end of the cooldown.
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        exchange("/next", with: recorder)
        try await wait { rig.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try rig.paths(), ["/next"])
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
    }

    func testTheLockIsWaitedForAgainAfterTheCooldown() throws {
        let rig = try makeRig()
        let store = RecordStore(
            container: rig.container, defaults: rig.defaults, lockURL: rig.lockURL, lockTimeout: 0.3, contentionCooldown: .seconds(1),
        )
        let lock = try takeLock(at: rig.lockURL)
        defer { close(lock) }
        func timeToGiveUp() -> Duration {
            let start = ContinuousClock.now
            XCTAssertNil(store.saveAndWait(message("/lost")))
            return start.duration(to: .now)
        }
        XCTAssertGreaterThanOrEqual(timeToGiveUp(), .milliseconds(300))
        XCTAssertLessThan(timeToGiveUp(), .milliseconds(300))
        usleep(1_000_000)
        XCTAssertGreaterThanOrEqual(timeToGiveUp(), .milliseconds(300))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 3)
    }

    // MARK: - Withdrawn consent

    func testNothingIsSavedOrCountedAfterTheConsentIsWithdrawnWhileWaiting() async throws {
        for isLockReleased in [true, false] {
            let rig = try makeRig(lockTimeout: isLockReleased ? 30 : 1)
            let lock = try takeLock(at: rig.lockURL)
            defer { close(lock) }
            let (isGranted, checks) = (TestFlag(true), OSAllocatedUnfairLock(initialState: 0))
            let recorder = rig.makeRecorder {
                checks.withLock { $0 += 1 }
                return isGranted.isOn
            }
            let queue = try XCTUnwrap(rig.stores.storeOrFlag()).writer.queue
            queue.suspend()
            for index in 0 ..< 10 {
                exchange("/\(index)", with: recorder)
            }
            // The next check is the one the first save makes before it waits for the lock.
            let checksBefore = checks.withLock { $0 }
            queue.resume()
            try await wait { checks.withLock { $0 } > checksBefore }
            XCTAssertEqual(rig.stores.budget.pendingExchanges, 10)

            isGranted.isOn = false
            if isLockReleased {
                XCTAssertEqual(flock(lock, LOCK_UN), 0)
            }
            let start = ContinuousClock.now
            let longestPause = try await longestMainActorPause { rig.stores.budget.pendingExchanges > 0 }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3))
            XCTAssertLessThan(longestPause, .milliseconds(500))
            XCTAssertEqual(try rig.paths(), [])
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
            XCTAssertEqual(rig.stores.budget.retainedBytes, 0)
        }
    }

    func testAWithdrawalRightBeforeTheCommitIsRolledBack() throws {
        let rig = try makeRig()
        let (isGranted, isWithdrawing) = (TestFlag(true), TestFlag(false))
        var operations = RecordStore.Operations()
        operations.findGroup = { host, context in
            if isWithdrawing.isOn {
                isGranted.isOn = false
            }
            return try context.fetch(FetchDescriptor<RecordGroup>(predicate: #Predicate { $0.host == host })).first
        }
        let store = RecordStore(container: rig.container, defaults: rig.defaults, operations: operations, lockURL: rig.lockURL)
        XCTAssertNotNil(store.saveAndWait(message("/1")) { isGranted.isOn })
        // Once into the existing group and once with a new one.
        for host in [host, "other.example.com"] {
            isGranted.isOn = true
            isWithdrawing.isOn = true
            XCTAssertNil(store.saveAndWait(message("/withdrawn", host: host)) { isGranted.isOn })
            XCTAssertFalse(isGranted.isOn)
            XCTAssertFalse(store.hasPendingChanges)
            XCTAssertEqual(try rig.paths(), ["/1"])
        }
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)

        (isGranted.isOn, isWithdrawing.isOn) = (true, false)
        XCTAssertNotNil(store.saveAndWait(message("/2")) { isGranted.isOn })
        XCTAssertEqual(try rig.paths(), ["/1", "/2"])
        XCTAssertEqual(try rig.container.makeContext().fetchCount(FetchDescriptor<RecordGroup>()), 1)
        XCTAssertEqual(try rig.container.makeContext().fetchCount(FetchDescriptor<HTTP.Request>()), 2)
    }

    // MARK: - Helpers

    private struct Rig {
        let defaults: UserDefaults
        let container: ModelContainer
        let lockURL: URL
        let stores: RecordStoreProvider
        let host: String

        func makeRecorder(isConsentGranted: @escaping @Sendable () -> Bool) -> ProxyRecorder {
            .init(options: [.init(host: host, paths: [], notify: false)], stores: stores, isConsentGranted: isConsentGranted)
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    private func makeRig(lockTimeout: TimeInterval = 5, budget: RecordingBudget = .init()) throws -> Rig {
        let defaults = try makeDefaults()
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let lockURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
        addTeardownBlock { try? FileManager.default.removeItem(at: lockURL) }
        let stores = RecordStoreProvider(
            defaults: defaults, open: { container }, budget: budget, lockURL: lockURL, lockTimeout: lockTimeout,
        )
        return .init(defaults: defaults, container: container, lockURL: lockURL, stores: stores, host: host)
    }

    /// Keeps the lock taken, like another process would, until the returned descriptor is unlocked or closed.
    private func takeLock(at lockURL: URL) throws -> Int32 {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return descriptor
    }

    /// The longest time the main actor did not get to run although it had something to do.
    private func longestMainActorPause(while condition: () -> Bool) async throws -> Duration {
        let start = ContinuousClock.now
        var (last, longest) = (start, Duration.zero)
        while condition(), start.duration(to: last) < .seconds(10) {
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            longest = max(longest, last.duration(to: now))
            last = now
        }
        XCTAssertFalse(condition())
        return longest
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
    }

    private func exchange(_ path: String, with recorder: ProxyRecorder) {
        recorder.requestHead(requestHead(path))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseEnd()
    }

    private func requestHead(_ path: String, host: String? = nil) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host ?? self.host])
    }

    private func message(_ path: String, host: String? = nil) -> HTTP.MessageContainer {
        .init(request: .init(head: requestHead(path, host: host)), response: .init(head: .init(version: .http1_1, status: .ok)))
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }
}
