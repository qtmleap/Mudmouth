//
//  HTTPHookHandler.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import NIOCore
import NIOHTTP1

/// Lifecycle handler between the TLS-terminated HTTP codec and the glue.
///
/// Matched, eligible messages are buffered (bounded), handed to the async processor off the event loop,
/// optionally body-mutated and forwarded. `onLeave` runs only after the local end-write promise succeeds.
/// Everything else streams through unchanged. All state is confined to the channel's event loop.
@available(macOS 14, iOS 17, *)
public final class HTTPHookHandler: ChannelDuplexHandler {
    public typealias InboundIn = HTTPServerRequestPart
    public typealias InboundOut = HTTPClientRequestPart
    public typealias OutboundIn = HTTPClientResponsePart
    public typealias OutboundOut = HTTPServerResponsePart

    /// - Parameters:
    ///   - authority: the authenticated CONNECT authority; never the Host header.
    ///   - processor: `nil` streams ordinary HTTP without hook processing.
    ///   - leaveTracker: takes over `response.onLeave` callbacks that are still running when the connection closes.
    public init(
        authority: HTTPHookAuthority,
        processor: (any HTTPPluginProcessing)?,
        observer: (any HTTPExchangeObserving)? = nil,
        isConsentGranted: @escaping @Sendable () -> Bool = { true },
        configuration: HTTPHookConfiguration,
        leaveTracker: LeaveTaskTracker = .shared,
    ) {
        self.authority = authority
        self.processor = processor
        self.observer = observer
        self.isConsentGranted = isConsentGranted
        self.configuration = configuration
        self.leaveTracker = leaveTracker
    }

    // MARK: Lifecycle

    public func handlerRemoved(context _: ChannelHandlerContext) {
        teardown()
    }

    public func channelInactive(context: ChannelHandlerContext) {
        teardown()
        context.fireChannelInactive()
    }

    // MARK: Inbound (client request)

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closed, !refusingRequest else { return }
        guard isConsentGranted() else {
            closeConnection(context)
            return
        }
        let arrived = arrived(unwrapInboundIn(data))
        if requestBusy || !inboundQueue.isEmpty {
            enqueueInbound(.part(arrived), context: context)
        } else {
            handleRequestPart(arrived, context: context)
        }
    }

    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is HTTPHookAbort {
            closeConnection(context, aborting: true)
            return
        }
        guard !refusingRequest else { return }
        if let event = event as? ChannelEvent, case .inputClosed = event {
            if requestBusy || !inboundQueue.isEmpty {
                enqueueInbound(.inputClosed, context: context)
                return
            }
            if case .collecting = requestStage {
                abandonCollectedRequest(context: context)
            }
            // Everything written so far must be flushed before the half-close reaches the peer.
            context.fireUserInboundEventTriggered(HTTPHookUpstreamFlush())
        }
        context.fireUserInboundEventTriggered(event)
    }

    public func read(context: ChannelHandlerContext) {
        if readHeld {
            pendingRead = true
        } else {
            context.read()
        }
    }

    // MARK: Outbound (upstream response)

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard !closed, !refusalSent else {
            promise?.fail(ChannelError.ioOnClosedChannel)
            return
        }
        guard isConsentGranted() else {
            promise?.fail(ChannelError.ioOnClosedChannel)
            closeConnection(context)
            return
        }
        let part = unwrapOutboundIn(data)
        if responseBusy || !outboundQueue.isEmpty {
            enqueueOutbound(part, promise, context: context)
        } else {
            handleResponsePart(part, promise: promise, context: context)
        }
    }

    public func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        guard !closed, mode == .output || mode == .all else {
            context.close(mode: mode, promise: promise)
            return
        }
        // Only the glue closes from this side, after the upstream connection closed or failed.
        failureReason = .upstreamReset
        // A close from the server must not truncate a response that is still buffered or in flight.
        if refusingRequest, !refusalSent, !exchanges.isEmpty,
           !responseBusy, outboundQueue.isEmpty, responseEndsPending == 0
        {
            // The server closed before all preceding responses arrived. FIFO completion is impossible.
            teardown()
            context.close(mode: mode, promise: promise)
            return
        }
        if responseBusy || !outboundQueue.isEmpty || responseEndsPending > 0 || refusingRequest {
            deferredClose.append((mode, promise))
            sendRefusalIfReady(context)
            // A close-delimited response ends without a read-complete, so nothing else flushes the end this close waits for.
            context.flush()
            return
        }
        if case .collecting = responseStage {
            abandonCollectedResponse(context: context)
        }
        context.flush()
        context.close(mode: mode, promise: promise)
    }

    // MARK: Private state

    let authority: HTTPHookAuthority
    private let processor: (any HTTPPluginProcessing)?
    let observer: (any HTTPExchangeObserving)?
    private let isConsentGranted: @Sendable () -> Bool
    let configuration: HTTPHookConfiguration
    let leaveTracker: LeaveTaskTracker
    lazy var acceptQueue = DispatchQueue(label: "MudmouthHTTPHooks.onAccept")
    private var limits: HTTPHookLimits {
        configuration.limits
    }

    private var closed = false
    /// Reported for the exchanges that are still unfinished when the connection is torn down.
    private var failureReason = HTTPExchangeFailureReason.aborted
    private var refusingRequest = false
    private var refusingUpgrade = false
    private var refusalSent = false
    private var exchanges: [Exchange] = []
    private var readHeld = false
    private var pendingRead = false

    private var requestStage = RequestStage.idle
    private var collectedRequest: CollectedRequest?
    private var pendingRequest: (collected: CollectedRequest, original: Data)?
    private var requestBusy = false
    private var requestAuthorizationRecheck = false
    private var requestPhase = PhaseSlot()
    private var inboundQueue: [QueuedInbound] = []
    private var inboundQueueBytes = 0
    private var inboundBypass = false

    private var responseStage = ResponseStage.idle
    private var collectedResponse: CollectedResponse?
    private var pendingResponse: (collected: CollectedResponse, original: Data)?
    private var responseBusy = false
    private var responseAuthorizationRecheck = false
    private var responsePhase = PhaseSlot()
    private var outboundQueue: [(part: HTTPClientResponsePart, promise: EventLoopPromise<Void>?)] = []
    private var outboundQueueBytes = 0
    private var outboundBypass = false
    private var deferredClose: [(mode: CloseMode, promise: EventLoopPromise<Void>?)] = []
    private var lastResponseEnd: EventLoopFuture<Void>?
    private var responseEndsPending = 0
    private var retainedBytes = 0
    private var pendingWrites: [UInt64: PendingWriteBodies] = [:]
    private var nextWriteID: UInt64 = 0

    private var leaves: [UInt64: Leave] = [:]
    private var nextLeaveID: UInt64 = 0
    private static let maxLeaves = 4

    private var bufferedTotal: Int {
        (collectedRequest?.bytes ?? 0) + (pendingRequest?.collected.bytes ?? 0)
            + (collectedResponse?.bytes ?? 0) + (pendingResponse?.collected.bytes ?? 0)
            + inboundQueueBytes + outboundQueueBytes + retainedBytes
            + Self.retainedCallbackBytes(leaves: leaves, writes: pendingWrites, exchanges: exchanges)
    }
}

