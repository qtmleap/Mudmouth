//
//  TLSHandshakeMonitor.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import MudmouthHTTPHooks
import NIOCore
import NIOTLS

/// Reports a TLS handshake that failed, at most once per connection. No exchange exists at that point, or its request
/// was never sent, so nothing else would explain the failure. Must directly follow the TLS handler: that is the only
/// place that sees its errors before the connection is torn down.
final class TLSHandshakeMonitor: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    enum Peer {
        case client
        case upstream
    }

    init(peer: Peer, authority: HTTPHookAuthority, observer: (any HTTPExchangeObserving)?) {
        self.peer = peer
        self.authority = authority
        self.observer = observer
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted? = event as? TLSUserEvent {
            isCompleted = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// Every error before the completion ends the handshake: besides `NIOSSLError.handshakeFailed` also a certificate of
    /// another host or a reset connection.
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        report()
        context.fireErrorCaught(error)
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        // A handshake that is cut off from this side, for example because the other peer is gone, did not fail.
        if mode == .all {
            isClosing = true
        }
        context.close(mode: mode, promise: promise)
    }

    private let peer: Peer
    private let authority: HTTPHookAuthority
    private let observer: (any HTTPExchangeObserving)?
    private var isCompleted = false
    private var isClosing = false

    private func report() {
        guard !isCompleted, !isClosing, !authority.isFailureReported, let host = authority.host else { return }
        // A client that only opened the tunnel and closed it again never saw the certificate.
        guard peer == .upstream || authority.hasClientData else { return }
        authority.failureReported()
        let reason: HTTPExchangeFailureReason = peer == .client ? .tlsClientRejected : .tlsUpstreamFailed
        observer?.exchangeFailed(host: host, reason: reason.rawValue)
    }
}
