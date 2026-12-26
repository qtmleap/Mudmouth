//
//  StalledFailureLogTests.swift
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

/// The files of the failures are shared with another process, so using them can take any time. Failures happen on the only
/// event loop of the tunnel, which must go on meanwhile. Here every access waits until it is released, even the first one of a run.
public final class StalledFailureLogTests: XCTestCase {
    /// Far below the time the files stay blocked, and far above what a busy machine needs.
    private static let longestPause: Duration = .seconds(3)

    /// Once while the latest clear is not known yet, and once while it is.
    func testTrafficAndDeadlinesContinueWhileTheFilesAreBlocked() async throws {
        for isKnown in [false, true] {
            let rig = try await makeRig(isKnown: isKnown)
            try await rig.fail()
            try await wait { rig.storage.waiting == 1 }
            let beats = rig.heartbeat.count
            try await rig.fail()
            try await rig.exchange("/forwarded")
            // Forwarded once the deadline of the phase ended the hook.
            try await rig.exchange("/hanging", body: "{}")
            XCTAssertEqual(rig.timeouts.withLock { $0 }, 1, "\(isKnown)")
            try await rig.addBurst(0 ..< 500)
            XCTAssertEqual(rig.log.pending.count, CaptureFailureLog.maxFailures, "\(isKnown)")
            try await wait { rig.heartbeat.count > beats + 10 }
            XCTAssertLessThan(rig.heartbeat.longestPause, Self.longestPause, "\(isKnown)")
            // However many failed, only one of them waits for the files.
            XCTAssertEqual(rig.storage.waiting, 1, "\(isKnown)")

            rig.release()
            // All of them happened after the only epoch started.
            XCTAssertEqual(try rig.log.read().failures.map(\.reason), (450 ..< 500).map(String.init), "\(isKnown)")
            XCTAssertTrue(rig.log.pending.isEmpty, "\(isKnown)")
            await rig.proxy.stop()
        }
    }

    func testAStopEndsInTimeWhileTheFilesAreBlocked() async throws {
        for isKnown in [false, true] {
            let rig = try await makeRig(isKnown: isKnown)
            try await rig.fail()
            try await wait { rig.storage.waiting == 1 }
            try await rig.fail()

            let start = ContinuousClock.now
            await rig.proxy.stop()
            XCTAssertLessThan(start.duration(to: .now), .seconds(6), "\(isKnown)")
            XCTAssertLessThan(rig.heartbeat.longestPause, Self.longestPause, "\(isKnown)")
            XCTAssertEqual(rig.storage.waiting, 1, "\(isKnown)")
            // Nothing was lost, as long as the process lives.
            rig.release()
            XCTAssertEqual(try rig.log.read().failures.count, 2, "\(isKnown)")
        }
    }

    /// The app erases the log while the tunnel cannot notice it.
    func testAClearCoversWhatArrivedBeforeItWhileTheFilesAreBlocked() async throws {
        for isKnown in [false, true] {
            let rig = try await makeRig(isKnown: isKnown)
            let app = CaptureFailureLog(directory: rig.storage.directory)
            let first = try app.latestClear()
            try await rig.fail()
            try await rig.addBurst(0 ..< 10)
            try await wait { rig.storage.waiting == 1 }
            XCTAssertFalse(try app.clear(), "\(isKnown)")
            try await rig.addBurst(10 ..< 20)
            XCTAssertEqual(rig.log.pending.latestClear.clearEpoch, isKnown ? first.clearEpoch : nil)
            XCTAssertEqual(rig.storage.waiting, 1, "\(isKnown)")
            XCTAssertLessThan(rig.heartbeat.longestPause, Self.longestPause, "\(isKnown)")

            rig.release()
            XCTAssertEqual(try app.read().failures.map(\.reason), (10 ..< 20).map(String.init), "\(isKnown)")
            XCTAssertEqual(rig.log.pending.latestClear, try app.latestClear(), "\(isKnown)")
            await rig.proxy.stop()
        }
    }

    // MARK: - Helpers

    private struct Rig {
        let proxy: LocalHTTPProxy
        let address: SocketAddress
        let client: NIOSSLContext
        let eventLoop: any EventLoop
        let heartbeat: Heartbeat
        let isKnown: Bool
        let storage: BlockedDirectory
        let log: CaptureFailureLog
        let stores: RecordStoreProvider
        let timeouts: OSAllocatedUnfairLock<Int>

        /// Sends one request over a connection of its own and waits for the response.
        func exchange(_ path: String, body: String? = nil) async throws {
            let text = try await send(path, body: body)
            XCTAssertTrue(text.hasPrefix("HTTP/1.1 204"), text)
        }

        /// The upstream closes the connection instead of answering, which the proxy reports on its event loop. The client may
        /// notice that first, so this waits for the report.
        func fail() async throws {
            let expected = reported + 1
            let text = try? await send("/fail")
            XCTAssertNotEqual(text?.hasPrefix("HTTP/1.1 204"), true)
            for _ in 0 ..< 1_000 where reported != expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(reported, expected)
        }

        /// The failures that are not written yet, as long as they are few. Once the latest clear is known, the first one is taken
        /// by the flush that waits for the files. Until then that waits for the clear, and takes none.
        private var reported: Int {
            log.pending.count + (isKnown ? storage.waiting : 0)
        }

