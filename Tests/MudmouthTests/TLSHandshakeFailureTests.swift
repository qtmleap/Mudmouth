//
//  TLSHandshakeFailureTests.swift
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
import SwiftData
import X509
import XCTest

/// Runs real handshakes through the whole proxy, because the position in the pipeline decides which errors are seen.
public final class TLSHandshakeFailureTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup.singleton

    func testAClientThatDoesNotTrustTheProxyIsReported() async throws {
        let identity = try Identity()
        // Never answers, so the handshake with the server is cut off as well. That is a consequence, not a failure.
        let server = try await makeServer(tls: nil)
        let failures = try await run(server: server, identity: identity, client: .makeClientConfiguration()) { client, failures in
            try? await client.channel.closeFuture.get()
            try await failures.waitForFirst()
        }
        XCTAssertEqual(failures, ["example.com tls_client_rejected"])
    }

    /// Not every client sends an alert: some just hang up or reset the connection once they saw the certificate.
    func testAClientThatHangsUpAfterSeeingTheCertificateIsReported() async throws {
        let identity = try Identity()
        for isReset in [false, true] {
            let server = try await makeServer(tls: nil)
            let failures = try await run(
                server: server, identity: identity, client: identity.trustingConfiguration, hangUp: { HangUp(isReset: isReset) },
            ) { client, failures in
                try? await client.channel.closeFuture.get()
                try await failures.waitForFirst()
                try await server.closed.futureResult.get()
            }
            XCTAssertEqual(failures, ["example.com tls_client_rejected"], "isReset: \(isReset)")
        }
    }

    func testAnUntrustedServerIsReported() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: identity.serverContext)
        let failures = try await run(
            server: server, identity: identity, client: identity.trustingConfiguration, upstream: .makeClientConfiguration(),
        ) { client, failures in
            try? await client.channel.closeFuture.get()
            try await failures.waitForFirst()
        }
        XCTAssertEqual(failures, ["example.com tls_upstream_failed"])
    }

    func testAServerThatClosesDuringTheHandshakeIsReportedInsteadOfTheRequestsItInterrupts() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: nil)
        let failures = try await run(server: server, identity: identity, client: identity.trustingConfiguration) { client, failures in
            // The client already waits for the response of a request that cannot be sent yet.
            try await failures.waitForRequest()
            try await server.accepted.futureResult.get().close().get()
            try? await client.channel.closeFuture.get()
            try await failures.waitForFirst()
        }
        XCTAssertEqual(failures, ["example.com tls_upstream_failed"])
    }

    func testAClientThatLeavesBeforeItsHandshakeIsNotReported() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: nil)
        let failures = try await run(server: server, identity: identity, client: nil) { client, _ in
            _ = try await client.reply.get()
            try await client.channel.close().get()
            // The proxy closes the connection to the server once it noticed.
            try await server.closed.futureResult.get()
        }
        XCTAssertEqual(failures, [])
    }

    /// The client is the one who left, although its exchange also waited for the server.
    func testAClientThatLeavesWithAnUnfinishedRequestIsNotBlamedOnTheServer() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: nil)
        let failures = try await run(server: server, identity: identity, client: identity.trustingConfiguration) { client, failures in
            try await failures.waitForRequest()
            client.channel.close(promise: nil)
            try await failures.waitForFirst()
            try await server.closed.futureResult.get()
        }
        XCTAssertEqual(failures, ["example.com aborted"])
    }

    func testCompletedHandshakesReportNothing() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: identity.serverContext)
        let failures = try await run(server: server, identity: identity, client: identity.trustingConfiguration) { client, _ in
            let reply = try await client.reply.get()
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 204"), reply)
            try await client.channel.close().get()
            try await server.closed.futureResult.get()
        }
        XCTAssertEqual(failures, [])
    }

    /// The recorder is created before the CONNECT arrives, so it must not miss the host that is only known afterwards.
    func testExchangesAreRecordedUnderTheConnectHost() async throws {
        let identity = try Identity()
        let server = try await makeServer(tls: identity.serverContext)
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let stores = try RecordStoreProvider(defaults: XCTUnwrap(UserDefaults(suiteName: suite)), open: { container })
        let options = [ProxyOption(host: "example.com", paths: [], notify: false)]
        _ = try await run(
            server: server, identity: identity, client: identity.trustingConfiguration, requestHost: "other.example.com:443",
            observerFactory: { ProxyRecorder(options: options, connectHost: $0.host, stores: stores) { true } },
        ) { client, _ in
            _ = try await client.reply.get()
        }
        var recorded: [[String]] = []
        for _ in 0 ..< 200 where recorded.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            recorded = try await MainActor.run {
                try container.mainContext.fetch(FetchDescriptor<Record>()).map { [$0.request.host] + $0.request.orderedHeaders.map(\.value) }
            }
        }
        XCTAssertEqual(recorded, [["example.com", "other.example.com:443"]])
    }

    // MARK: - Helpers

    struct Identity {
        let serverContext: NIOSSLContext
        let trustingConfiguration: TLSConfiguration

        init() throws {
            let authorityKey: Certificate.PrivateKey = .default
            let authority = try Certificate(authorityKey, permittedDNSDomains: ["example.com"])
            let key: Certificate.PrivateKey = .default
            let leaf = try Certificate(publicKey: key.publicKey, issuerPrivateKey: authorityKey, issuer: authority, hosts: ["example.com"])
            serverContext = KeyPair(certificate: leaf, privateKey: key).context
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.trustRoots = try .certificates([NIOSSLCertificate(bytes: authority.derBytes, format: .der)])
            trustingConfiguration = configuration
        }
    }

    private struct Server {
        let channel: Channel
        let accepted: EventLoopPromise<Channel>
        /// Completes when the only accepted connection is gone.
        let closed: EventLoopPromise<Void>
    }

    private struct Client {
        let channel: Channel
        /// What was received after the tunnel was established, or its confirmation when no TLS is used.
        let reply: EventLoopFuture<String>
    }

    /// With `tls` every request is answered; without it the server never completes a handshake.
    private func makeServer(tls: NIOSSLContext?) async throws -> Server {
        let accepted = group.next().makePromise(of: Channel.self)
        let closed = group.next().makePromise(of: Void.self)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                accepted.succeed(channel)
                channel.closeFuture.cascade(to: closed)
                return channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
                    }
                    try channel.pipeline.syncOperations.addHandler(Responder(isSilent: tls == nil))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return .init(channel: channel, accepted: accepted, closed: closed)
    }

    /// Returns every failure reported until the proxy was stopped and all of its connections were closed.
    private func run(
        server: Server, identity: Identity, client configuration: TLSConfiguration?, upstream: TLSConfiguration? = nil,
        hangUp: (@Sendable () -> HangUp)? = nil,
        requestHost: String = "example.com",
        observerFactory: ((HTTPHookAuthority) -> any HTTPExchangeObserving)? = nil,
        body: (Client, FailureProbe) async throws -> Void,
    ) async throws -> [String] {
        let failures = FailureProbe()
        let proxy = LocalHTTPProxy(group: group) { true }
        let address = try XCTUnwrap(server.channel.localAddress)
        let listener = try await proxy.start(
            port: 0, allowedHosts: ["example.com"], serverContext: identity.serverContext, observerFactory: observerFactory ?? { _ in failures },
            upstream: .init(address: { _, _ in address }, tlsConfiguration: upstream ?? identity.trustingConfiguration),
        )
        let context = try configuration.map { try NIOSSLContext(configuration: $0) }
        let reply = group.next().makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(TunnelClient(context: context, hangUp: hangUp?(), requestHost: requestHost, reply: reply))
                }
            }
            .connect(to: XCTUnwrap(listener.localAddress)).get()
        try await body(.init(channel: channel, reply: reply.futureResult), failures)
        await proxy.stop()
        try? await channel.close().get()
        try await server.channel.close().get()
        return failures.all
    }
}

