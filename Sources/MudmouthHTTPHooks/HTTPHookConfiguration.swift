//
//  HTTPHookConfiguration.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import NIOCore
import NIOHTTP1

/// Receives the messages that were actually forwarded, in forwarding order.
/// Confined to the connection's event loop. Interim 1xx responses are never reported.
public protocol HTTPExchangeObserving: AnyObject {
    /// A request head arrived. Called before anything else happens to the request, which may then wait for earlier requests,
    /// for the rest of its body or for a hook, and may never be forwarded. The result is passed to
    /// `requestHead(_:arrival:)` once this same request is forwarded.
    func requestArrived(_ head: HTTPRequestHead) -> (any Sendable)?
    func requestHead(_ head: HTTPRequestHead)
    /// Same moment as `requestHead(_:)`, with what `requestArrived(_:)` returned for this request. Observers that care about
    /// when the request arrived override both; the default drops `arrival`.
    func requestHead(_ head: HTTPRequestHead, arrival: (any Sendable)?)
    func requestBody(_ buffer: ByteBuffer)
    func responseHead(_ head: HTTPResponseHead)
    func responseBody(_ buffer: ByteBuffer)
    /// The final response of the oldest outstanding exchange was fully forwarded.
    func responseEnd()
    /// Same moment as `responseEnd()`, but `written` completes with the local end-write. Observers that persist
    /// "what was actually forwarded" override this; the default reports immediately.
    func responseEnd(written: EventLoopFuture<Void>)
    /// An exchange ended without a complete response, so its connection is closing and nothing else follows for it.
    /// Called once per unfinished exchange, once for a refused `Upgrade` request (which was never passed to
    /// `requestHead(_:)`), or once per connection when a TLS handshake failed. `host` is the
    /// authenticated CONNECT host and `reason` a fixed category (see `HTTPExchangeFailureReason`): neither contains a
    /// path, header, body or error text.
    /// A failed end-write is not reported here but by `written` of `responseEnd(written:)`.
    func exchangeFailed(host: String, reason: String)
}

/// The values of `reason` in `HTTPExchangeObserving.exchangeFailed(host:reason:)`.
public enum HTTPExchangeFailureReason: String, Sendable, CaseIterable {
    /// The client went away, the tunnel stopped, or the proxy closed the connection.
    case aborted
    /// The server closed the connection before its response was complete.
    case upstreamReset = "upstream_reset"
    /// The server could not be reached; the client received a 502.
    case badGateway = "upstream_502"
    /// Connecting to the server timed out; the client received a 504.
    case gatewayTimeout = "upstream_504"
    /// The client gave up the TLS handshake, usually because it does not trust the certificate of the proxy.
    case tlsClientRejected = "tls_client_rejected"
    /// The TLS handshake with the server failed.
    case tlsUpstreamFailed = "tls_upstream_failed"
    /// The client asked for a protocol switch such as WebSocket, which is not supported; it is refused with a 501.
    case unsupportedUpgrade = "unsupported_upgrade"
}

public extension HTTPExchangeObserving {
    func requestArrived(_: HTTPRequestHead) -> (any Sendable)? {
        nil
    }

    func requestHead(_ head: HTTPRequestHead, arrival _: (any Sendable)?) {
        requestHead(head)
    }

    func responseEnd(written _: EventLoopFuture<Void>) {
        responseEnd()
    }

    func exchangeFailed(host _: String, reason _: String) {}
}

/// Bounds for one connection.
public struct HTTPHookLimits: Sendable, Equatable {
    /// Largest original body that is eligible for hooks.
    public var bodyBytes: Int
    /// Buffered + queued + retained bytes per connection.
    public var bufferedBytes: Int
    /// Queued inbound parts per connection while an async phase is in flight.
    public var queuedParts: Int
    /// Exchanges whose final response has not completed. Further requests are forwarded without hooks.
    public var pipelinedExchanges: Int
    /// Hard cap on exchanges awaiting a final response. Beyond it the connection is closed, because the
    /// request/response association can neither be dropped nor grow without bound.
    public var outstandingExchanges: Int
    /// After this an in-flight phase is abandoned and the original message is forwarded.
    public var phaseDeadline: TimeAmount

    public init(
        bodyBytes: Int = 24 * 1024,
        bufferedBytes: Int = 64 * 1024,
        queuedParts: Int = 256,
        pipelinedExchanges: Int = 8,
        phaseDeadline: TimeAmount = .seconds(5),
        outstandingExchanges: Int = 128,
    ) {
        self.outstandingExchanges = outstandingExchanges
        self.bodyBytes = bodyBytes
        self.bufferedBytes = bufferedBytes
        self.queuedParts = queuedParts
        self.pipelinedExchanges = pipelinedExchanges
        self.phaseDeadline = phaseDeadline
    }
}

/// What happened to one hook of a matched exchange. Carries only the authenticated host and a fixed category:
/// never a path, header, body, plugin output or error text.
public struct HTTPHookDiagnostic: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        /// The hook ran and its result (if any) was accepted.
        case executed
        /// The hook threw, or returned something that cannot replace the body.
        case failed
        /// The hook did not finish before the phase deadline; the original message was forwarded.
        case timedOut
        case skippedCompressed
        case skippedBodyTooLarge
        case skippedNonJSON
        /// The connection had no capacity left (pipelining, queue, buffer or concurrent callback limit), or it closed while
        /// too many `response.onLeave` callbacks of closed connections were still running in the process.
        case rejectedBusy
    }

    public let host: String
    public let kind: Kind

    public init(host: String, kind: Kind) {
        self.host = host
        self.kind = kind
    }
}

/// How hooks run on every connection.
public struct HTTPHookConfiguration: Sendable {
    public var limits: HTTPHookLimits
    /// Called on the connection's event loop, so it must return quickly. Enter hooks report every outcome.
    /// The read-only leave hooks report only `failed` and `rejectedBusy`, so one message is not counted twice.
    /// Messages without a body, and work dropped because the consent or activation was revoked, report nothing.
    public var onDiagnostic: (@Sendable (HTTPHookDiagnostic) -> Void)?

    public init(limits: HTTPHookLimits = .init(), onDiagnostic: (@Sendable (HTTPHookDiagnostic) -> Void)? = nil) {
        self.limits = limits
        self.onDiagnostic = onDiagnostic
    }
}