// MARK: - Shutdown and read hold

@available(macOS 14, iOS 17, *)
private extension HTTPHookHandler {
    /// - Parameter aborting: Also cancels `response.onLeave` callbacks, including those of connections that closed before.
    func teardown(aborting: Bool = false) {
        // Withdrawn consent may only be noticed because another handler closed the connection.
        let aborting = aborting || !isConsentGranted()
        if aborting {
            leaveTracker.cancelAll()
        }
        guard !closed else { return }
        closed = true
        requestPhase.invalidate()
        responsePhase.invalidate()
        collectedRequest = nil
        pendingRequest = nil
        collectedResponse?.promises.forEach { $0?.fail(ChannelError.ioOnClosedChannel) }
        collectedResponse?.bodies.forEach { $0.promise?.fail(ChannelError.ioOnClosedChannel) }
        collectedResponse = nil
        pendingResponse?.collected.promises.forEach { $0?.fail(ChannelError.ioOnClosedChannel) }
        pendingResponse?.collected.bodies.forEach { $0.promise?.fail(ChannelError.ioOnClosedChannel) }
        pendingResponse = nil
        inboundQueue.removeAll()
        outboundQueue.forEach { $0.promise?.fail(ChannelError.ioOnClosedChannel) }
        outboundQueue.removeAll()
        deferredClose.forEach { $0.promise?.fail(ChannelError.ioOnClosedChannel) }
        deferredClose.removeAll()
        endLeaves(leaves.sorted { $0.key < $1.key }.map(\.value), isAborted: aborting)
        leaves.removeAll()
        pendingWrites.removeAll()
        lastResponseEnd = nil
        responseEndsPending = 0
        reportUnfinished(exchanges.count, reason: failureReason)
        exchanges.removeAll()
        // Not before: a failure makes the observer give up the earlier exchanges that are still outstanding.
        reportUnfinished(refusingUpgrade ? 1 : 0, reason: .unsupportedUpgrade)
        inboundQueueBytes = 0
        outboundQueueBytes = 0
        retainedBytes = 0
    }

    /// Revocation, write failure or a lost peer: drop everything buffered and close. Never forwards, never retries.
    func closeConnection(_ context: ChannelHandlerContext, aborting: Bool = false) {
        teardown(aborting: aborting)
        context.close(promise: nil)
    }

