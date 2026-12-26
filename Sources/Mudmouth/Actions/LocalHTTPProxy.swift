//
//  LocalHTTPProxy.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import os

/// Tracks listener and accepted channels under one lock so stop also cancels an in-flight bind.
final class LocalProxyChannels: @unchecked Sendable {
    // MARK: Lifecycle

    init(isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted }) {
        self.isConsentGranted = isConsentGranted
    }

    // MARK: Internal

    enum Failure: Error { case invalidOptions, alreadyRunning }

    /// What belongs to one run and to no other. Taken out as a whole, so that the end of a run cannot reach the next one.
    struct Run {
        var channels: [Channel] = []
        var stores: RecordStoreProvider?
        var leaves: LeaveTaskTracker?
    }

    /// - Parameter stores: Where the exchanges of this run are kept, returned by `end(generation:)`.
    /// - Parameter leaves: The callbacks of this run that outlive their connection, returned likewise.
    func begin(stores: RecordStoreProvider? = nil, leaves: LeaveTaskTracker? = nil) -> Int? {
        lock.withLock {
            guard !running else { return nil }
            running = true
            generation += 1
            self.stores = stores
            self.leaves = leaves
            return generation
        }
    }

    func register(_ channel: Channel, generation expected: Int) -> Bool {
        let accepted = lock.withLock {
            guard running, generation == expected, isConsentGranted() else { return false }
            channels[ObjectIdentifier(channel)] = channel
            return true
        }
        if accepted {
            channel.closeFuture.whenComplete { [weak self] _ in
                self?.remove(channel)
            }
        }
        return accepted
    }

    /// Whether the run of `generation` may still accept channels.
    func isActive(generation expected: Int) -> Bool {
        lock.withLock { running && generation == expected }
    }

    func stop(generation expected: Int? = nil) -> [Channel] {
        end(generation: expected).channels
    }

    /// Ends the current run, or only the one of `generation`. Another run may begin as soon as this returns.
    func end(generation expected: Int? = nil) -> Run {
        lock.withLock {
            if let expected, expected != generation {
                return .init()
            }
            running = false
            generation += 1
            defer {
                channels.removeAll()
                stores = nil
                leaves = nil
            }
            return .init(channels: Array(channels.values), stores: stores, leaves: leaves)
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private let isConsentGranted: @Sendable () -> Bool
    private var generation = 0
    private var running = false
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var stores: RecordStoreProvider?
    private var leaves: LeaveTaskTracker?

    private func remove(_ channel: Channel) {
        lock.withLock { _ = channels.removeValue(forKey: ObjectIdentifier(channel)) }
    }
}

/// Reject further inbound bytes as soon as the consent is withdrawn.
final class CaptureConsentHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    init(isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted }) {
        self.isConsentGranted = isConsentGranted
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard isConsentGranted() else {
            context.close(promise: nil)
            return
        }
        context.fireChannelRead(data)
    }

    private let isConsentGranted: @Sendable () -> Bool
}

