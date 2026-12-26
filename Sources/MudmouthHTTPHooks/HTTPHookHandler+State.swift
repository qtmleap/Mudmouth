//
//  HTTPHookHandler+State.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import NIOCore
import NIOHTTP1

/// Internal nested types keep the event-loop-confined state model beside its handler.
@available(macOS 14, iOS 17, *)
extension HTTPHookHandler {
    public convenience init(
        authority: HTTPHookAuthority,
        processor: (any HTTPPluginProcessing)?,
        observer: (any HTTPExchangeObserving)? = nil,
        isConsentGranted: @escaping @Sendable () -> Bool = { true },
        limits: HTTPHookLimits = .init(),
    ) {
        self.init(
            authority: authority, processor: processor, observer: observer, isConsentGranted: isConsentGranted,
            configuration: HTTPHookConfiguration(limits: limits),
        )
    }

    final class Exchange {
        /// `nil` when the request did not match; unmatched exchanges only keep FIFO association.
        var request: HTTPPluginRequest?
        let isHead: Bool
        /// Bytes of `request.body` retained for the response phase; counted in the connection budget.
        var retained = 0

        init(request: HTTPPluginRequest?, isHead: Bool) {
            self.request = request
            self.isHead = isHead
        }
    }

    enum RequestStage {
        case idle
        case streaming
        case collecting
    }

    enum ResponseStage {
        case idle
        /// Final response streaming through; the exchange is retired at its end.
        case streamingFinal
        case collecting
    }

    /// A part of a request with what the observer returned when it arrived, which is `nil` for anything but a head.
    typealias ArrivedPart = (part: HTTPServerRequestPart, arrival: (any Sendable)?)

    enum QueuedInbound {
        case part(ArrivedPart)
        case inputClosed
    }

    struct CollectedRequest {
        var head: HTTPRequestHead
        var bodies: [ByteBuffer] = []
        var bytes = 0
        let exchange: Exchange
        let arrival: (any Sendable)?
    }

    struct CollectedResponse {
        var head: HTTPResponseHead
        var promises: [EventLoopPromise<Void>?]
        var bodies: [(buffer: ByteBuffer, promise: EventLoopPromise<Void>?)] = []
        var bytes = 0
        let exchange: Exchange
    }

    struct Outcome: Sendable {
        var authorized: Bool
        var replacement: Data?
        /// The answer of `authorized` can be outdated by the time the event loop gets to the outcome.
        var isStillValid: (@Sendable () -> Bool)?
        /// Dropped together with an outcome that comes too late or is not authorized.
        var onAccept: (@Sendable () -> Void)?
        /// `nil` when no callback finished: revoked before it ran, or already reported as timed out or busy.
        var kind: HTTPHookDiagnostic.Kind?

        /// Calls foreign code: ask once per outcome, on the event loop, immediately before applying it.
        func isStillAuthorized() -> Bool {
            authorized && (isStillValid?() ?? true)
        }
    }

    /// Runs one enter callback between two authorization checks. Its error text is dropped on purpose.
    static func runEnter(
        _ phase: HTTPPluginPhase, on processor: any HTTPPluginProcessing,
        request: HTTPPluginRequest, response: HTTPPluginResponse?,
    ) async -> Outcome {
        guard await processor.isAuthorized() else { return Outcome(authorized: false) }
        var outcome = Outcome(authorized: true)
        var isResultAuthorized: (@Sendable () async -> Bool)?
        do {
            let result = try await processor.processEnter(phase, request: request, response: response)
            outcome.replacement = result.body
            outcome.isStillValid = result.isStillValid
            outcome.onAccept = result.onAccept
            isResultAuthorized = result.isAuthorized
            outcome.kind = .executed
        } catch {
            outcome.kind = .failed
        }
        // Immediately before applying or forwarding the buffered result.
        outcome.authorized = await processor.isAuthorized()
        if outcome.authorized, let isResultAuthorized {
            outcome.authorized = await isResultAuthorized()
        }
        return outcome
    }

    /// Lets the observer see a head before the request is queued or buffered.
    func arrived(_ part: HTTPServerRequestPart) -> ArrivedPart {
        guard case let .head(head) = part else { return (part, nil) }
        return (part, observer?.requestArrived(head))
    }

    /// Reports exchanges that can no longer complete, by the authenticated host only.
    func reportUnfinished(_ count: Int, reason: HTTPExchangeFailureReason) {
        guard let observer, let host = authority.host, !authority.isFailureReported else { return }
        for _ in 0 ..< count {
            observer.exchangeFailed(host: host, reason: reason.rawValue)
        }
    }

    /// Reports a hook of a matched request; `nil` (unmatched, or nothing to say) reports nothing.
    func report(_ kind: HTTPHookDiagnostic.Kind?, for request: HTTPPluginRequest?) {
        guard let kind, let request else { return }
        configuration.onDiagnostic?(HTTPHookDiagnostic(host: request.host, kind: kind))
    }

    /// Commits and reports a finished enter hook, whose phase token and authorization the caller has checked.
    /// A result that could not replace the body counts as failed, so its side effects are discarded as well.
    func settle(_ outcome: Outcome, original: Data, forwarded: Data, for request: HTTPPluginRequest?) {
        let isRejected = outcome.replacement.map { $0 != original && $0 != forwarded } ?? false
        report(outcome.kind == .executed && isRejected ? .failed : outcome.kind, for: request)
        if !isRejected, let onAccept = outcome.onAccept {
            // Foreign code: it must neither block the event loop nor re-enter the handler in the middle of a commit.
            acceptQueue.async(execute: onAccept)
        }
    }

    /// Owns the callback bodies until the local end-write completes or the handler aborts.
    struct PendingWriteBodies {
        let request: HTTPPluginRequest
        let response: HTTPPluginResponse?
    }

    /// Shared request storage is counted once across live exchanges, pending writes and leave tasks.
    static func retainedCallbackBytes(
        leaves: [UInt64: Leave],
        writes: [UInt64: PendingWriteBodies], exchanges: [Exchange],
    ) -> Int {
        var requests = Set<UUID>()
        var bytes = 0
        func count(_ requestID: UUID, _ requestBytes: Int, _ responseBytes: Int) {
            bytes += responseBytes
            if requests.insert(requestID).inserted,
               !exchanges.contains(where: { $0.request?.id == requestID && $0.retained > 0 })
            {
                bytes += requestBytes
            }
        }
        for leave in leaves.values {
            count(leave.request.id, leave.request.body.count, leave.responseBytes)
        }
        for body in writes.values {
            count(body.request.id, body.request.body.count, body.response?.body.count ?? 0)
        }
        return bytes
    }

    /// One async phase slot. Invalidating bumps the token so a late completion is ignored.
    struct PhaseSlot {
        var token: UInt64 = 0
        var task: Task<Void, Never>?
        var deadline: Scheduled<Void>?

        mutating func begin() -> UInt64 {
            invalidate()
            return token
        }

        mutating func invalidate() {
            token &+= 1
            task?.cancel()
            task = nil
            deadline?.cancel()
            deadline = nil
        }
    }
}