    /// Protocol switches are unsupported. Finish earlier HTTP responses before emitting a refusal.
    func sendRefusalIfReady(_ context: ChannelHandlerContext) {
        guard refusingRequest, !refusalSent, !closed, !requestBusy, !responseBusy,
              exchanges.isEmpty, outboundQueue.isEmpty, responseEndsPending == 0 else { return }
        guard isConsentGranted() else {
            closeConnection(context)
            return
        }
        refusalSent = true
        let written = context.eventLoop.makePromise(of: Void.self)
        responseEndsPending += 1
        lastResponseEnd = written.futureResult
        let head = HTTPResponseHead(version: .http1_1, status: .notImplemented,
                                    headers: HTTPHeaders([("Content-Length", "0"), ("Connection", "close")]))
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.end(nil)), promise: written)
        context.flush()
        written.futureResult.whenComplete { [self] _ in
            guard !closed else { return }
            let waiting = deferredClose
            deferredClose.removeAll()
            teardown()
            let closing = context.eventLoop.makePromise(of: Void.self)
            for (_, promise) in waiting {
                if let promise {
                    closing.futureResult.cascade(to: promise)
                }
            }
            context.close(promise: closing)
        }
    }

    func holdOwnRead() {
        readHeld = true
    }

    func releaseOwnRead(_ context: ChannelHandlerContext) {
        guard !refusingRequest else { return }
        readHeld = false
        if pendingRead, !closed {
            pendingRead = false
            context.read()
        }
    }
}

// MARK: - Request path

@available(macOS 14, iOS 17, *)
private extension HTTPHookHandler {
    func enqueueInbound(_ item: QueuedInbound, context: ChannelHandlerContext) {
        if case let .part((.body(buffer), _)) = item {
            inboundQueueBytes += buffer.readableBytes
        }
        inboundQueue.append(item)
        if bufferedTotal > limits.bufferedBytes || (requestAuthorizationRecheck && inboundQueue.count > limits.queuedParts + 1) {
            // Reads are held. Additional decoded data cannot grow the authorization-wait queue.
            closeConnection(context)
        } else if inboundQueue.count > limits.queuedParts {
            inboundBypass = true
            cancelRequestPhaseAndForward(context)
        }
    }

    func cancelRequestPhaseAndForward(_ context: ChannelHandlerContext) {
        guard requestBusy, pendingRequest != nil, !requestAuthorizationRecheck else { return }
        recheckAuthorization(request: true, token: requestPhase.token, reporting: .rejectedBusy, context: context)
    }

    func drainInbound(_ context: ChannelHandlerContext) {
        while !requestBusy, !closed, !refusingRequest, !inboundQueue.isEmpty {
            guard isConsentGranted() else {
                closeConnection(context)
                return
            }
            let item = inboundQueue.removeFirst()
            switch item {
                case let .part(arrived):
                    if case let .body(buffer) = arrived.part {
                        inboundQueueBytes -= buffer.readableBytes
                    }
                    handleRequestPart(arrived, context: context)
                case .inputClosed:
                    if case .collecting = requestStage {
                        abandonCollectedRequest(context: context)
                    }
                    context.fireUserInboundEventTriggered(HTTPHookUpstreamFlush())
                    context.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
            }
        }
        guard !closed else { return }
        if inboundQueue.isEmpty, case .idle = requestStage {
            inboundBypass = false
        }
        // Released outside a read cycle: do not rely on channelReadComplete to flush.
        context.fireUserInboundEventTriggered(HTTPHookUpstreamFlush())
    }

    func forwardRequestPart(_ part: HTTPServerRequestPart, arrival: (any Sendable)? = nil, context: ChannelHandlerContext) {
        switch part {
            case let .head(head):
                observer?.requestHead(head, arrival: arrival)
                context.fireChannelRead(wrapInboundOut(.head(head)))
            case let .body(buffer):
                observer?.requestBody(buffer)
                context.fireChannelRead(wrapInboundOut(.body(.byteBuffer(buffer))))
            case let .end(trailers):
                context.fireChannelRead(wrapInboundOut(.end(trailers)))
        }
    }

    func handleRequestPart(_ arrived: ArrivedPart, context: ChannelHandlerContext) {
        switch requestStage {
            case .idle:
                guard case let (.head(head), arrival) = arrived else {
                    forwardRequestPart(arrived.part, context: context)
                    return
                }
                beginRequest(head, arrival: arrival, context: context)
            case .streaming:
                forwardRequestPart(arrived.part, arrival: arrived.arrival, context: context)
                if case .end = arrived.part {
                    requestStage = .idle
                    if inboundQueue.isEmpty {
                        inboundBypass = false
                    }
                }
            case .collecting:
                collectRequestPart(arrived, context: context)
        }
    }

