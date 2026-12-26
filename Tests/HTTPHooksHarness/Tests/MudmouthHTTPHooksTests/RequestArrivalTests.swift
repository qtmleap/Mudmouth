//
//  RequestArrivalTests.swift
//  MudmouthHTTPHooksTests
//
//  The observer sees a request when it arrives, before it waits for anything, and gets its own result back later.
//

import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import XCTest

@available(macOS 14, iOS 17, *)
final class RequestArrivalTests: XCTestCase {
    func testAStreamedRequestArrivesBeforeItIsForwarded() async throws {
        let recorder = Recorder()
        try await Rig.run(installProcessor: false, observer: ArrivalObserver(recorder: recorder)) { rig in
            try await rig.sendPost(uri: "/a")
            try await rig.sendPost(uri: "/b")
            XCTAssertEqual(recorder.matching(prefix: ""), ["arrived /a", "head /a 1", "arrived /b", "head /b 2"])
        }
    }

    func testARequestArrivesBeforeItsBodyIsCollected() async throws {
        let recorder = Recorder()
        try await Rig.run(observer: ArrivalObserver(recorder: recorder)) { rig in
            try await rig.sendRequest(.head(Fixture.requestHead(uri: "/a", contentLength: 12)))
            XCTAssertEqual(recorder.matching(prefix: ""), ["arrived /a"])
            // Not JSON after all, so the original is replayed without running the hook.
            try await rig.sendRequest(.body(Fixture.buffer("not JSON....")), .end(nil))
            _ = try await rig.waitUpstream(3)
            XCTAssertEqual(recorder.matching(prefix: ""), ["arrived /a", "head /a 1"])
        }
    }

    /// The second request is queued while the hook of the first one runs, so it has not even been matched yet.
    func testQueuedRequestsArriveBeforeTheHookOfAnEarlierOneFinishes() async throws {
        let recorder = Recorder()
        try await Rig.run(observer: ArrivalObserver(recorder: recorder)) { rig in
            rig.processor.gate(.requestEnter)
            try await rig.sendPost(uri: "/a")
            try await expectTrue(rig.waitForPhase(.requestEnter))
            try await rig.sendPost(uri: "/b")
            try await rig.sendRequest(.head(Fixture.requestHead(.GET, uri: "/c", contentLength: nil)), .end(nil))
            XCTAssertEqual(recorder.matching(prefix: ""), ["arrived /a", "arrived /b", "arrived /c"])

            rig.processor.releaseGate(.requestEnter)
            _ = try await rig.waitUpstream(8)
            XCTAssertEqual(recorder.matching(prefix: "head"), ["head /a 1", "head /b 2", "head /c 3"])
        }
    }

    /// It arrives like any other request, but is never forwarded.
    func testARefusedRequestOnlyArrives() async throws {
        let recorder = Recorder()
        try await Rig.run(observer: ArrivalObserver(recorder: recorder)) { rig in
            let upgrade = Fixture.requestHead(
                .GET, uri: "/socket", contentType: nil, contentLength: nil, extra: [("Connection", "Upgrade"), ("Upgrade", "websocket")],
            )
            try await rig.sendRequest(.head(upgrade))
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(recorder.matching(prefix: ""), ["arrived /socket"])
        }
    }
}

/// Numbers the requests as they arrive.
private final class ArrivalObserver: HTTPExchangeObserving {
    private let recorder: Recorder
    private var count = 0

    init(recorder: Recorder) {
        self.recorder = recorder
    }

    func requestArrived(_ head: HTTPRequestHead) -> (any Sendable)? {
        recorder.add("arrived \(head.uri)")
        count += 1
        return count
    }

    func requestHead(_: HTTPRequestHead) {
        XCTFail("The arrival must be passed on")
    }

    func requestHead(_ head: HTTPRequestHead, arrival: (any Sendable)?) {
        recorder.add("head \(head.uri) \(arrival as? Int ?? 0)")
    }

    func requestBody(_: ByteBuffer) {}
    func responseHead(_: HTTPResponseHead) {}
    func responseBody(_: ByteBuffer) {}
    func responseEnd() {}
}
