//
//  MITMRunHandleTests.swift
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
import XCTest

/// A stop may arrive at any point of a start. Whichever it is, nothing of that run survives and the next one is unaffected.
public final class MITMRunHandleTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup.singleton

    // MARK: - Before the run

    func testARunCancelledBeforeItsStartNeverBinds() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let hasBound = TestFlag(false)
        let proxy = LocalHTTPProxy(group: group, isConsentGranted: { true }, didBind: { hasBound.isOn = true })
        let handle = MITM.makeRunHandle()
        XCTAssertFalse(handle.isCancelled)
        handle.cancel()
        XCTAssertTrue(handle.isCancelled)
        // Nothing to wait for.
        await handle.stop()

        await assertCancelled { try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle) }
        XCTAssertFalse(hasBound.isOn)
        XCTAssertFalse(handle.isAttached)
        try await assertNewRunWorks(proxy, port: port, context: context, after: handle)
    }

    /// The public start checks the handle as well, before it reads any option or opens the history.
    func testTheTunnelRejectsACancelledHandle() async {
        let version = CaptureAuthorization.defaults.object(forKey: CaptureAuthorization.key)
        CaptureAuthorization.grant()
        defer { CaptureAuthorization.defaults.set(version, forKey: CaptureAuthorization.key) }
        let handle = MITM.makeRunHandle()
        await handle.stop()
        await assertCancelled { try await MITM.startTunnel(runHandle: handle) }

        // An unused one gets as far as the missing options.
        do {
            try await MITM.startTunnel(options: nil, pluginProcessor: nil, runHandle: MITM.makeRunHandle()) { _ in }
            XCTFail("A tunnel without options must not start")
        } catch {
            XCTAssertEqual(error as? LocalProxyChannels.Failure, .invalidOptions)
        }
    }

    func testAHandleBelongsToOneStart() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let proxy = LocalHTTPProxy(group: group) { true }
        let handle = MITMRunHandle()
        _ = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle)
        await proxy.stop()
        do {
            _ = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle)
            XCTFail("The handle was used before")
        } catch {
            XCTAssertEqual(error as? LocalProxyChannels.Failure, .alreadyRunning)
        }
        // The refused start does not occupy the proxy.
        try await assertNewRunWorks(proxy, port: port, context: context, after: handle)
    }

    // MARK: - During the bind

    /// The replacement even begins while the bind of the cancelled run is still pending.
    func testARunCancelledDuringItsBindLeavesNoListener() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let loop = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let binds = OSAllocatedUnfairLock(initialState: 0)
        let proxy = LocalHTTPProxy(group: loop, isConsentGranted: { true }, didBind: { binds.withLock { $0 += 1 } })
        let (isHanging, mayContinue) = (TestFlag(false), DispatchSemaphore(value: 0))
        // The bind is queued behind this.
        loop.next().execute {
            isHanging.isOn = true
            mayContinue.wait()
        }
        try await wait { isHanging.isOn }

        let (old, new) = (MITMRunHandle(), MITMRunHandle())
        let first = Task { try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: old) }
        try await wait { old.isAttached }
        old.cancel()
        let second = Task { try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: new) }
        try await wait { new.isAttached }
        old.cancel()
        mayContinue.signal()

        await assertCancelled { try await first.value }
        let listener = try await second.value
        XCTAssertEqual(binds.withLock { $0 }, 1, "only the second run may bind")
        XCTAssertTrue(listener.isActive)
        try await assertForbidden(at: listener)
        await new.stop()
        XCTAssertFalse(listener.isActive)
        try await loop.shutdownGracefully()
    }

    // MARK: - After the bind

    func testARunCancelledRightAfterItsBindClosesTheListenerAndItsConnections() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let (hasBound, mayContinue) = (TestFlag(false), TestFlag(false))
        let proxy = LocalHTTPProxy(group: group, isConsentGranted: { true }, didBind: {
            // Only the first run is held.
            guard !hasBound.isOn else { return }
            hasBound.isOn = true
            while !mayContinue.isOn {
                try? await Task.sleep(for: .milliseconds(2))
            }
        })
        let handle = MITMRunHandle()
        let start = Task { try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle) }
        try await wait { hasBound.isOn }
        // The port accepts connections before the start returns.
        let early = try await connect(to: port)
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: port)

        await handle.stop()
        try await early.channel.closeFuture.get()
        // The start is still suspended, yet its listener is gone and the port is free for the next run.
        await assertRefused(address)
        let listener = try await proxy.start(port: port, allowedHosts: [], serverContext: context)
        mayContinue.isOn = true
        await assertCancelled { try await start.value }
        XCTAssertTrue(listener.isActive, "the failed start must not take down its successor")
        try await assertForbidden(at: listener)
        await proxy.stop()
    }

    /// The caller has the listener, but has not attached a shutdown of its own yet.
    func testARunCancelledRightAfterItsStartIsTakenDown() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let proxy = LocalHTTPProxy(group: group) { true }
        let handle = MITMRunHandle()
        let listener = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle)
        let client = try await connect(to: port)
        handle.cancel()
        try await client.channel.closeFuture.get()
        await handle.stop()
        XCTAssertFalse(listener.isActive)
        try await assertNewRunWorks(proxy, port: port, context: context, after: handle)
    }

    /// `MITM.stopTunnel()` also waits for a run that its handle is ending.
    func testAnOrdinaryStopWaitsForACancelledRun() async throws {
        let context = try serverContext()
        let (isClosing, mayFinish, isStopped) = (TestFlag(false), TestFlag(false), TestFlag(false))
        let proxy = LocalHTTPProxy(group: group, isConsentGranted: { true }, didRequestClose: {
            isClosing.isOn = true
            while !mayFinish.isOn {
                try? await Task.sleep(for: .milliseconds(2))
            }
        })
        let handle = MITMRunHandle()
        _ = try await proxy.start(port: 0, allowedHosts: [], serverContext: context, runHandle: handle)
        handle.cancel()
        try await wait { isClosing.isOn }
        let stop = Task {
            await proxy.stop()
            isStopped.isOn = true
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(isStopped.isOn)
        mayFinish.isOn = true
        await stop.value
    }

    // MARK: - At any time

    func testCancellingAtAnyPointFreesThePort() async throws {
        let (context, port) = try await (serverContext(), freePort())
        let proxy = LocalHTTPProxy(group: group) { true }
        for index in 0 ..< 100 {
            let handle = MITMRunHandle()
            let start = Task { try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle) }
            try await Task.sleep(for: .microseconds(index * 10))
            handle.cancel()
            switch await start.result {
                case let .success(listener):
                    await handle.stop()
                    XCTAssertFalse(listener.isActive, "\(index)")
                case let .failure(error):
                    XCTAssertTrue(error is CancellationError, "\(index): \(error)")
            }
        }
        try await assertNewRunWorks(proxy, port: port, context: context, after: nil)
    }

    // MARK: - Helpers

    /// Starts another run on the same port and proves that `old` cannot reach it any more.
    private func assertNewRunWorks(_ proxy: LocalHTTPProxy, port: Int, context: NIOSSLContext, after old: MITMRunHandle?) async throws {
        let handle = MITMRunHandle()
        let listener = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle)
        old?.cancel()
        await old?.stop()
        XCTAssertTrue(listener.isActive)
        try await assertForbidden(at: listener)
        await handle.stop()
        XCTAssertFalse(listener.isActive)
    }

    /// The proxy answers this on its own, so it proves that the run accepts and serves connections.
    private func assertForbidden(at listener: Channel) async throws {
        let client = try await connect(to: XCTUnwrap(listener.localAddress?.port))
        try await client.channel.writeAndFlush(ByteBuffer(string: "CONNECT other.test:443 HTTP/1.1\r\nHost: other.test:443\r\n\r\n")).get()
        let reply = try await client.reply.get()
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    private func assertRefused(_ address: SocketAddress) async {
        do {
            let channel = try await ClientBootstrap(group: group).connect(to: address).get()
            try? await channel.close().get()
            XCTFail("The port is still open")
        } catch {}
    }

    private func assertCancelled(_ operation: () async throws -> some Any) async {
        do {
            _ = try await operation()
            XCTFail("The start must not succeed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    private func connect(to port: Int) async throws -> (channel: Channel, reply: EventLoopFuture<String>) {
        let reply = group.next().makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReplyReader(reply: reply))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()
        // Fails the test instead of hanging it.
        let deadline = channel.eventLoop.scheduleTask(in: .seconds(5)) {
            XCTFail("The connection was not closed")
            channel.close(promise: nil)
        }
        channel.closeFuture.whenComplete { _ in deadline.cancel() }
        return (channel, reply.futureResult)
    }

    private func serverContext() throws -> NIOSSLContext {
        try TLSHandshakeFailureTests.Identity().serverContext
    }

    private func freePort() async throws -> Int {
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(listener.localAddress?.port)
        try await listener.close().get()
        return port
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 1000 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }
}

/// Everything received until the connection closes.
private final class ReplyReader: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let reply: EventLoopPromise<String>
    private var text = ""

    init(reply: EventLoopPromise<String>) {
        self.reply = reply
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        text += String(buffer: unwrapInboundIn(data))
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context _: ChannelHandlerContext) {
        reply.succeed(text)
    }
}
