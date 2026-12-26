import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest

/// client - TCP - [codec, HTTPHookHandler, glue] - TCP - origin. `response.onLeave` is held until the test lets it finish.
@available(macOS 14, iOS 17, *)
final class LeaveRig {
    static let body = #"{"ok":true}"#

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let processor = LeaveProcessor()
    let diagnostics = Recorder()
    let requestsAtOrigin = Counter()
    let consent = Flag(true)
    let originIsSilent = Flag(false)
    let tracker: LeaveTaskTracker
    let originCloses = Flag(false)
    private let channels = ChannelList()
    private let downstreams = ChannelList()
    private var proxyAddress: SocketAddress?
    private var client: Channel?

    private init(budget: LeaveTaskTracker.Budget) {
        tracker = LeaveTaskTracker(budget: budget)
    }

    static func run(
        budget: LeaveTaskTracker.Budget = .init(maxTasks: 8, maxBytes: 4096), _ body: (LeaveRig) async throws -> Void,
    ) async throws {
        let rig = LeaveRig(budget: budget)
        let result: Result<Void, Error>
        do {
            try await rig.start()
            result = try await .success(body(rig))
        } catch {
            result = .failure(error)
        }
        // Everything that still uses the event loop ends before it does.
        rig.processor.isLeaveHeld.set(false)
        rig.processor.isRequestLeaveHeld.set(false)
        await rig.channels.closeAll()
        try? await Task.sleep(for: .milliseconds(20))
        try await rig.group.shutdownGracefully()
        try result.get()
    }

    private func start() async throws {
        let origin = try await ServerBootstrap(group: group).childChannelInitializer { [self] channel in
            channels.add(channel)
            return channel.pipeline.addHandlers([
                ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)),
                LeaveOrigin(requests: requestsAtOrigin, closes: originCloses, isSilent: originIsSilent),
            ])
        }.bind(host: "127.0.0.1", port: 0).get()
        channels.add(origin)
        let originAddress = try XCTUnwrap(origin.localAddress)
        let proxy = try await ServerBootstrap(group: group).childChannelInitializer { [self] downstream in
            channels.add(downstream)
            let (local, remote) = GlueHandler.matchedPair()
            return ClientBootstrap(group: downstream.eventLoop).channelInitializer { [self] upstream in
                channels.add(upstream)
                return upstream.pipeline.addHandlers([
                    HTTPRequestEncoder(), ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)), remote,
                ])
            }.connect(to: originAddress).flatMapThrowing { [self] _ in
                try downstream.pipeline.syncOperations.addHookedHTTPServerCodec()
                try downstream.pipeline.syncOperations.addHandlers([makeHandler(), local])
                // Not before: an event that is fired earlier would not reach the handler.
                downstreams.add(downstream)
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        channels.add(proxy)
        proxyAddress = proxy.localAddress
    }

    private func makeHandler() -> HTTPHookHandler {
        HTTPHookHandler(
            authority: HTTPHookAuthority(host: "api.example.com"), processor: processor,
            isConsentGranted: { [consent] in consent.get },
            configuration: .init(onDiagnostic: { [diagnostics] in diagnostics.add("\($0.kind.rawValue) \($0.host)") }),
            leaveTracker: tracker,
        )
    }

    // MARK: Driving

    func connect() async throws -> Channel {
        let received = group.next().makePromise(of: Void.self)
        let count = downstreams.all.count
        let client = try await ClientBootstrap(group: group).channelInitializer { [self] channel in
            channels.add(channel)
            return channel.pipeline.addHandler(LeaveClient(received: received, end: Self.body))
        }.connect(to: XCTUnwrap(proxyAddress)).get()
        self.client = client
        self.received = received.futureResult
        try await expectTrue(eventually { self.downstreams.all.count == count + 1 })
        return client
    }

    private var received: EventLoopFuture<Void>?

    func send() async throws {
        let text = "POST /search HTTP/1.1\r\nHost: api.example.com\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(Self.body.utf8.count)\r\n\r\n\(Self.body)"
        try await XCTUnwrap(client).writeAndFlush(ByteBuffer(string: text)).get()
    }

    /// Returns once the client received the whole response and `response.onLeave` is running.
    func exchange(originCloses closes: Bool) async throws -> Channel {
        originCloses.set(closes)
        let running = started
        let client = try await connect()
        try await send()
        try await XCTUnwrap(received).get()
        try await expectTrue(eventually { self.started == running + 1 })
        return client
    }

    /// Fired like `LocalHTTPProxy.stop()` does, at the connection that was accepted last.
    func abort() async throws {
        let channel = try XCTUnwrap(downstreams.all.last)
        try await channel.eventLoop.submit { channel.pipeline.fireUserInboundEventTriggered(HTTPHookAbort()) }.get()
    }

    // MARK: Observing

    private var started: Int {
        processor.events.matching(prefix: "started").count
    }

    var completions: Int {
        processor.events.matching(prefix: "completed").count
    }

    var cancellations: Int {
        processor.events.matching(prefix: "cancelled").count
    }

    var isCancelled: Bool {
        cancellations > 0
    }

    func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// Both ends of the client connection closed, and the handlers of the proxy have been removed.
    func waitUntilClosed(_ client: Channel) async throws {
        let downstream = try XCTUnwrap(downstreams.all.last)
        try await expectTrue(eventually { !client.isActive && !downstream.isActive }, "the connection must close")
        try await group.next().submit {}.get()
        try await Task.sleep(for: .milliseconds(20))
    }

    func assertLeaveCompletes(file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertFalse(isCancelled, "an ordinary close must not cancel response.onLeave", file: file, line: line)
        processor.isLeaveHeld.set(false)
        let isDone = try await eventually { self.completions == 1 }
        XCTAssertTrue(isDone, file: file, line: line)
        XCTAssertFalse(isCancelled, file: file, line: line)
        XCTAssertEqual(diagnostics.matching(prefix: "rejectedBusy"), [], file: file, line: line)
    }
}