/// Loopback CONNECT/TLS proxy. Registry and listener are per instance; the caller owns the event loop group.
final class LocalHTTPProxy: @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameter closeTimeout: How many seconds a stop waits for its connections to close.
    /// - Parameter didRequestClose: Runs before a stop waits for its connections to close, so tests can hold it there.
    /// - Parameter didBind: Runs after a start has bound its port and before it checks its run again, likewise.
    init(
        group: EventLoopGroup,
        isConsentGranted: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
        closeTimeout: TimeInterval = 2,
        didRequestClose: @escaping @Sendable () async -> Void = {},
        didBind: @escaping @Sendable () async -> Void = {},
    ) {
        self.group = group
        self.closeTimeout = closeTimeout
        self.didRequestClose = didRequestClose
        self.didBind = didBind
        self.isConsentGranted = isConsentGranted
        channels = LocalProxyChannels(isConsentGranted: isConsentGranted)
    }

    // MARK: Internal

    /// Binds `127.0.0.1:port`; pass `0` to let the system pick and read it from the returned channel.
    /// - Parameter stores: Drained by the `stop()` that ends this run, and by no other. Not when the start itself fails.
    /// - Parameter observerFactory: Called when a connection was accepted, so its authority has no host before the CONNECT.
    /// - Parameter runHandle: Ends this run, and no other, at any time. The start then throws `CancellationError`.
    func start(
        port: Int = 6836,
        allowedHosts: Set<String>,
        serverContext: NIOSSLContext,
        processor: (any HTTPPluginProcessing)? = nil,
        stores: RecordStoreProvider? = nil,
        observerFactory: @escaping (HTTPHookAuthority) -> (any HTTPExchangeObserving)? = { _ in nil },
        upstream: HTTPProxyUpstream = .init(),
        hooks: HTTPHookConfiguration = .init(),
        runHandle: MITMRunHandle? = nil,
    ) async throws -> Channel {
        guard isConsentGranted() else { throw CaptureAuthorization.Failure.consentRequired }
        try runHandle?.checkCancellation()
        let leaves = LeaveTaskTracker()
        guard let generation = channels.begin(stores: stores, leaves: leaves) else { throw LocalProxyChannels.Failure.alreadyRunning }
        do {
            // From here on the handle ends the run itself, together with every channel registered below.
            try runHandle?.attach { [self] in end(generation: generation) }
        } catch {
            _ = channels.end(generation: generation)
            throw error
        }
        let channels = channels
        let isConsentGranted = isConsentGranted
        // Only ever invoked on the child's event loop, one call per accepted connection.
        nonisolated(unsafe) let observerFactory = observerFactory
        do {
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 256)
                .serverChannelOption(ChannelOptions.socket(SOL_SOCKET, SO_REUSEADDR), value: 1)
                // Before the bind, so that a stop closes the listener whatever state it is in, and waits until its port is free.
                .serverChannelInitializer { channel in
                    guard channels.register(channel, generation: generation) else {
                        return channel.eventLoop.makeFailedFuture(CancellationError())
                    }
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                .childChannelInitializer { channel in
                    guard channels.register(channel, generation: generation) else { return channel.close() }
                    let authority = HTTPHookAuthority()
                    let observer = observerFactory(authority)
                    return channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.addHandlers([
                            CaptureConsentHandler(isConsentGranted: isConsentGranted),
                            // Only for the CONNECT: `ConnectHandler` removes both and must see the bytes that follow it.
                            ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                            HTTPResponseEncoder(),
                            ConnectHandler(
                                allowedHosts: allowedHosts,
                                authority: authority,
                                isConsentGranted: isConsentGranted,
                                upstream: upstream,
                                observer: observer,
                            ),
                            NIOSSLServerHandler(context: serverContext),
                            TLSHandshakeMonitor(peer: .client, authority: authority, observer: observer),
                        ])
                        try pipeline.addHookedHTTPServerCodec()
                        try pipeline.addHandler(HTTPHookHandler(
                            authority: authority,
                            processor: processor,
                            observer: observer,
                            isConsentGranted: isConsentGranted,
                            configuration: hooks,
                            leaveTracker: leaves,
                        ))
                    }
                }
                .childChannelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
                .childChannelOption(ChannelOptions.socket(SOL_SOCKET, SO_REUSEADDR), value: 1)
                .bind(host: "127.0.0.1", port: port).get()
            await didBind()
            guard channels.isActive(generation: generation), isConsentGranted() else {
                try? await listener.close().get()
                throw CancellationError()
            }
            return listener
        } catch {
            // A stop closes the listener under the bind, which then fails with an error of its own.
            let isStopped = !channels.isActive(generation: generation)
            await abort(channels.end(generation: generation))
            guard isConsentGranted() else { throw CaptureAuthorization.Failure.consentRequired }
            throw isStopped ? CancellationError() : error
        }
    }

    /// Closes the listener and every accepted connection (which also closes paired upstreams), then drains the stores of the
    /// same run. A run that begins meanwhile is not affected. Also waits for a run that another call is still ending.
    /// A connection that does not close within `closeTimeout` is left behind, so that the stores are always drained.
    func stop() async {
        await end().value
    }

    // MARK: Private

    /// Ends the current run, or only the one of `generation`. The run accepts nothing any more once this returns; the task
    /// closes what it had and also waits for the runs that ended earlier.
    private func end(generation: Int? = nil) -> Task<Void, Never> {
        ending.withLock { ending in
            // Before anything is awaited: from here on, the channels and stores of the next run may be registered.
            let run = channels.end(generation: generation)
            let previous = ending
            let task = Task {
                await abort(run, didRequestClose: didRequestClose)
                await run.stores?.drain()
                await previous?.value
            }
            ending = task
            return task
        }
    }

    private func abort(_ run: LocalProxyChannels.Run, didRequestClose: () async -> Void = {}) async {
        // The connections of these callbacks have closed, so no channel can tell them.
        run.leaves?.invalidate()
        // Administrative shutdown must not wait for graceful response draining.
        // Queue every abort before awaiting any one channel, including listeners
        // and children whose HTTP pipeline has not finished initialization yet.
        let closing = run.channels.map { channel in
            channel.eventLoop.submit {
                channel.pipeline.fireUserInboundEventTriggered(HTTPHookAbort())
                // Close below TLS: a suspended client never answers the close_notify, which NIOSSL awaits for 5 seconds.
                // The listener has no TLS handler.
                if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) {
                    tls.close(promise: nil)
                } else {
                    channel.close(promise: nil)
                }
            }.flatMap { channel.closeFuture }
        }
        await didRequestClose()
        await wait(for: closing)
    }

    /// Returns once all are complete, or after `closeTimeout`. The timer must not depend on the event loop, which may be what
    /// hangs. A task group would not do either: `get()` ignores cancellation, so the group would still wait for it.
    private func wait(for closing: [EventLoopFuture<Void>]) async {
        await withCheckedContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: continuation)
            let resume: @Sendable () -> Void = {
                waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }?.resume()
            }
            let timer = Task {
                try? await Task.sleep(for: .seconds(closeTimeout))
                resume()
            }
            Task {
                for result in closing {
                    try? await result.get()
                }
                timer.cancel()
                resume()
            }
        }
    }

    private let group: EventLoopGroup
    private let isConsentGranted: @Sendable () -> Bool
    private let closeTimeout: TimeInterval
    private let didRequestClose: @Sendable () async -> Void
    private let didBind: @Sendable () async -> Void
    private let channels: LocalProxyChannels
    /// The latest stop, which may still be closing or draining its run.
    private let ending = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
}
