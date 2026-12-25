//
//  ConnectHandlerTests.swift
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
import XCTest

public final class ConnectHandlerTests: XCTestCase {
    func testUpstreamFailuresMapToGatewayStatuses() {
        for error: Error in [ChannelError.connectTimeout(.seconds(10)), IOError(errnoCode: ETIMEDOUT, reason: "connect")] {
            XCTAssertEqual(ConnectHandler.status(forUpstreamFailure: error), .gatewayTimeout)
        }
        for error: Error in [IOError(errnoCode: ECONNREFUSED, reason: "connect"), ChannelError.ioOnClosedChannel, CancellationError()] {
            XCTAssertEqual(ConnectHandler.status(forUpstreamFailure: error), .badGateway)
        }
    }

    func testUpstreamConnectionsRequireTLS12ByDefault() {
        XCTAssertEqual(HTTPProxyUpstream().tlsConfiguration.minimumTLSVersion, .tlsv12)
    }

    func testClientReceivesTheMappedStatus() async throws {
        let timedOut = HTTPProxyUpstream(address: { _, _ in throw ChannelError.connectTimeout(.seconds(1)) })
        let refused = try await HTTPProxyUpstream(address: Self.closedPort())
        let failures = FailureObserver()
        let timeoutReply = try await reply(upstream: timedOut, observer: failures)
        XCTAssertTrue(timeoutReply.hasPrefix("HTTP/1.1 504 Gateway Timeout\r\n"), timeoutReply)
        XCTAssertEqual(failures.all, ["example.com upstream_504"])
        let refusedReply = try await reply(upstream: refused, observer: failures)
        XCTAssertTrue(refusedReply.hasPrefix("HTTP/1.1 502 Bad Gateway\r\n"), refusedReply)
        XCTAssertEqual(failures.all, ["example.com upstream_504", "example.com upstream_502"])
    }

    /// Pins the call the packet tunnel makes. Without options it stops before opening the history or a port.
    func testTunnelTakesATrailingDiagnosticCallback() async {
        do {
            try await MITM.startTunnel(options: nil, pluginProcessor: nil) { diagnostic in
                XCTFail("Unexpected \(diagnostic.kind)")
            }
            XCTFail("A tunnel without options must not start")
        } catch {
            XCTAssertTrue(error is CaptureAuthorization.Failure || error is LocalProxyChannels.Failure)
        }
    }

    /// The address of a loopback port nobody listens on any more.
    private static func closedPort() async throws -> @Sendable (String, Int) throws -> SocketAddress {
        let listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).bind(host: "127.0.0.1", port: 0).get()
        let address = try XCTUnwrap(listener.localAddress)
        try await listener.close().get()
        return { _, _ in address }
    }

    /// Everything the proxy sends back for one CONNECT until it closes the connection.
    private func reply(upstream: HTTPProxyUpstream, observer: FailureObserver) async throws -> String {
        let group = MultiThreadedEventLoopGroup.singleton
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                        HTTPResponseEncoder(),
                        ConnectHandler(allowedHosts: ["example.com"], isConsentGranted: { true }, upstream: upstream, observer: observer),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let received = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReplyCollector(received: received))
                }
            }
            .connect(to: XCTUnwrap(server.localAddress)).get()
        try await client.writeAndFlush(ByteBuffer(string: "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")).get()
        let reply = try await received.futureResult.get()
        try await server.close().get()
        return reply
    }
}

private final class FailureObserver: HTTPExchangeObserving, Sendable {
    private let failures = OSAllocatedUnfairLock(initialState: [String]())

    var all: [String] { failures.withLock { $0 } }

    func exchangeFailed(host: String, reason: String) {
        failures.withLock { $0.append("\(host) \(reason)") }
    }

    func requestHead(_: HTTPRequestHead) {}
    func requestBody(_: ByteBuffer) {}
    func responseHead(_: HTTPResponseHead) {}
    func responseBody(_: ByteBuffer) {}
    func responseEnd() {}
}

private final class ReplyCollector: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let received: EventLoopPromise<String>
    private var text = ""

    init(received: EventLoopPromise<String>) {
        self.received = received
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        text += String(buffer: unwrapInboundIn(data))
    }

    func channelInactive(context _: ChannelHandlerContext) {
        received.succeed(text)
    }
}
