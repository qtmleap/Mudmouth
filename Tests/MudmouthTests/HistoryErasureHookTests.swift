//
//  HistoryErasureHookTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOEmbedded
import NIOHTTP1
import os
import SwiftData
import XCTest

/// A request can wait inside the hook handler, before the recorder is told that it was forwarded. Erasing the history
/// meanwhile covers it too.
public final class HistoryErasureHookTests: XCTestCase {
    func testARequestHeldByAHookIsCoveredByAnErasure() async throws {
        let rig = try await makeRig()
        try await rig.send(.head(requestHead("/held")), .body(.init(string: "{}")), .end(nil))
        try await rig.wait { rig.processor.isHolding }
        try await rig.eraseHistory()
        rig.processor.release()
        try await rig.finishExchanges(1)
        XCTAssertEqual(try rig.paths(), [])
        try await assertTheNextRequestIsSaved(rig)
    }

    func testARequestWaitingForTheRestOfItsBodyIsCoveredByAnErasure() async throws {
        let rig = try await makeRig()
        try await rig.send(.head(requestHead("/partial")), .body(.init(string: "{")))
        try await rig.eraseHistory()
        try await rig.send(.body(.init(string: "}")), .end(nil))
        try await rig.finishExchanges(1)
        XCTAssertEqual(try rig.paths(), [])
        try await assertTheNextRequestIsSaved(rig)
    }

    /// The second request needs no hook, and is only queued because the first one is held. The last one arrives after the
    /// erasure, although the ones before it are still waiting.
    func testARequestQueuedBehindAHeldOneIsCoveredOnlyWhenItArrivedBeforeTheErasure() async throws {
        let rig = try await makeRig()
        try await rig.send(.head(requestHead("/held")), .body(.init(string: "{}")), .end(nil))
        try await rig.wait { rig.processor.isHolding }
        try await rig.send(.head(requestHead("/queued", method: .GET)), .end(nil))
        try await rig.eraseHistory()
        try await rig.send(.head(requestHead("/later", method: .GET)), .end(nil))
        rig.processor.release()
        try await rig.finishExchanges(3)
        XCTAssertEqual(try rig.paths(), ["/later"])
    }

    func testAHeldRequestIsSavedWithoutAnErasure() async throws {
        let rig = try await makeRig()
        try await rig.send(.head(requestHead("/held")), .body(.init(string: "{}")), .end(nil))
        try await rig.wait { rig.processor.isHolding }
        rig.processor.release()
        try await rig.finishExchanges(1)
        XCTAssertEqual(try rig.paths(), ["/held"])
    }

    // MARK: - Helpers

    private struct Rig {
        let channel: NIOAsyncTestingChannel
        let processor: HoldingProcessor
        let forwardedEnds: OSAllocatedUnfairLock<Int>
        let defaults: UserDefaults
        let container: ModelContainer
        let store: RecordStore
        let epochURL: URL

        func send(_ parts: HTTPServerRequestPart...) async throws {
            for part in parts {
                try await channel.writeInbound(part)
            }
        }

        /// Nothing may have reached the recorder yet, or this would not test what the hook handler holds back.
        func eraseHistory() async throws {
            await channel.testingEventLoop.run()
            XCTAssertEqual(forwardedEnds.withLock { $0 }, 0)
            try HistoryErasureEpoch.advance(epochURL: epochURL)
        }

        /// Erased or not, the requests are forwarded and answered, and nothing counts as lost.
        func finishExchanges(_ count: Int) async throws {
            try await wait { forwardedEnds.withLock { $0 } == count }
            for _ in 0 ..< count {
                try await channel.writeOutbound(HTTPClientResponsePart.head(.init(version: .http1_1, status: .ok)))
                try await channel.writeOutbound(HTTPClientResponsePart.end(nil))
            }
            forwardedEnds.withLock { $0 = 0 }
            // Waits for the queue of the store too.
            XCTAssertFalse(store.hasPendingChanges)
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 0)
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: defaults))
        }

        func wait(until isDone: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !isDone() {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(5))
                await channel.testingEventLoop.run()
            }
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    private func assertTheNextRequestIsSaved(_ rig: Rig) async throws {
        try await rig.send(.head(requestHead("/new")), .body(.init(string: "{}")), .end(nil))
        try await rig.finishExchanges(1)
        XCTAssertEqual(try rig.paths(), ["/new"])
    }

    private func makeRig() async throws -> Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let (lockURL, epochURL) = (directory.appendingPathComponent("test.lock"), directory.appendingPathComponent("epoch.json"))
        let stores = RecordStoreProvider(defaults: defaults, open: { container }, lockURL: lockURL, epochURL: epochURL)
        let store = try XCTUnwrap(stores.storeOrFlag())
        let processor = HoldingProcessor()
        let forwardedEnds = OSAllocatedUnfairLock(initialState: 0)
        let channel = NIOAsyncTestingChannel()
        try await channel.testingEventLoop.executeInContext {
            let recorder = ProxyRecorder(options: [.init(host: "example.com", paths: [], notify: false)], stores: stores) { true }
            try channel.pipeline.syncOperations.addHandlers([
                HTTPHookHandler(authority: .init(host: "example.com"), processor: processor, observer: recorder),
                UpstreamSink(forwardedEnds: forwardedEnds),
            ])
        }
        try await channel.connect(to: .init(ipAddress: "127.0.0.1", port: 443)).get()
        addTeardownBlock {
            processor.release()
            _ = try? await channel.finish(acceptAlreadyClosed: true)
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return .init(
            channel: channel, processor: processor, forwardedEnds: forwardedEnds, defaults: defaults, container: container, store: store,
            epochURL: epochURL,
        )
    }

    private func requestHead(_ path: String, method: HTTPMethod = .POST) -> HTTPRequestHead {
        var head = HTTPRequestHead(version: .http1_1, method: method, uri: path, headers: ["Host": "example.com"])
        if method == .POST {
            head.headers.add(contentsOf: [("Content-Type", "application/json"), ("Content-Length", "2")])
        }
        return head
    }
}

/// Holds the requests for `/held` before they are forwarded, until it is released.
private final class HoldingProcessor: HTTPPluginProcessing {
    private struct State {
        var isHolding = false
        var isReleased = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isHolding: Bool {
        state.withLock { $0.isHolding }
    }

    func release() {
        state.withLock { $0.isReleased = true }
    }

    func matches(_: HTTPPluginRequest) -> Bool {
        true
    }

    func isAuthorized() async -> Bool {
        true
    }

    func process(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response _: HTTPPluginResponse?) async throws -> Data? {
        guard phase == .requestEnter, request.path == "/held" else { return nil }
        state.withLock { $0.isHolding = true }
        while !state.withLock({ $0.isReleased }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

/// Stands in for the connection to the server, and counts the requests that were forwarded completely.
private final class UpstreamSink: ChannelInboundHandler {
    typealias InboundIn = HTTPClientRequestPart

    private let forwardedEnds: OSAllocatedUnfairLock<Int>

    init(forwardedEnds: OSAllocatedUnfairLock<Int>) {
        self.forwardedEnds = forwardedEnds
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        if case .end = unwrapInboundIn(data) {
            forwardedEnds.withLock { $0 += 1 }
        }
    }

    func userInboundEventTriggered(context _: ChannelHandlerContext, event: Any) {
        guard let write = event as? HTTPHookUpstreamWrite, case .end = write.part else { return }
        write.promise?.succeed(())
        forwardedEnds.withLock { $0 += 1 }
    }
}