    func beginRequest(_ head: HTTPRequestHead, arrival: (any Sendable)?, context: ChannelHandlerContext) {
        if head.method == .CONNECT || HTTPHookMessage.isUpgrade(head.headers) {
            refusingRequest = true
            refusingUpgrade = head.method != .CONNECT
            holdOwnRead()
            inboundQueue.removeAll()
            inboundQueueBytes = 0
            sendRefusalIfReady(context)
            return
        }
        guard exchanges.count < limits.outstandingExchanges else {
            // The association cannot be dropped or grow without bound: stop rather than misassociate.
            closeConnection(context)
            return
        }
        let expectsContinue = head.headers[canonicalForm: "expect"].contains { $0.lowercased() == "100-continue" }
        var request: HTTPPluginRequest?
        let isBusy = inboundBypass || exchanges.count >= limits.pipelinedExchanges
        // A busy connection skips hooks. It is only matched to tell whether there was a hook to skip.
        if let processor, !expectsContinue, !isBusy || configuration.onDiagnostic != nil, let host = authority.host {
            let target = HTTPHookMessage.splitTarget(head.uri)
            let candidate = HTTPPluginRequest(
                id: UUID(), method: head.method.rawValue, host: host, path: target.path, query: target.query,
                headers: HTTPHookMessage.lowercasedHeaders(head.headers), body: Data(),
            )
            if processor.matches(candidate) {
                request = isBusy ? nil : candidate
                report(isBusy ? .rejectedBusy : nil, for: candidate)
            }
        }
        let exchange = Exchange(request: request, isHead: head.method == .HEAD)
        exchanges.append(exchange)
        let admission = HTTPHookMessage.bodyAdmission(head.headers, maxBody: limits.bodyBytes)
        if request != nil, admission == .eligible {
            collectedRequest = CollectedRequest(head: head, exchange: exchange, arrival: arrival)
            requestStage = .collecting
        } else {
            if case let .skipped(kind) = admission {
                report(kind, for: request)
            }
            forwardRequestPart(.head(head), arrival: arrival, context: context)
            requestStage = .streaming
        }
    }

    func collectRequestPart(_ arrived: ArrivedPart, context: ChannelHandlerContext) {
        guard var collected = collectedRequest else {
            requestStage = .idle
            forwardRequestPart(arrived.part, arrival: arrived.arrival, context: context)
            return
        }
        switch arrived.part {
            case .head:
                // Not valid HTTP; the decoder should have rejected it. Release what we hold and treat it as a new message.
                abandonCollectedRequest(context: context)
                requestStage = .idle
                handleRequestPart(arrived, context: context)
            case let .body(buffer):
                collected.bytes += buffer.readableBytes
                collected.bodies.append(buffer)
                collectedRequest = collected
                if collected.bytes > limits.bodyBytes || bufferedTotal > limits.bufferedBytes {
                    report(collected.bytes > limits.bodyBytes ? .skippedBodyTooLarge : .rejectedBusy, for: collected.exchange.request)
                    abandonCollectedRequest(context: context)
                }
            case let .end(trailers):
                collectedRequest = nil
                requestStage = .idle
                let original = HTTPHookMessage.data(of: collected.bodies)
                let declared = HTTPHookMessage.framing(collected.head.headers)
                var lengthMatches = true
                if case let .contentLength(length) = declared {
                    lengthMatches = length == original.count
                }
                guard trailers == nil, lengthMatches, HTTPHookJSON.isEligible(original) else {
                    report(trailers != nil || !lengthMatches || original.isEmpty ? nil : .skippedNonJSON, for: collected.exchange.request)
                    replayRequest(collected, trailers: trailers, includeEnd: true, context: context)
                    return
                }
                startRequestEnter(collected, original: original, context: context)
        }
    }

    /// Replays the original head and body parts. With `includeEnd == false` the rest of the message keeps streaming.
    func replayRequest(_ collected: CollectedRequest, trailers: HTTPHeaders?, includeEnd: Bool, context: ChannelHandlerContext) {
        forwardRequestPart(.head(collected.head), arrival: collected.arrival, context: context)
        for body in collected.bodies {
            forwardRequestPart(.body(body), context: context)
        }
        if includeEnd {
            forwardRequestPart(.end(trailers), context: context)
        } else {
            requestStage = .streaming
        }
    }

    func abandonCollectedRequest(context: ChannelHandlerContext) {
        guard let collected = collectedRequest else { return }
        collectedRequest = nil
        replayRequest(collected, trailers: nil, includeEnd: false, context: context)
    }

