//
//  StalledEpochTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOPosix
import NIOSSL
import os
import SwiftData
import XCTest

/// The file of the epoch is shared with another process, so using it can take any time. All connections of the tunnel are
/// served by one event loop, which must go on meanwhile.
public final class StalledEpochTests: XCTestCase {
    /// Far below the time the file stays blocked, and far above what a busy machine needs.
    private static let longestPause: Duration = .seconds(3)

    // MARK: - The whole proxy

    func testTrafficAndDeadlinesContinueWhileTheEpochIsUnknown() async throws {
        let rig = try await makeRig(epoch: .failing)
        XCTAssertNil(rig.stores.epochs.latest)
        rig.file.mode = .blocked

        try await rig.exchange("/unknown")
        try await wait { rig.file.isWaitedFor }
        let beats = rig.heartbeat.count
        try await rig.exchange("/blocked")
        // Forwarded once the deadline of the phase ended the hook.
        try await rig.exchange("/hanging", body: "{}")
        XCTAssertEqual(rig.timeouts.withLock { $0 }, 1)
        try await wait { rig.heartbeat.count > beats + 10 }
        XCTAssertLessThan(rig.heartbeat.longestPause, Self.longestPause)
        // However many arrived, only one of them waits for the file.
        XCTAssertEqual(rig.file.waiting, 1)
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 3)
        XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "save_failed")
        XCTAssertEqual(rig.stores.budget.retainedBytes, 0)

        rig.file.mode = .available
        try await wait { rig.stores.epochs.latest != nil }
        try await rig.exchange("/recorded")
        try await wait { try rig.paths() == ["/recorded"] }
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 3)
        try await wait { ProxyRecorder.lastRecordingError(in: rig.defaults) == nil }
        await rig.proxy.stop()
    }

    /// Once while no request found the epoch, and once while the exchanges wait to be compared with it.
    func testAStopEndsInTimeWhileTheEpochCannotBeRead() async throws {
        for isKnown in [false, true] {
            let rig = try await makeRig(epoch: isKnown ? .available : .failing)
            rig.file.mode = .blocked
            try await rig.exchange("/1")
            try await wait { rig.file.isWaitedFor }
            try await rig.exchange("/2")

            let start = ContinuousClock.now
            await rig.proxy.stop()
            XCTAssertLessThan(start.duration(to: .now), .seconds(6), "\(isKnown)")
            XCTAssertLessThan(rig.heartbeat.longestPause, Self.longestPause, "\(isKnown)")
            XCTAssertTrue(rig.file.isWaitedFor, "\(isKnown)")
            // What could not be saved in time is counted before the stop returns, and not again afterwards.
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2, "\(isKnown)")
            rig.file.mode = .available
            try await wait { rig.stores.budget.pendingExchanges == 0 }
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2, "\(isKnown)")
            XCTAssertEqual(try rig.paths(), [], "\(isKnown)")
        }
    }

    /// The exchange was captured before the erasure, however late the file can be read.
    func testAnErasureCoversWhatArrivedBeforeItWhileTheFileIsBlocked() async throws {
        let rig = try await makeRig(epoch: .available)
        let first = try XCTUnwrap(rig.stores.epochs.latest)
        rig.file.mode = .blocked
        try await rig.exchange("/erased")
        try await wait { rig.file.isWaitedFor }
        try HistoryErasureEpoch.advance(epochURL: rig.file.url)
        // Nobody could tell the tunnel about the erasure yet, but this one arrived after it.
        try await rig.exchange("/later")
        XCTAssertEqual(rig.stores.epochs.latest, first)
        XCTAssertEqual(try rig.paths(), [])

        rig.file.mode = .available
        try await wait { try rig.paths() == ["/later"] }
        try await wait { rig.stores.budget.pendingExchanges == 0 && rig.stores.epochs.latest != first }
        XCTAssertEqual(try rig.paths(), ["/later"])
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0)
        await rig.proxy.stop()
    }

    // MARK: - Arrivals

    func testAnArrivalIsComparedWithAnErasureThatIsNotKnownYet() throws {
        let file = try EpochFile(directory: makeDirectory())
        let epochs = HistoryEpochCache(storage: file.storage)
        let first = try XCTUnwrap(epochs.latest)
        let before = epochs.arrival()
        XCTAssertTrue(before.belongs(to: first))
        try HistoryErasureEpoch.advance(epochURL: file.url)
        let after = epochs.arrival()
        let second = try XCTUnwrap(epochs.current())
        // The cache is not up to date.
        XCTAssertEqual(before.epoch, first.epoch)
        XCTAssertEqual(after.epoch, first.epoch)
        XCTAssertTrue(before.isErased(asOf: second))
        XCTAssertFalse(after.isErased(asOf: second))
        XCTAssertTrue(after.belongs(to: second))

        // Without an epoch to compare with, neither is known.
        XCTAssertFalse(before.isErased(asOf: nil))
        let unknown = HistoryArrival(epoch: nil, instant: .max)
        XCTAssertFalse(unknown.belongs(to: second))
        XCTAssertFalse(unknown.isErased(asOf: second))
    }

    func testAnEpochThatCannotBeComparedByTimeOnlyMatchesItself() throws {
        let epoch = UUID().uuidString
        // From an earlier version, from before the device was started again, and one that starts right now.
        let starts: [UInt64?] = [nil, .max, 5]
        for startedAt in starts {
            let marker = HistoryErasureEpoch.Marker(epoch: epoch, startedAt: startedAt)
            XCTAssertTrue(HistoryArrival(epoch: epoch, instant: 5).belongs(to: marker))
            XCTAssertTrue(HistoryArrival(epoch: "other", instant: 5).isErased(asOf: marker))
        }
        let url = try makeDirectory().appendingPathComponent("epoch.json")
        try Data(#"{"epoch":"\#(epoch)"}"#.utf8).write(to: url)
        XCTAssertEqual(try HistoryErasureEpoch.currentMarker(epochURL: url), .init(epoch: epoch, startedAt: nil))
        XCTAssertEqual(HistoryEpochCache(storage: .init(epochURL: url)).arrival().epoch, epoch)
    }

    // MARK: - Helpers

    private struct Rig {
        let proxy: LocalHTTPProxy
        let address: SocketAddress
        let client: NIOSSLContext
        let heartbeat: Heartbeat
        let file: EpochFile
        let stores: RecordStoreProvider
        let defaults: UserDefaults
        let container: ModelContainer
        let timeouts: OSAllocatedUnfairLock<Int>

        /// Sends one request over a connection of its own and waits for the response.
        func exchange(_ path: String, body: String? = nil) async throws {
            var request = "\(body == nil ? "GET" : "POST") \(path) HTTP/1.1\r\nHost: example.com\r\n"
            if let body {
                request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
            }
            request += "\r\n\(body ?? "")"
            let group = MultiThreadedEventLoopGroup.singleton
            let reply = group.next().makePromise(of: String.self)
            // Otherwise a proxy that hangs would never fail the test.
            let timeout = group.next().scheduleTask(in: .seconds(10)) { reply.fail(CancellationError()) }
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { [client, request] channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(TunnelClient(context: client, request: request, reply: reply))
                    }
                }
                .connect(to: address).get()
            let text = try await reply.futureResult.get()
            timeout.cancel()
            XCTAssertTrue(text.hasPrefix("HTTP/1.1 204"), text)
            try await channel.close().get()
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    private func makeRig(epoch mode: EpochFile.Mode) async throws -> Rig {
        // The proxy has a single thread, like the tunnel, which nothing else uses.
        let proxyGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let identity = try TLSHandshakeFailureTests.Identity()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: identity.serverContext), Responder(isSilent: false),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let directory = try makeDirectory()
        let file = EpochFile(directory: directory)
        file.mode = mode
        let stores = RecordStoreProvider(
            defaults: defaults, open: { container }, lockURL: directory.appendingPathComponent("test.lock"),
            epochs: .init(storage: file.storage),
        )
        let timeouts = OSAllocatedUnfairLock(initialState: 0)
        let proxy = LocalHTTPProxy(group: proxyGroup) { true }
        let options = [ProxyOption(host: "example.com", paths: [], notify: false)]
        let serverAddress = try XCTUnwrap(server.localAddress)
        let listener = try await proxy.start(
            port: 0, allowedHosts: ["example.com"], serverContext: identity.serverContext, processor: HangingProcessor(), stores: stores,
            observerFactory: { ProxyRecorder(options: options, connectHost: $0.host, stores: stores) { true } },
            upstream: .init(address: { _, _ in serverAddress }, tlsConfiguration: identity.trustingConfiguration),
            hooks: .init(limits: .init(phaseDeadline: .milliseconds(200))) { diagnostic in
                if diagnostic.kind == .timedOut {
                    timeouts.withLock { $0 += 1 }
                }
            },
        )
        addTeardownBlock {
            file.mode = .available
            await proxy.stop()
            try? await server.close().get()
            try? await proxyGroup.shutdownGracefully()
            UserDefaults().removePersistentDomain(forName: suite)
        }
        return try .init(
            proxy: proxy, address: XCTUnwrap(listener.localAddress), client: NIOSSLContext(configuration: identity.trustingConfiguration),
            heartbeat: .init(on: proxyGroup.next()), file: file, stores: stores, defaults: defaults, container: container, timeouts: timeouts,
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 1_000 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
    }
}

/// The file of the epoch on a disk that can fail or stop answering.
private final class EpochFile: Sendable {
    enum Mode { case available, failing, blocked }

    private struct State {
        var mode = Mode.available
        var waiting = 0
    }

    let url: URL
    private let condition = NSCondition()
    /// Only accessed while `condition` is locked.
    private nonisolated(unsafe) var state = State()

    init(directory: URL) {
        url = directory.appendingPathComponent("epoch.json")
    }

    var mode: Mode {
        get { condition.withLock { state.mode } }
        set {
            condition.withLock {
                state.mode = newValue
                condition.broadcast()
            }
        }
    }

    var waiting: Int { condition.withLock { state.waiting } }
    var isWaitedFor: Bool { waiting > 0 }

    var storage: HistoryEpochCache.Storage {
        var storage = HistoryEpochCache.Storage(epochURL: url)
        storage.current = { [self, current = storage.current] in
            try access()
            return try current()
        }
        storage.ensureCurrent = { [self, ensureCurrent = storage.ensureCurrent] in
            try access()
            return try ensureCurrent()
        }
        return storage
    }

    private func access() throws {
        try condition.withLock {
            state.waiting += 1
            defer { state.waiting -= 1 }
            // Ends by itself, so that a regression fails the test instead of hanging it.
            let deadline = Date(timeIntervalSinceNow: 30)
            while state.mode == .blocked, condition.wait(until: deadline) {}
            guard state.mode == .available else { throw CocoaError(.fileReadUnknown) }
        }
    }
}

/// Runs on the event loop of the proxy, and tells for how long that did nothing.
private final class Heartbeat: Sendable {
    private struct State {
        var count = 0
        var last = ContinuousClock.now
        var longestPause: Duration = .zero
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(on eventLoop: any EventLoop) {
        eventLoop.scheduleRepeatedTask(initialDelay: .zero, delay: .milliseconds(5)) { [state] _ in
            state.withLock { state in
                state.count += 1
                state.longestPause = max(state.longestPause, state.last.duration(to: .now))
                state.last = .now
            }
        }
    }

    var count: Int { state.withLock { $0.count } }

    /// Including the one that has not ended yet.
    var longestPause: Duration { state.withLock { max($0.longestPause, $0.last.duration(to: .now)) } }
}

/// Never answers for `/hanging`, so only the deadline of the phase ends the wait.
private struct HangingProcessor: HTTPPluginProcessing {
    func matches(_ request: HTTPPluginRequest) -> Bool {
        request.path == "/hanging"
    }

    func isAuthorized() async -> Bool {
        true
    }

    func process(_: HTTPPluginPhase, request _: HTTPPluginRequest, response _: HTTPPluginResponse?) async throws -> Data? {
        try await Task.sleep(for: .seconds(60))
        return nil
    }
}
