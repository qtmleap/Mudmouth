//
//  ShutdownDrainTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import os
import SwiftData
import XCTest

/// The process of the tunnel may end right after it stopped. Until then everything must be written or counted as lost,
/// however long another process keeps a lock.
@MainActor
public final class ShutdownDrainTests: XCTestCase {
    private let host = "example.com"

    func testADrainEndsInTimeAndCountsWhatItGivesUp() async throws {
        // Without the drain, the first save alone would wait for a minute.
        let rig = try makeRig(lockTimeout: 60)
        let (lock, failuresLock) = try (takeLock(at: rig.lockURL), takeLock(at: rig.failuresLockURL))
        let recorder = rig.makeRecorder()
        for index in 0 ..< 5 {
            exchange("/\(index)", with: recorder)
        }
        recorder.exchangeFailed(host: host, reason: "aborted")

        let start = ContinuousClock.now
        await rig.stores.drain(timeout: 0.8)
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(600))
        XCTAssertLessThan(elapsed, .seconds(5))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 5)
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "save_failed")
        try await wait { rig.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(rig.stores.budget.retainedBytes, 0)
        // Kept for as long as the process lives, and the next run waits for the lock as usual.
        XCTAssertEqual(rig.failures.pending.count, 1)
        XCTAssertNil(rig.failures.pending.drainDeadline)

        // Nothing is accepted any more, even though the lock is free again.
        close(lock)
        close(failuresLock)
        exchange("/late", with: recorder)
        try await wait { rig.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 6)
        XCTAssertEqual(try rig.paths(), [])

        // The next run shares the container, and with it the queue.
        let next = try makeRig(container: rig.container, lockURL: rig.lockURL)
        exchange("/next", with: next.makeRecorder())
        await next.stores.drain()
        XCTAssertEqual(try next.paths(), ["/next"])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: next.defaults).count, 0)
    }

    func testADrainWaitsForSavesFailuresAndTheLastNotification() async throws {
        let rig = try makeRig(lockTimeout: 60)
        let (posts, scheduled) = (OSAllocatedUnfairLock(initialState: 0), OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]()))
        let notifier = HistoryChangeNotifier(
            post: { posts.withLock { $0 += 1 } },
            // Far slower than the process ends.
            schedule: { _, work in scheduled.withLock { $0.append(work) } },
        )
        try await HistoryChangeNotifier.$shared.withValue(notifier) {
            let (lock, failuresLock) = try (takeLock(at: rig.lockURL), takeLock(at: rig.failuresLockURL))
            let recorder = rig.makeRecorder()
            for index in 0 ..< 5 {
                exchange("/\(index)", with: recorder)
            }
            recorder.exchangeFailed(host: host, reason: "aborted")
            // The first attempt to write the failure is over, and the next one is a minute away.
            ProxyRecorder.failuresQueue.sync {}
            XCTAssertEqual(rig.failures.pending.count, 1)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                close(lock)
                close(failuresLock)
            }
            let start = ContinuousClock.now
            await rig.stores.drain(timeout: 30)
            XCTAssertLessThan(start.duration(to: .now), .seconds(15))
        }
        XCTAssertEqual(try rig.paths(), (0 ..< 5).map { "/\($0)" })
        XCTAssertEqual(try rig.failures.read().failures.map(\.host), [host])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
        // One at the first change and one for the others, which did not wait for the end of the interval.
        XCTAssertEqual(posts.withLock { $0 }, 2)
        for work in scheduled.withLock({ $0 }) {
            work()
        }
        XCTAssertEqual(posts.withLock { $0 }, 2)
    }

    func testASaveThatHangsIsCountedOnceAndDoesNotBlockTheDrain() async throws {
        let rig = try makeRig()
        let (isSaving, mayFinish) = (TestFlag(false), DispatchSemaphore(value: 0))
        var operations = RecordStore.Operations()
        operations.save = { _ in
            isSaving.isOn = true
            mayFinish.wait()
            throw CocoaError(.fileWriteUnknown)
        }
        let store = RecordStore(container: rig.container, defaults: rig.defaults, operations: operations, lockURL: rig.lockURL)
        let completions = OSAllocatedUnfairLock(initialState: 0)
        // The third was counted when a part of it was dropped, and the last must not be recorded.
        for (isCounted, isGranted) in [(false, true), (false, true), (true, true), (false, false)] {
            store.enqueue(message("/"), isCounted: isCounted, isConsentGranted: { isGranted }, completion: { id in
                XCTAssertNil(id)
                completions.withLock { $0 += 1 }
            })
        }
        try await wait { isSaving.isOn }
        let start = ContinuousClock.now
        await store.drain(lockDeadline: start + .milliseconds(100), deadline: start + .milliseconds(300))
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2)

        mayFinish.signal()
        try await wait { completions.withLock { $0 } == 4 }
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2)
        XCTAssertEqual(try rig.paths(), [])
    }

    func testDrainingWithNothingToDoReturnsAtOnce() async throws {
        let rig = try makeRig()
        let start = ContinuousClock.now
        await rig.stores.drain(timeout: 60)
        await rig.stores.drain(timeout: 60)
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
    }

    // MARK: - Overlapping runs

    /// A replacement run may begin while the previous one still waits for its connections to close.
    func testTheEndOfARunDoesNotDrainTheRunThatReplacedIt() async throws {
        let (first, second) = try (makeRig(), makeRig())
        let context = try TLSHandshakeFailureTests.Identity().serverContext
        let (isClosing, mayFinish) = (TestFlag(false), TestFlag(false))
        let proxy = LocalHTTPProxy(group: MultiThreadedEventLoopGroup.singleton, isConsentGranted: { true }, didRequestClose: {
            // Only the first run is held.
            guard !isClosing.isOn else { return }
            isClosing.isOn = true
            while !mayFinish.isOn {
                try? await Task.sleep(for: .milliseconds(5))
            }
        })
        _ = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: first.stores)
        exchange("/first", with: first.makeRecorder())

        let isStopped = TestFlag(false)
        let stop = Task {
            await proxy.stop()
            isStopped.isOn = true
        }
        try await wait { isClosing.isOn }
        let listener = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: second.stores)
        let recorder = second.makeRecorder()
        exchange("/during", with: recorder)
        XCTAssertFalse(isStopped.isOn)
        mayFinish.isOn = true
        await stop.value

        // The first run has ended for good, and what it had captured is written.
        XCTAssertEqual(try first.paths(), ["/first"])
        exchange("/late", with: first.makeRecorder())
        try await wait { first.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try first.paths(), ["/first"])
        // The second one is untouched: it still accepts connections and exchanges.
        XCTAssertTrue(listener.isActive)
        exchange("/after", with: recorder)
        try await wait { second.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try second.paths(), ["/during", "/after"])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: second.defaults).count, 0)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: second.defaults))

        // Until it is stopped itself.
        await proxy.stop()
        XCTAssertFalse(listener.isActive)
        exchange("/late", with: recorder)
        try await wait { second.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try second.paths(), ["/during", "/after"])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: second.defaults).count, 1)
    }

    /// The process may end as soon as any of them returns.
    func testASecondStopWaitsForTheRunThatIsStillEnding() async throws {
        let rig = try makeRig()
        let context = try TLSHandshakeFailureTests.Identity().serverContext
        let (isClosing, mayFinish, isSecondDone) = (TestFlag(false), TestFlag(false), TestFlag(false))
        let proxy = LocalHTTPProxy(group: MultiThreadedEventLoopGroup.singleton, isConsentGranted: { true }, didRequestClose: {
            guard !isClosing.isOn else { return }
            isClosing.isOn = true
            while !mayFinish.isOn {
                try? await Task.sleep(for: .milliseconds(5))
            }
        })
        _ = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: rig.stores)
        let first = Task { await proxy.stop() }
        try await wait { isClosing.isOn }
        // Captured before the last connection is closed.
        exchange("/last", with: rig.makeRecorder())
        let second = Task {
            await proxy.stop()
            isSecondDone.isOn = true
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(isSecondDone.isOn)
        mayFinish.isOn = true
        await second.value
        XCTAssertEqual(try rig.paths(), ["/last"])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
        await first.value
    }

    func testStoppingThroughTheHandleDrainsItsRunOnly() async throws {
        let (first, second) = try (makeRig(), makeRig())
        let context = try TLSHandshakeFailureTests.Identity().serverContext
        let proxy = LocalHTTPProxy(group: MultiThreadedEventLoopGroup.singleton) { true }
        let handle = MITMRunHandle()
        _ = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: first.stores, runHandle: handle)
        exchange("/first", with: first.makeRecorder())
        await handle.stop()
        XCTAssertEqual(try first.paths(), ["/first"])

        _ = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: second.stores)
        await handle.stop()
        exchange("/second", with: second.makeRecorder())
        await proxy.stop()
        XCTAssertEqual(try second.paths(), ["/second"], "the old handle must not have ended these stores")
    }

    // MARK: - Connections that do not close

    func testAStopGivesUpOnAChannelThatNeverClosesAndStillDrains() async throws {
        let rig = try makeRig()
        let proxy = LocalHTTPProxy(group: MultiThreadedEventLoopGroup.singleton, isConsentGranted: { true }, closeTimeout: 0.3)
        let context = try TLSHandshakeFailureTests.Identity().serverContext
        let listener = try await proxy.start(port: 0, allowedHosts: [host], serverContext: context, stores: rig.stores)
        try await listener.pipeline.addHandler(CloseIgnoringHandler(), name: "wedge").get()
        exchange("/captured", with: rig.makeRecorder())

        try await assertStopGivesUp(proxy)
        XCTAssertTrue(listener.isActive, "the close future must still be pending")
        XCTAssertEqual(try rig.paths(), ["/captured"])
        exchange("/late", with: rig.makeRecorder())
        try await wait { rig.stores.budget.pendingExchanges == 0 }
        XCTAssertEqual(try rig.paths(), ["/captured"], "the stores were drained")

        try await listener.pipeline.removeHandler(name: "wedge").get()
        try await listener.close().get()
    }

    /// Not even the timeout may depend on the event loop.
    func testAStopGivesUpOnAnEventLoopThatHangs() async throws {
        let rig = try makeRig()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (isHanging, mayContinue) = (TestFlag(false), DispatchSemaphore(value: 0))
        let proxy = LocalHTTPProxy(group: group, isConsentGranted: { true }, closeTimeout: 0.3)
        let context = try TLSHandshakeFailureTests.Identity().serverContext
        // Called on the event loop of the accepted connection.
        let hang: @Sendable (HTTPHookAuthority) -> (any HTTPExchangeObserving)? = { _ in
            isHanging.isOn = true
            mayContinue.wait()
            return nil
        }
        let listener = try await proxy.start(
            port: 0, allowedHosts: [host], serverContext: context, stores: rig.stores, observerFactory: hang,
        )
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(to: XCTUnwrap(listener.localAddress)).get()
        try await wait { isHanging.isOn }
        exchange("/captured", with: rig.makeRecorder())

        try await assertStopGivesUp(proxy)
        XCTAssertEqual(try rig.paths(), ["/captured"])

        // What was given up still closes once that is possible.
        mayContinue.signal()
        try await listener.closeFuture.get()
        try await client.closeFuture.get()
        try await group.shutdownGracefully()
    }

    /// Fails instead of hanging when the stop never returns.
    private func assertStopGivesUp(_ proxy: LocalHTTPProxy) async throws {
        let isStopped = TestFlag(false)
        let start = ContinuousClock.now
        Task {
            await proxy.stop()
            isStopped.isOn = true
        }
        try await wait { isStopped.isOn }
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(300))
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    // MARK: - Helpers

    private struct Rig {
        let defaults: UserDefaults
        let container: ModelContainer
        let lockURL: URL
        let failuresLockURL: URL
        let failures: CaptureFailureLog
        let stores: RecordStoreProvider
        let host: String

        func makeRecorder() -> ProxyRecorder {
            .init(options: [.init(host: host, paths: [], notify: false)], stores: stores) { true }
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    private func makeRig(container: ModelContainer? = nil, lockURL: URL? = nil, lockTimeout: TimeInterval = 5) throws -> Rig {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try container ?? ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let lockURL = lockURL ?? directory.appendingPathComponent("store.lock")
        let failuresLockURL = directory.appendingPathComponent("failures.lock")
        var failures = CaptureFailureLog(fileURL: directory.appendingPathComponent("failures.json"), lockURL: failuresLockURL)
        failures.appendTimeout = 0
        failures.contentionCooldown = .seconds(60)
        let stores = RecordStoreProvider(
            defaults: defaults, open: { container }, failures: failures, lockURL: lockURL, lockTimeout: lockTimeout,
        )
        // The latest clear is known before anything can fail.
        ProxyRecorder.failuresQueue.sync {}
        return .init(
            defaults: defaults,
            container: container,
            lockURL: lockURL,
            failuresLockURL: failuresLockURL,
            failures: failures,
            stores: stores,
            host: host,
        )
    }

    /// Keeps the lock taken, like another process would, until the returned descriptor is closed.
    private func takeLock(at lockURL: URL) throws -> Int32 {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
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

    private func exchange(_ path: String, with recorder: ProxyRecorder) {
        recorder.requestHead(.init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host]))
        recorder.responseHead(.init(version: .http1_1, status: .ok))
        recorder.responseEnd()
    }

    private func message(_ path: String) -> HTTP.MessageContainer {
        .init(
            request: .init(head: .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": host])),
            response: .init(head: .init(version: .http1_1, status: .ok)),
        )
    }
}

/// The channel never closes, so its close future stays pending.
private final class CloseIgnoringHandler: ChannelOutboundHandler, RemovableChannelHandler, Sendable {
    typealias OutboundIn = NIOAny

    func close(context _: ChannelHandlerContext, mode _: CloseMode, promise _: EventLoopPromise<Void>?) {}
}