    func startRequestEnter(_ collected: CollectedRequest, original: Data, context: ChannelHandlerContext) {
        guard let processor, var request = collected.exchange.request else { return }
        request.body = original
        pendingRequest = (collected, original)
        requestBusy = true
        holdOwnRead()
        let token = requestPhase.begin()
        let loop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: loop)
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let phaseRequest = request
        requestPhase.task = Task {
            let outcome = await Self.runEnter(.requestEnter, on: processor, request: phaseRequest, response: nil)
            loop.execute { handler.value.requestEnterFinished(token: token, outcome: outcome, context: boundContext.value) }
        }
        requestPhase.deadline = loop.scheduleTask(in: limits.phaseDeadline) {
            // The callback is stalled: abandon it, then make a bounded, fresh activation check.
            handler.value.recheckAuthorization(request: true, token: token, reporting: .timedOut, context: boundContext.value)
        }
    }

    /// Both overflow and deadline fallback recheck the grant before forwarding original bytes.
    /// A hung authorization check closes at the same bounded deadline.
    func recheckAuthorization(
        request: Bool, token: UInt64, reporting kind: HTTPHookDiagnostic.Kind, context: ChannelHandlerContext,
    ) {
        guard !closed, let processor else { return }
        let recheck: UInt64
        if request {
            guard token == requestPhase.token, pendingRequest != nil, !requestAuthorizationRecheck else { return }
            requestAuthorizationRecheck = true
            report(kind, for: pendingRequest?.collected.exchange.request)
            recheck = requestPhase.begin()
        } else {
            guard token == responsePhase.token, pendingResponse != nil, !responseAuthorizationRecheck else { return }
            responseAuthorizationRecheck = true
            report(kind, for: pendingResponse?.collected.exchange.request)
            recheck = responsePhase.begin()
        }
        let loop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: loop)
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let finish: (Bool) -> Void = { authorized in
            let outcome = Outcome(authorized: authorized, replacement: nil)
            if request {
                handler.value.requestEnterFinished(token: recheck, outcome: outcome, context: boundContext.value)
            } else {
                handler.value.responseEnterFinished(token: recheck, outcome: outcome, context: boundContext.value)
            }
        }
        let task = Task {
            let authorized = await processor.isAuthorized()
            loop.execute { finish(authorized) }
        }
        let deadline = loop.scheduleTask(in: limits.phaseDeadline) { finish(false) }
        if request {
            requestPhase.task = task
            requestPhase.deadline = deadline
        } else {
            responsePhase.task = task
            responsePhase.deadline = deadline
        }
    }

    func requestEnterFinished(token: UInt64, outcome: Outcome, context: ChannelHandlerContext) {
        guard !closed, token == requestPhase.token, let pending = pendingRequest else { return }
        requestPhase.invalidate()
        requestAuthorizationRecheck = false
        pendingRequest = nil
        let isAuthorized = outcome.isStillAuthorized()
        guard isConsentGranted(), isAuthorized, context.channel.isActive else {
            closeConnection(context, aborting: !isAuthorized)
            return
        }
        forwardCollectedRequest(pending.collected, original: pending.original, outcome: outcome, context: context)
        requestBusy = false
        releaseOwnRead(context)
        drainInbound(context)
    }

    func forwardCollectedRequest(_ collected: CollectedRequest, original: Data, outcome: Outcome, context: ChannelHandlerContext) {
        var head = collected.head
        var bodies = collected.bodies
        var forwarded = original
        if let replacement = outcome.replacement, replacement != original, HTTPHookJSON.isEligible(replacement),
           original.count <= limits.bufferedBytes - bufferedTotal,
           replacement.count <= limits.bufferedBytes - bufferedTotal - original.count
        {
            head.headers = HTTPHookMessage.repairedFraming(head.headers, bodyLength: replacement.count)
            bodies = [ByteBuffer(bytes: replacement)]
            forwarded = replacement
        }
        settle(outcome, original: original, forwarded: forwarded, for: collected.exchange.request)
        if collected.exchange.request != nil {
            collected.exchange.request?.body = forwarded
            retainedBytes += forwarded.count - collected.exchange.retained
            collected.exchange.retained = forwarded.count
        }
        collected.exchange.request?.headers = HTTPHookMessage.lowercasedHeaders(head.headers)
        let writeID = reserveWriteBodies(request: collected.exchange.request, response: nil)

        forwardRequestPart(.head(head), arrival: collected.arrival, context: context)
        for body in bodies {
            forwardRequestPart(.body(body), context: context)
        }
        // The end write carries a promise so onLeave can follow its local completion, and flushes explicitly.
        let endPromise = context.eventLoop.makePromise(of: Void.self)
        context.fireUserInboundEventTriggered(HTTPHookUpstreamWrite(part: .end(nil), promise: endPromise, flush: true))
        endPromise.futureResult.whenComplete { [self] result in
            guard !closed else { return }
            let retained = pendingWrites.removeValue(forKey: writeID)
            switch result {
                case .success:
                    if let retained {
                        startLeave(.requestLeave, request: retained.request, response: nil, context: context)
                    }
                case .failure:
                    // Partial write: never retry, never replay, never run leave.
                    closeConnection(context)
            }
        }
    }
}

