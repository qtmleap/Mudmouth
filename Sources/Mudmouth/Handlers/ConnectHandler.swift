//
//  ConnectHandler.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import OSLog
import SwiftyLogger

/// Where CONNECT upstream sockets go. `address` overrides ONLY the socket destination; TLS always
/// authenticates the CONNECT host.
struct HTTPProxyUpstream: Sendable {
    init(
        address: (@Sendable (String, Int) throws -> SocketAddress)? = nil,
        tlsConfiguration: TLSConfiguration = defaultTLSConfiguration,
    ) {
        self.address = address
        self.tlsConfiguration = tlsConfiguration
    }

    /// NIOSSL would still negotiate TLS 1.0 and 1.1 by default.
    static let defaultTLSConfiguration: TLSConfiguration = {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = .tlsv12
        return configuration
    }()

    let address: (@Sendable (String, Int) throws -> SocketAddress)?
    let tlsConfiguration: TLSConfiguration
}

final class ConnectHandler: ChannelInboundHandler {
    // MARK: Internal

    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    init(
        allowedHosts: Set<String>,
        authority: HTTPHookAuthority = HTTPHookAuthority(),
        isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
        upstream: HTTPProxyUpstream = HTTPProxyUpstream(),
        observer: (any HTTPExchangeObserving)? = nil,
    ) {
        self.allowedHosts = allowedHosts
        self.authority = authority
        self.isConsentGranted = isConsentGranted
        upstreamConfiguration = upstream
        self.observer = observer
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard isConsentGranted() else {
            abort(context: context)
            return
        }
        switch state {
            case .idle:
                idle(context: context, data: data)
            case .awaitingEnd:
                awaitingEnd(context: context, data: data)
            case .connecting:
                // Pipelined HTTP or raw bytes after decoder removal: never unwrap or forward.
                abort(context: context)
            case .established:
                authority.clientDataReceived()
                // Forward data to the next channel.
                context.fireChannelRead(data)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // First, because closing the upstream closes this side too, and the reason of the failure would be lost.
        context.fireChannelInactive()
        upstream?.close(promise: nil)
        upstream = nil
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if case .established = state {
            // A connection reset by the client may be how it rejects the certificate.
            context.fireErrorCaught(error)
        }
        abort(context: context)
    }

    // MARK: Private

    private enum State {
        case idle
        case awaitingEnd
        case connecting
        case established
    }

    private let allowedHosts: Set<String>
    private let authority: HTTPHookAuthority
    private let isConsentGranted: @Sendable () -> Bool
    private let upstreamConfiguration: HTTPProxyUpstream
    private let observer: (any HTTPExchangeObserving)?
    private var upstream: Channel?
    private var state: State = .idle
    private var host: String?
    private var port: Int?

    private func abort(context: ChannelHandlerContext) {
        upstream?.close(promise: nil)
        upstream = nil
        context.close(promise: nil)
    }

    private func respondAndClose(context: ChannelHandlerContext, status: HTTPResponseStatus) {
        let head = HTTPResponseHead(
            version: .http1_1, status: status,
            headers: HTTPHeaders([("Content-Length", "0"), ("Connection", "close")]),
        )
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }

    private func awaitingEnd(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        guard let host, let port else {
            abort(context: context)
            return
        }
        // Must precede decoder removal: bytes released by the removal are raw, not HTTP parts.
        state = .connecting
        context.pipeline.context(handlerType: ByteToMessageHandler<HTTPRequestDecoder>.self).whenComplete { result in
            guard case let .success(decoder) = result, context.channel.isActive, self.isConsentGranted() else {
                self.abort(context: context)
                return
            }
            context.pipeline.removeHandler(context: decoder, promise: nil)
            self.connectUpstream(context: context, host: host, port: port)
        }
    }

    private func connectUpstream(context: ChannelHandlerContext, host: String, port: Int) {
        let configuration = upstreamConfiguration
        let bootstrap = ClientBootstrap(group: context.eventLoop)
            .channelInitializer { channel in
                self.upstream = channel
                guard context.channel.isActive, self.isConsentGranted() else { return channel.close() }
                do {
                    let sslContext = try NIOSSLContext(configuration: configuration.tlsConfiguration)
                    let tls = try NIOSSLClientHandler(context: sslContext, serverHostname: host)
                    let monitor = TLSHandshakeMonitor(peer: .upstream, authority: self.authority, observer: self.observer)
                    return channel.pipeline.addHandler(tls)
                        .flatMap { channel.pipeline.addHandler(monitor) }
                        .flatMap { channel.pipeline.addHandler(HTTPRequestEncoder()) }
                        .flatMap {
                            channel.pipeline.addHandler(
                                ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes, informationalResponseStrategy: .forward)),
                            )
                        }
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        let connected: EventLoopFuture<Channel>
        do {
            if let address = configuration.address {
                connected = try bootstrap.connect(to: address(host, port))
            } else {
                connected = bootstrap.connect(host: host, port: port)
            }
        } catch {
            connectFailed(context: context, error: error)
            return
        }
        connected.whenComplete { result in
            switch result {
                case let .success(client):
                    self.upstreamConnected(context: context, client: client)
                case let .failure(failure):
                    self.connectFailed(context: context, error: failure)
            }
        }
    }

    private func connectFailed(context: ChannelHandlerContext, error: Error) {
        let status = Self.status(forUpstreamFailure: error)
        // SwiftyLogger ends up in NSLog and a log file, and NIO's errors may name the host: log the outcome only.
        SwiftyLogger.error("Interceptor: Upstream connection failed with status \(status.code)")
        upstream?.close(promise: nil)
        upstream = nil
        guard context.channel.isActive, isConsentGranted() else {
            abort(context: context)
            return
        }
        if let host {
            let reason: HTTPExchangeFailureReason = status == .gatewayTimeout ? .gatewayTimeout : .badGateway
            observer?.exchangeFailed(host: host, reason: reason.rawValue)
        }
        // The response encoder is still installed; close once the error response is flushed.
        respondAndClose(context: context, status: status)
    }

    private func upstreamConnected(context: ChannelHandlerContext, client: Channel) {
        guard context.channel.isActive, isConsentGranted() else {
            client.close(promise: nil)
            abort(context: context)
            return
        }
        // Send 200 to downstream.
        let head = HTTPResponseHead(
            version: .init(major: 1, minor: 1), status: .ok, headers: HTTPHeaders([("Content-Length", "0")]),
        )
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenFailure { _ in
            client.close(promise: nil)
            self.abort(context: context)
        }
        context.pipeline.context(handlerType: HTTPResponseEncoder.self).whenComplete { lookup in
            guard case let .success(encoder) = lookup, context.channel.isActive, self.isConsentGranted() else {
                client.close(promise: nil)
                self.abort(context: context)
                return
            }
            context.pipeline.removeHandler(context: encoder, promise: nil)
            let (localGlue, remoteGlue) = GlueHandler.matchedPair()
            context.pipeline.addHandler(localGlue)
                .and(client.pipeline.addHandler(remoteGlue))
                .whenComplete { result in
                    switch result {
                        case .success:
                            guard context.channel.isActive, self.isConsentGranted() else {
                                client.close(promise: nil)
                                self.abort(context: context)
                                return
                            }
                            self.state = .established
                        case let .failure(failure):
                            SwiftyLogger.error(failure)
                            client.close(promise: nil)
                            self.abort(context: context)
                    }
                }
        }
    }

    private func idle(context: ChannelHandlerContext, data: NIOAny) {
        guard case let .head(head) = unwrapInboundIn(data) else { return }
        guard head.method == .CONNECT else {
            respondAndClose(context: context, status: .methodNotAllowed)
            return
        }
        let components = head.uri.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2,
              let requestedPort = Int(components[1]), requestedPort == 443,
              allowedHosts.contains(String(components[0]).lowercased())
        else {
            respondAndClose(context: context, status: .forbidden)
            return
        }
        host = String(components[0]).lowercased()
        port = requestedPort
        // The validated CONNECT authority is the only host hooks may match on; the decrypted Host header is untrusted.
        authority.establish(host: String(components[0]))
        state = .awaitingEnd
    }
}

extension ConnectHandler {
    /// `504` when every attempt to reach the upstream timed out, `502` for any other failure.
    static func status(forUpstreamFailure error: Error) -> HTTPResponseStatus {
        isTimeout(error) ? .gatewayTimeout : .badGateway
    }

    private static func isTimeout(_ error: Error) -> Bool {
        switch error {
            case ChannelError.connectTimeout:
                true
            case let error as IOError:
                error.errnoCode == ETIMEDOUT
            case let error as NIOConnectionError:
                !error.connectionErrors.isEmpty && error.connectionErrors.allSatisfy { isTimeout($0.error) }
            default:
                false
        }
    }
}