        /// Lets the queue finish what it was given.
        func release() {
            storage.isBlocked = false
            ProxyRecorder.failuresQueue.sync {}
        }

        /// Reports failures on the event loop of the proxy, each with a number as its reason.
        func addBurst(_ reasons: Range<Int>) async throws {
            try await eventLoop.submit { [stores] in
                let recorder = StalledFailureLogTests.makeRecorder(stores)
                for reason in reasons {
                    recorder.exchangeFailed(host: "example.com", reason: "\(reason)")
                }
            }.get()
        }

        private func send(_ path: String, body: String? = nil) async throws -> String {
            var request = "\(body == nil ? "GET" : "POST") \(path) HTTP/1.1\r\nHost: example.com\r\n"
            if let body {
                request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
            }
            request += "\r\n\(body ?? "")"
            let group = MultiThreadedEventLoopGroup.singleton
            let reply = group.next().makePromise(of: String.self)
            // Otherwise a proxy that hangs would never fail the test.
            let timeout = group.next().scheduleTask(in: .seconds(10)) {
                XCTFail("No reply for \(path)")
                reply.fail(CancellationError())
            }
            defer { timeout.cancel() }
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { [client, request] channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(TunnelClient(context: client, request: request, reply: reply))
                    }
                }
                .connect(to: address).get()
            defer { channel.close(promise: nil) }
            return try await reply.futureResult.get()
        }
    }

    private static func makeRecorder(_ stores: RecordStoreProvider) -> ProxyRecorder {
        .init(options: [.init(host: "example.com", paths: [], notify: false)], stores: stores) { true }
    }

    /// - Parameter isKnown: Whether the latest clear was read before the files are blocked.
    private func makeRig(isKnown: Bool) async throws -> Rig {
        // The proxy has a single thread, like the tunnel, which nothing else uses.
        let proxyGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let identity = try TLSHandshakeFailureTests.Identity()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([NIOSSLServerHandler(context: identity.serverContext), Upstream()])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // An earlier run of the tunnel started the first epoch.
        _ = try CaptureFailureLog(directory: directory).latestClear()
        let storage = BlockedDirectory(directory)
        let log = CaptureFailureLog(findSharedDirectory: storage.find)
        if isKnown {
            _ = try log.latestClear()
        }
        storage.isBlocked = true
        // Does not wait for them either.
        let stores = RecordStoreProvider(
            defaults: defaults, open: { container }, failures: log, lockURL: directory.appendingPathComponent("test.lock"),
            epochURL: directory.appendingPathComponent("epoch.json"),
        )
        let timeouts = OSAllocatedUnfairLock(initialState: 0)
        let proxy = LocalHTTPProxy(group: proxyGroup) { true }
        addTeardownBlock {
            // The queue is shared by all tests.
            storage.isBlocked = false
            ProxyRecorder.failuresQueue.sync {}
            await proxy.stop()
            try? await server.close().get()
            try? await proxyGroup.shutdownGracefully()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let serverAddress = try XCTUnwrap(server.localAddress)
        let listener = try await proxy.start(
            port: 0, allowedHosts: ["example.com"], serverContext: identity.serverContext, processor: HangingProcessor(), stores: stores,
            observerFactory: { _ in Self.makeRecorder(stores) },
            upstream: .init(address: { _, _ in serverAddress }, tlsConfiguration: identity.trustingConfiguration),
            hooks: .init(limits: .init(phaseDeadline: .milliseconds(200))) { diagnostic in
                if diagnostic.kind == .timedOut {
                    timeouts.withLock { $0 += 1 }
                }
            },
        )
        return try .init(
            proxy: proxy,
            address: XCTUnwrap(listener.localAddress),
            client: NIOSSLContext(configuration: identity.trustingConfiguration),
            eventLoop: proxyGroup.next(),
            heartbeat: .init(on: proxyGroup.next()),
            isKnown: isKnown,
            storage: storage,
            log: log,
            stores: stores,
            timeouts: timeouts,
        )
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0 ..< 1_000 where try !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try condition())
    }
}

/// The directory of the files on a disk that can stop answering. Every access looks it up first.
private final class BlockedDirectory: Sendable {
    let directory: URL
    private let condition = NSCondition()
    /// Only accessed while `condition` is locked.
    private nonisolated(unsafe) var state = (isBlocked: false, waiting: 0)

    init(_ directory: URL) {
        self.directory = directory
    }

    var isBlocked: Bool {
        get { condition.withLock { state.isBlocked } }
        set {
            condition.withLock {
                state.isBlocked = newValue
                condition.broadcast()
            }
        }
    }

    var waiting: Int { condition.withLock { state.waiting } }

    @Sendable
    func find() -> URL? {
        condition.withLock {
            state.waiting += 1
            defer { state.waiting -= 1 }
            // Ends by itself, so that a regression fails the test instead of hanging it.
            let deadline = Date(timeIntervalSinceNow: 15)
            while state.isBlocked, condition.wait(until: deadline) {}
            return directory
        }
    }
}

/// Answers every request but the ones for `/fail`.
private final class Upstream: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !String(buffer: unwrapInboundIn(data)).contains("/fail") else {
            context.close(promise: nil)
            return
        }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "HTTP/1.1 204 No Content\r\n\r\n")), promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}