// MARK: - Response path

@available(macOS 14, iOS 17, *)
private extension HTTPHookHandler {
    func enqueueOutbound(_ part: HTTPClientResponsePart, _ promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        if case let .body(buffer) = part {
            outboundQueueBytes += buffer.readableBytes
        }
        outboundQueue.append((part, promise))
        if bufferedTotal > limits.bufferedBytes || (responseAuthorizationRecheck && outboundQueue.count > limits.queuedParts + 1) {
            closeConnection(context)
        } else if outboundQueue.count > limits.queuedParts {
            outboundBypass = true
            cancelResponsePhaseAndForward(context)
        }
    }

    func cancelResponsePhaseAndForward(_ context: ChannelHandlerContext) {
        guard responseBusy, pendingResponse != nil, !responseAuthorizationRecheck else { return }
        recheckAuthorization(request: false, token: responsePhase.token, reporting: .rejectedBusy, context: context)
    }

    func drainOutbound(_ context: ChannelHandlerContext) {
        while !responseBusy, !closed, !outboundQueue.isEmpty {
            guard isConsentGranted() else {
                closeConnection(context)
                return
            }
            let item = outboundQueue.removeFirst()
            if case let .body(buffer) = item.part {
                outboundQueueBytes -= buffer.readableBytes
            }
            handleResponsePart(item.part, promise: item.promise, context: context)
        }
        guard !closed else { return }
        if outboundQueue.isEmpty, case .idle = responseStage {
            outboundBypass = false
        }
        context.flush()
        if !responseBusy, outboundQueue.isEmpty {
            if refusingRequest {
                if !deferredClose.isEmpty, !exchanges.isEmpty {
                    closeConnection(context)
                } else {
                    sendRefusalIfReady(context)
                }
                return
            }
            // An ordinary read boundary may leave the next response incomplete. Only a real
            // upstream close ends collection early; otherwise keep buffering until its end.
            if !deferredClose.isEmpty, case .collecting = responseStage {
                abandonCollectedResponse(context: context)
            }
            let closing = deferredClose
            deferredClose.removeAll()
            let written = lastResponseEnd
            for (mode, promise) in closing {
                if mode == .all, let written {
                    // A full close fails writes still in flight; let the forwarded response land first.
                    written.whenComplete { [self] _ in
                        guard !closed else {
                            promise?.fail(ChannelError.ioOnClosedChannel)
                            return
                        }
                        context.close(mode: mode, promise: promise)
                    }
                } else {
                    context.close(mode: mode, promise: promise)
                }
            }
        }
    }