/// Holds every `response.onLeave` on its own until it is cancelled or the test lets all of them finish.
@available(macOS 14, iOS 17, *)
final class LeaveProcessor: HTTPPluginProcessing {
    let events = Recorder()
    let isActive = Flag(true)
    let isLeaveHeld = Flag(true)
    let isRequestLeaveHeld = Flag(false)
    private let checks = Counter()

    func matches(_: HTTPPluginRequest) -> Bool {
        checks.reset()
        return true
    }

    func isAuthorized() async -> Bool {
        checks.increment()
        // The first two belong to `request.onEnter`.
        if isRequestLeaveHeld.get, checks.count > 2 {
            events.add("request leave waits")
            guard await wait(while: isRequestLeaveHeld) else {
                events.add("request leave refused")
                return false
            }
        }
        return isActive.get
    }

    func process(_ phase: HTTPPluginPhase, request _: HTTPPluginRequest, response _: HTTPPluginResponse?) async throws -> Data? {
        guard phase == .responseLeave else { return nil }
        events.add("started")
        guard await wait(while: isLeaveHeld) else {
            events.add("cancelled")
            throw CancellationError()
        }
        events.add("completed")
        return nil
    }

    private func wait(while flag: Flag) async -> Bool {
        while flag.get, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
        }
        return !Task.isCancelled
    }
}

private final class ChannelList: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [Channel] = []

    var all: [Channel] {
        lock.withLock { channels }
    }

    func add(_ channel: Channel) {
        lock.withLock { channels.append(channel) }
    }

    func closeAll() async {
        for channel in all.reversed() {
            try? await channel.close().get()
        }
    }
}

private final class LeaveOrigin: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = ByteBuffer
    private let requests: Counter
    private let closes: Flag
    private let isSilent: Flag

    init(requests: Counter, closes: Flag, isSilent: Flag) {
        self.requests = requests
        self.closes = closes
        self.isSilent = isSilent
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        requests.increment()
        guard !isSilent.get else { return }
        let (closes, channel) = (closes.get, context.channel)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: \(closes ? "close" : "keep-alive")\r\n\r\n"
        let written = context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: head + #"{"ok":true}"#)))
        if closes {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }
}

private final class LeaveClient: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let received: EventLoopPromise<Void>
    private let end: String
    private var text = ""

    init(received: EventLoopPromise<Void>, end: String) {
        self.received = received
        self.end = end
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        text += String(buffer: unwrapInboundIn(data))
        if text.hasSuffix(end) {
            received.succeed(())
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        received.fail(ChannelError.ioOnClosedChannel)
        context.fireChannelInactive()
    }
}
