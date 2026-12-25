//
//  HeadResponseFramingTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import XCTest

/// Reads the bytes a client receives through the whole proxy, because only its own pipeline decides how they are framed.
public final class HeadResponseFramingTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup.singleton

    func testAChunkedHeadResponseLeavesTheConnectionUsable() async throws {
        try await assertHeadThenGet(headResponse: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n")
    }

    func testAnUnframedHeadResponseLeavesTheConnectionUsable() async throws {
        try await assertHeadThenGet(headResponse: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n")
    }

    private func assertHeadThenGet(headResponse: String) async throws {
        let getResponse = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond"
        let identity = try TLSHandshakeFailureTests.Identity()
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: identity.serverContext),
                        ByteToMessageHandler(HTTPRequestDecoder()),
                        RawResponder(responses: [headResponse, getResponse]),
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
        let received = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(HeadThenGetClient(context: context, received: received))
                }
            }
            .connect(to: XCTUnwrap(listener.localAddress)).get()
        // Fails the test instead of hanging when the connection is never closed.
        let deadline = client.eventLoop.scheduleTask(in: .seconds(5)) { client.close(promise: nil) }
        let reply = try await received.futureResult.get()
        deadline.cancel()
        await proxy.stop()
        try await server.close().get()
        // All of the bytes: the header may announce how a GET would be framed, but no chunk follows it.
        XCTAssertEqual(reply, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\ntransfer-encoding: chunked\r\n\r\n" + getResponse)
    }
}

/// Answers each request with the exact bytes given, and closes the connection after the last one.
private final class RawResponder: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = ByteBuffer

    private var responses: [String]

    init(responses: [String]) {
        self.responses = responses
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data), !responses.isEmpty else { return }
        let channel = context.channel
        let written = context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: responses.removeFirst())))
        if responses.isEmpty {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }
}

/// Opens the tunnel, then sends a HEAD through it and a GET over the same connection once the HEAD was answered.
private final class HeadThenGetClient: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let context: NIOSSLContext
    private let received: EventLoopPromise<String>
    private var requests = ["HEAD", "GET"].map { "\($0) / HTTP/1.1\r\nHost: example.com\r\n\r\n" }
    private var isEstablished = false
    private var text = ""

    init(context: NIOSSLContext, received: EventLoopPromise<String>) {
        self.context = context
        self.received = received
    }

    func channelActive(context: ChannelHandlerContext) {
        send("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n", context: context)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if isEstablished {
            text += String(buffer: unwrapInboundIn(data))
            guard text.hasSuffix("\r\n\r\n") else { return }
        } else {
            isEstablished = true
            do {
                let handler = try NIOSSLClientHandler(context: self.context, serverHostname: "example.com")
                try context.pipeline.syncOperations.addHandler(handler, position: .before(self))
            } catch {
                context.fireErrorCaught(error)
            }
        }
        if !requests.isEmpty {
            send(requests.removeFirst(), context: context)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context _: ChannelHandlerContext) {
        received.succeed(text)
    }

    private func send(_ text: String, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
    }
}