    func forwardResponsePart(_ part: HTTPClientResponsePart, promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        switch part {
            case let .head(head):
                context.write(wrapOutboundOut(.head(head)), promise: promise)
            case let .body(buffer):
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: promise)
            case let .end(trailers):
                context.write(wrapOutboundOut(.end(trailers)), promise: promise)
        }
    }

    func handleResponsePart(_ part: HTTPClientResponsePart, promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        switch responseStage {
            case .idle:
                guard case let .head(head) = part else {
                    forwardResponsePart(part, promise: promise, context: context)
                    return
                }
                beginResponse(head, promise: promise, context: context)
            case .streamingFinal:
                if case let .end(trailers) = part {
                    responseStage = .idle
                    retireExchange()
                    forwardResponseEnd(trailers, promise: promise, context: context)
                    if refusingRequest {
                        sendRefusalIfReady(context)
                    }
                } else {
                    observeResponse(part)
                    forwardResponsePart(part, promise: promise, context: context)
                }
            case .collecting:
                collectResponsePart(part, promise: promise, context: context)
        }
    }

    func observeResponse(_ part: HTTPClientResponsePart) {
        switch part {
            case let .head(head): observer?.responseHead(head)
            case let .body(buffer): observer?.responseBody(buffer)
            case .end: break
        }
    }

    /// Reports the end synchronously (keeping the observer's FIFO intact) together with the future of its write.
    func forwardResponseEnd(_ trailers: HTTPHeaders?, promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        let written = context.eventLoop.makePromise(of: Void.self)
        responseEndsPending += 1
        lastResponseEnd = written.futureResult
        observer?.responseEnd(written: written.futureResult)
        if let promise {
            written.futureResult.cascade(to: promise)
        }
        context.write(wrapOutboundOut(.end(trailers)), promise: written)
        written.futureResult.whenComplete { [self] result in
            guard !closed else { return }
            responseEndsPending -= 1
            if case .failure = result {
                closeConnection(context)
            } else if !responseBusy {
                drainOutbound(context)
            }
        }
    }

    func retireExchange() {
        guard !exchanges.isEmpty else { return }
        retainedBytes -= exchanges.removeFirst().retained
    }

    func beginResponse(_ head: HTTPResponseHead, promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        let code = head.status.code
        if code == 101 {
            promise?.fail(ChannelError.operationUnsupported)
            closeConnection(context)
            return
        } else if code >= 100, code < 200 {
            // NIO forwards informational responses as a head only, without an end or FIFO retirement.
            forwardResponsePart(.head(head), promise: promise, context: context)
            return
        }
        let exchange = exchanges.first
        var admission = HTTPHookMessage.BodyAdmission.skipped(nil)
        if processor != nil, let exchange, exchange.request != nil, !exchange.isHead, code != 204, code != 304 {
            admission = HTTPHookMessage.bodyAdmission(head.headers, maxBody: limits.bodyBytes)
            if admission == .eligible, outboundBypass {
                admission = .skipped(.rejectedBusy)
            }
        }
        if admission == .eligible, let exchange {
            collectedResponse = CollectedResponse(head: head, promises: [promise], exchange: exchange)
            responseStage = .collecting
        } else {
            if case let .skipped(kind) = admission {
                report(kind, for: exchange?.request)
            }
            observeResponse(.head(head))
            forwardResponsePart(.head(head), promise: promise, context: context)
            responseStage = .streamingFinal
        }
    }

    func collectResponsePart(_ part: HTTPClientResponsePart, promise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        guard var collected = collectedResponse else {
            responseStage = .idle
            forwardResponsePart(part, promise: promise, context: context)
            return
        }
        switch part {
            case .head:
                abandonCollectedResponse(context: context)
                responseStage = .idle
                handleResponsePart(part, promise: promise, context: context)
            case let .body(buffer):
                collected.bytes += buffer.readableBytes
                collected.bodies.append((buffer, promise))
                collectedResponse = collected
                if collected.bytes > limits.bodyBytes || bufferedTotal > limits.bufferedBytes {
                    report(collected.bytes > limits.bodyBytes ? .skippedBodyTooLarge : .rejectedBusy, for: collected.exchange.request)
                    abandonCollectedResponse(context: context)
                }
            case let .end(trailers):
                collectedResponse = nil
                responseStage = .idle
                let original = HTTPHookMessage.data(of: collected.bodies.map(\.buffer))
                var lengthMatches = true
                if case let .contentLength(length) = HTTPHookMessage.framing(collected.head.headers) {
                    lengthMatches = length == original.count
                }
                guard trailers == nil, lengthMatches, HTTPHookJSON.isEligible(original) else {
                    report(trailers != nil || !lengthMatches || original.isEmpty ? nil : .skippedNonJSON, for: collected.exchange.request)
                    replayResponse(collected, end: (trailers, promise), context: context)
                    return
                }
                collected.promises.append(promise)
                startResponseEnter(collected, original: original, context: context)
        }
    }

    func replayResponse(
        _ collected: CollectedResponse, end: (trailers: HTTPHeaders?, promise: EventLoopPromise<Void>?)?,
        context: ChannelHandlerContext,
    ) {
        observeResponse(.head(collected.head))
        forwardResponsePart(.head(collected.head), promise: collected.promises.first ?? nil, context: context)
        for body in collected.bodies {
            observeResponse(.body(body.buffer))
            forwardResponsePart(.body(body.buffer), promise: body.promise, context: context)
        }
        if let end {
            retireExchange()
            forwardResponseEnd(end.trailers, promise: end.promise, context: context)
        } else {
            responseStage = .streamingFinal
        }
    }

    func abandonCollectedResponse(context: ChannelHandlerContext) {
        guard let collected = collectedResponse else { return }
        collectedResponse = nil
        replayResponse(collected, end: nil, context: context)
    }

    func startResponseEnter(_ collected: CollectedResponse, original: Data, context: ChannelHandlerContext) {
        guard let processor, let request = collected.exchange.request else { return }
        let response = HTTPPluginResponse(
            status: Int(collected.head.status.code), headers: HTTPHookMessage.lowercasedHeaders(collected.head.headers), body: original,
        )
        pendingResponse = (collected, original)
        responseBusy = true
        // The upstream peer must not be read while the phase runs; the glue holds its own channel.
        context.fireUserInboundEventTriggered(HTTPHookReadHold.hold)
        let token = responsePhase.begin()
        let loop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: loop)
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        responsePhase.task = Task {
            let outcome = await Self.runEnter(.responseEnter, on: processor, request: request, response: response)
            loop.execute { handler.value.responseEnterFinished(token: token, outcome: outcome, context: boundContext.value) }
        }
        responsePhase.deadline = loop.scheduleTask(in: limits.phaseDeadline) {
            handler.value.recheckAuthorization(request: false, token: token, reporting: .timedOut, context: boundContext.value)
        }
    }

    func responseEnterFinished(token: UInt64, outcome: Outcome, context: ChannelHandlerContext) {
        guard !closed, token == responsePhase.token, let pending = pendingResponse else { return }
        responsePhase.invalidate()
        responseAuthorizationRecheck = false
        pendingResponse = nil
        let isAuthorized = outcome.isStillAuthorized()
        guard isConsentGranted(), isAuthorized, context.channel.isActive else {
            closeConnection(context, aborting: !isAuthorized)
            return
        }
        forwardCollectedResponse(pending.collected, original: pending.original, outcome: outcome, context: context)
        responseBusy = false
        context.fireUserInboundEventTriggered(HTTPHookReadHold.release)
        drainOutbound(context)
    }

    func forwardCollectedResponse(_ collected: CollectedResponse, original: Data, outcome: Outcome, context: ChannelHandlerContext) {
        var head = collected.head
        var bodies = collected.bodies.map(\.buffer)
        var forwarded = original
        if let replacement = outcome.replacement, replacement != original, HTTPHookJSON.isEligible(replacement),
           original.count <= limits.bufferedBytes - bufferedTotal,
           replacement.count <= limits.bufferedBytes - bufferedTotal - original.count
        {
            head.headers = HTTPHookMessage.repairedFraming(head.headers, bodyLength: replacement.count)
            bodies = [ByteBuffer(bytes: replacement)]
            forwarded = replacement
        }
        settle(outcome, original: original, forwarded: forwarded, for: collected.exchange.request)
        let response = HTTPPluginResponse(
            status: Int(head.status.code), headers: HTTPHookMessage.lowercasedHeaders(head.headers), body: forwarded,
        )
        let originals = collected.promises + collected.bodies.map(\.promise)
        let writeID = reserveWriteBodies(request: collected.exchange.request, response: response)

        observeResponse(.head(head))
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        for body in bodies {
            observeResponse(.body(body))
            context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        }
        let endPromise = context.eventLoop.makePromise(of: Void.self)
        responseEndsPending += 1
        observer?.responseEnd(written: endPromise.futureResult)
        lastResponseEnd = endPromise.futureResult
        context.write(wrapOutboundOut(.end(nil)), promise: endPromise)
        context.flush()
        retireExchange()
        endPromise.futureResult.whenComplete { [self] result in
            for original in originals {
                original?.completeWith(result)
            }
            guard !closed else { return }
            responseEndsPending -= 1
            let retained = pendingWrites.removeValue(forKey: writeID)
            switch result {
                case .success:
                    if let retained {
                        startLeave(.responseLeave, request: retained.request, response: retained.response, context: context)
                    }
                    if !responseBusy {
                        drainOutbound(context)
                    }
                case .failure:
                    closeConnection(context)
            }
        }
    }
}