private final class FailureProbe: HTTPExchangeObserving, Sendable {
    private let failures = OSAllocatedUnfairLock(initialState: [String]())

    private let requests = OSAllocatedUnfairLock(initialState: 0)

    var all: [String] { failures.withLock { $0 } }

    func waitForFirst() async throws {
        for _ in 0 ..< 300 where all.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func waitForRequest() async throws {
        for _ in 0 ..< 300 where requests.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(requests.withLock { $0 }, 1)
    }

    func exchangeFailed(host: String, reason: String) {
        failures.withLock { $0.append("\(host) \(reason)") }
    }

    func requestHead(_: HTTPRequestHead) {
        requests.withLock { $0 += 1 }
    }

    func requestBody(_: ByteBuffer) {}
    func responseHead(_: HTTPResponseHead) {}
    func responseBody(_: ByteBuffer) {}
    func responseEnd() {}
}

final class Responder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let isSilent: Bool

    init(isSilent: Bool) {
        self.isSilent = isSilent
    }

    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        if !isSilent {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "HTTP/1.1 204 No Content\r\n\r\n")), promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

/// Closes the connection, below TLS and so without an alert, as soon as the proxy answered the handshake.
final class HangUp: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let isReset: Bool

    init(isReset: Bool) {
        self.isReset = isReset
    }

    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        if isReset {
            _ = (context.channel as? SocketOptionProvider)?.setSoLinger(linger(l_onoff: 1, l_linger: 0))
        }
        context.close(promise: nil)
    }
}

/// Opens the tunnel, then starts TLS and sends one request through it as soon as its own handshake completed.
final class TunnelClient: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let context: NIOSSLContext?
    private let hangUp: HangUp?
    private let request: String
    private let reply: EventLoopPromise<String>
    private var isEstablished = false

    /// - Parameter request: What to send instead of a `GET` for `requestHost`.
    init(
        context: NIOSSLContext?, hangUp: HangUp? = nil, requestHost: String = "example.com", request: String? = nil, reply: EventLoopPromise<String>,
    ) {
        self.context = context
        self.hangUp = hangUp
        self.request = request ?? "GET / HTTP/1.1\r\nHost: \(requestHost)\r\n\r\n"
        self.reply = reply
    }

    func channelActive(context: ChannelHandlerContext) {
        let connect = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: connect)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let text = String(buffer: unwrapInboundIn(data))
        guard !isEstablished, let tls = self.context else {
            reply.succeed(text)
            return
        }
        isEstablished = true
        do {
            let handler = try NIOSSLClientHandler(context: tls, serverHostname: "example.com")
            try context.pipeline.syncOperations.addHandler(handler, position: .before(self))
            if let hangUp {
                try context.pipeline.syncOperations.addHandler(hangUp, position: .first)
            }
        } catch {
            context.fireErrorCaught(error)
        }
        // The server handler of the proxy only completes with this request, while the upstream handshake may still fail.
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: request)), promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context _: ChannelHandlerContext) {
        reply.fail(ChannelError.ioOnClosedChannel)
    }
}
