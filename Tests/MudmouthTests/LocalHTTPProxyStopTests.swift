//
//  LocalHTTPProxyStopTests.swift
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
import NIOSSL
import os
import XCTest

/// Uses a real connection, because only an established TLS session makes the proxy wait for its client.
public final class LocalHTTPProxyStopTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup.singleton

    func testStopDoesNotWaitForAClientThatNeverAnswersTheCloseNotify() async throws {
        let identity = try TLSHandshakeFailureTests.Identity()
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: identity.serverContext),
                        NoContentResponder(),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let address = try XCTUnwrap(server.localAddress)
        let proxy = LocalHTTPProxy(group: group) { true }
        let listener = try await proxy.start(
            port: 0, allowedHosts: ["example.com"], serverContext: identity.serverContext,
            upstream: .init(address: { _, _ in address }, tlsConfiguration: identity.trustingConfiguration),
        )
        let context = try NIOSSLContext(configuration: identity.trustingConfiguration)
        let reply = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(SuspendingClient(context: context, reply: reply))
                }
            }
            .connect(to: XCTUnwrap(listener.localAddress)).get()
        // Fails the test instead of hanging when no response arrives.
        let deadline = client.eventLoop.scheduleTask(in: .seconds(5)) { client.close(promise: nil) }
        // The answered request proves that both handshakes completed. The connection is idle from here on.
        let text = try await reply.futureResult.get()
        deadline.cancel()
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 204"), text)
        XCTAssertTrue(client.isActive)

        let elapsed = await ContinuousClock().measure { await proxy.stop() }
        print("proxy.stop() took \(elapsed)")
        XCTAssertLessThan(elapsed, .seconds(1))

        // Closed for real instead of only being forgotten by the proxy.
        try await client.closeFuture.get()
        try await server.close().get()
    }

    /// The callback survives its connection, whose channels are gone by the time of the stop.
    func testStopCancelsAResponseLeaveThatOutlivedItsConnection() async throws {
        let identity = try TLSHandshakeFailureTests.Identity()
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: identity.serverContext),
                        ClosingResponder(),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let address = try XCTUnwrap(server.localAddress)
        let processor = SlowLeaveProcessor()
        let proxy = LocalHTTPProxy(group: group) { true }
        let listener = try await proxy.start(
            port: 0, allowedHosts: ["example.com"], serverContext: identity.serverContext, processor: processor,
            upstream: .init(address: { _, _ in address }, tlsConfiguration: identity.trustingConfiguration),
        )
        let context = try NIOSSLContext(configuration: identity.trustingConfiguration)
        let reply = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(SuspendingClient(context: context, reply: reply, isSuspending: false))
                }
            }
            .connect(to: XCTUnwrap(listener.localAddress)).get()
        let deadline = client.eventLoop.scheduleTask(in: .seconds(5)) { client.close(promise: nil) }
        let text = try await reply.futureResult.get()
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200"), text)
        try await client.closeFuture.get()
        deadline.cancel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(processor.events.withLock { $0 }, ["started"], "the close must not cancel it")

        await proxy.stop()
        for _ in 0 ..< 200 where processor.events.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(processor.events.withLock { $0 }, ["started", "cancelled"])
        try await server.close().get()
    }
}

/// Its `response.onLeave` only returns once it is cancelled.
private final class SlowLeaveProcessor: HTTPPluginProcessing {
    let events = OSAllocatedUnfairLock(initialState: [String]())

    func matches(_: HTTPPluginRequest) -> Bool {
        true
    }

    func isAuthorized() async -> Bool {
        true
    }

    func process(_ phase: HTTPPluginPhase, request _: HTTPPluginRequest, response _: HTTPPluginResponse?) async throws -> Data? {
        guard phase == .responseLeave else { return nil }
        events.withLock { $0.append("started") }
        do {
            try await Task.sleep(for: .seconds(30))
        } catch {
            events.withLock { $0.append("cancelled") }
        }
        return nil
    }
}

/// Answers with JSON, then closes the connection as announced.
private final class ClosingResponder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        let text = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text))).whenComplete { _ in channel.close(promise: nil) }
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

/// Answers every request, but leaves the connection open.
private final class NoContentResponder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "HTTP/1.1 204 No Content\r\n\r\n")), promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

/// Sends one request through the tunnel, then ignores every byte like a suspended app once it was answered.
private final class SuspendingClient: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let context: NIOSSLContext
    private let reply: EventLoopPromise<String>
    private let isSuspending: Bool
    private var isEstablished = false

    init(context: NIOSSLContext, reply: EventLoopPromise<String>, isSuspending: Bool = true) {
        self.isSuspending = isSuspending
        self.context = context
        self.reply = reply
    }

    func channelActive(context: ChannelHandlerContext) {
        send("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n", context: context)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let pipeline = context.pipeline.syncOperations
        do {
            if isEstablished {
                // In front of TLS, which would answer the close_notify on its own.
                if isSuspending {
                    try pipeline.addHandler(DiscardHandler(), position: .first)
                }
                reply.succeed(String(buffer: unwrapInboundIn(data)))
            } else {
                isEstablished = true
                try pipeline.addHandler(NIOSSLClientHandler(context: self.context, serverHostname: "example.com"), position: .before(self))
                send("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", context: context)
            }
        } catch {
            context.fireErrorCaught(error)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context _: ChannelHandlerContext) {
        reply.fail(ChannelError.ioOnClosedChannel)
    }

    private func send(_ text: String, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
    }
}

private final class DiscardHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    func channelRead(context _: ChannelHandlerContext, data _: NIOAny) {}
}