// MARK: - Leave

@available(macOS 14, iOS 17, *)
private extension HTTPHookHandler {
    /// Keep write callbacks body-free so abort can release storage before a write resolves.
    func reserveWriteBodies(request: HTTPPluginRequest?, response: HTTPPluginResponse?) -> UInt64 {
        let id = nextWriteID
        nextWriteID &+= 1
        if let request {
            pendingWrites[id] = PendingWriteBodies(request: request, response: response)
            if bufferedTotal > limits.bufferedBytes || pendingWrites.count > limits.outstandingExchanges {
                // Leave is observational. Skip it instead of retaining bodies beyond either bound.
                pendingWrites[id] = nil
                report(.rejectedBusy, for: request)
            }
        }
        return id
    }

    /// Read-only: runs after local forwarding succeeded, never blocks traffic and its result is ignored.
    func startLeave(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?, context: ChannelHandlerContext) {
        // Bounded: a slow callback cannot accumulate tasks (and the bodies they retain); excess leaves are dropped.
        guard let processor, !closed else { return }
        guard leaves.count < Self.maxLeaves else {
            report(.rejectedBusy, for: request)
            return
        }
        let id = nextLeaveID
        nextLeaveID &+= 1
        leaves[id] = Leave(phase: phase, request: request, responseBytes: response?.body.count ?? 0)
        guard bufferedTotal <= limits.bufferedBytes else {
            leaves[id] = nil
            report(.rejectedBusy, for: request)
            return
        }
        let loop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: loop)
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        leaves[id]?.task = Task {
            let result = await Self.runLeave(phase, on: processor, request: request, response: response)
            loop.execute { handler.value.leaveFinished(id, result, request: request, context: boundContext.value) }
        }
    }

    /// The connection may have closed meanwhile.
    func leaveFinished(_ id: UInt64, _ result: LeaveResult, request: HTTPPluginRequest, context: ChannelHandlerContext) {
        leaves[id] = nil
        switch result {
            case .completed, .cancelled: break
            case .failed: report(.failed, for: request)
            case .revoked where closed: leaveTracker.cancelAll()
            case .revoked: closeConnection(context, aborting: true)
        }
    }
}
