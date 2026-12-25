//
//  FailedExchangeTests.swift
//  MudmouthHTTPHooksTests
//
//  Exchanges that end without a complete response are reported once each, by the authenticated host only.
//

import MudmouthHTTPHooks
import NIOCore
import NIOEmbedded
import NIOHTTP1
import XCTest

@available(macOS 14, iOS 17, *)
final class FailedExchangeTests: XCTestCase {
    private let aborted = "obs:failed api.example.com aborted"
    private let reset = "obs:failed api.example.com upstream_reset"
    private let unsupportedUpgrade = "obs:failed api.example.com unsupported_upgrade"

    private func failures(_ rig: Rig) -> [String] {
        rig.recorder.matching(prefix: "obs:failed")
    }

    private func sendGet(_ rig: Rig, uri: String = "/secret") async throws {
        try await rig.sendRequest(
            .head(Fixture.requestHead(.GET, uri: uri, hostHeader: "evil.example.com", contentType: nil, contentLength: nil)), .end(nil),
        )
    }

    func testCompleteExchangeReportsNoFailure() async throws {
        try await Rig.run { rig in
            try await rig.sendPost()
            _ = try await rig.waitUpstream(3)
            try await rig.sendJSONResponse(Fixture.json)
            _ = try await rig.waitDownstream(3)
            try await rig.upstream.close().get()
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(failures(rig), [])
        }
    }

    func testUpstreamCloseReportsEveryUnfinishedExchange() async throws {
        try await Rig.run(installProcessor: false) { rig in
            for uri in ["/1", "/2", "/3"] {
                try await sendGet(rig, uri: uri)
            }
            // The first is complete, the second is cut off and the third has no response at all.
            try await rig.sendJSONResponse(Fixture.json)
            try await rig.sendResponse(.head(Fixture.responseHead(contentLength: 100)), .body(Fixture.buffer("partial")))
            try await rig.upstream.close().get()
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(failures(rig), [reset, reset])
        }
    }

    func testUpstreamCloseWhileAResponseHookRunsReportsOnlyTheMissingOne() async throws {
        try await Rig.run(configure: { $0.gate(.responseEnter) }) { rig in
            try await rig.sendPost()
            _ = try await rig.waitUpstream(3)
            try await sendGet(rig)
            try await rig.sendJSONResponse(Fixture.json)
            try await expectTrue(rig.waitForPhase(.responseEnter))
            try await rig.upstream.close().get()
            XCTAssertEqual(failures(rig), [])
            rig.processor.releaseGate(.responseEnter)
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(failures(rig), [reset])
        }
    }

    func testAdministrativeAbortAndRevocationReportAborted() async throws {
        try await Rig.run(installProcessor: false) { rig in
            try await sendGet(rig)
            let done = rig.loop.submit { rig.downstream.pipeline.fireUserInboundEventTriggered(HTTPHookAbort()) }
            await rig.loop.run()
            try await done.get()
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(failures(rig), [aborted])
        }
        // Whether a failure may be kept after a revocation is up to the observer.
        try await Rig.run(installProcessor: false) { rig in
            try await sendGet(rig)
            rig.consent.set(false)
            try await sendGet(rig)
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(failures(rig), [aborted])
        }
    }

    /// A request still held by its hook was never forwarded, but the client waited for its response all the same.
    func testClientDisconnectReportsAborted() async throws {
        try await Rig.run(configure: { $0.gate(.requestEnter) }) { rig in
            try await rig.sendPost()
            try await expectTrue(rig.waitForPhase(.requestEnter))
            let done = rig.loop.submit { rig.downstream.pipeline.fireChannelInactive() }
            await rig.loop.run()
            try await done.get()
            XCTAssertEqual(failures(rig), [aborted])
        }
    }

    private func sendUpgrade(_ rig: Rig) async throws {
        try await rig.sendRequest(
            .head(Fixture.requestHead(.GET, uri: "/socket", hostHeader: "evil.example.com", contentType: nil, contentLength: nil,
                                      extra: [("Connection", "Upgrade"), ("Upgrade", "websocket")])),
            .end(nil),
        )
    }

    private func refusals(_ rig: Rig) -> Int {
        rig.sentDownstream.count {
            if case .responseHead(501, _) = $0 {
                true
            } else {
                false
            }
        }
    }

    func testRefusedUpgradeIsReportedOnce() async throws {
        for processor in [false, true] {
            try await Rig.run(installProcessor: processor) { rig in
                try await sendUpgrade(rig)
                _ = try await rig.waitDownstream(2)
                try await expectTrue(rig.waitForClose())
                XCTAssertEqual(refusals(rig), 1)
                XCTAssertEqual(rig.sentUpstream, [])
                XCTAssertEqual(rig.recorder.matching(prefix: "obs:"), [unsupportedUpgrade])
            }
        }
    }

    /// Observers give up all outstanding exchanges on a failure, so an earlier one must be complete before the report.
    func testRefusedUpgradeIsReportedAfterTheEarlierExchange() async throws {
        try await Rig.run(installProcessor: false) { rig in
            try await sendGet(rig)
            try await sendUpgrade(rig)
            XCTAssertEqual(failures(rig), [])
            try await rig.sendJSONResponse(Fixture.json)
            _ = try await rig.waitDownstream(5)
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(refusals(rig), 1)
            XCTAssertEqual(failures(rig), [unsupportedUpgrade])
            XCTAssertEqual(Array(rig.recorder.matching(prefix: "obs:").suffix(2)), ["obs:res-end", unsupportedUpgrade])
        }
    }

    /// The connection ends before the 501 could be written, but the upgrade was refused all the same.
    func testUpgradeWaitingForAnEarlierResponseIsReportedWhenTheServerCloses() async throws {
        try await Rig.run(installProcessor: false) { rig in
            try await sendGet(rig)
            try await sendUpgrade(rig)
            try await rig.upstream.close().get()
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(refusals(rig), 0)
            XCTAssertEqual(failures(rig), [reset, unsupportedUpgrade])
        }
    }

    /// A nested CONNECT is refused the same way, but it is not an upgrade.
    func testRefusedNestedConnectIsNotReportedAsUpgrade() async throws {
        try await Rig.run(installProcessor: false) { rig in
            try await rig.sendRequest(.head(Fixture.requestHead(.CONNECT, uri: "nested.example.com:443", contentType: nil, contentLength: nil)))
            _ = try await rig.waitDownstream(2)
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(refusals(rig), 1)
            XCTAssertEqual(failures(rig), [])
        }
    }

    /// A failed TLS handshake already explained why the connection ended, so its requests are not reported as well.
    func testExchangesAreNotReportedAfterTheFailureOfTheConnection() throws {
        let authority = HTTPHookAuthority(host: "api.example.com")
        let recorder = Recorder()
        let hook = HTTPHookHandler(authority: authority, processor: nil, observer: RecordingObserver(recorder: recorder))
        let channel = EmbeddedChannel(handler: hook)
        let request = Fixture.requestHead(.GET, uri: "/", hostHeader: "api.example.com", contentType: nil, contentLength: nil)
        try channel.writeInbound(HTTPServerRequestPart.head(request))
        authority.failureReported()
        _ = try channel.finish(acceptAlreadyClosed: true)
        XCTAssertEqual(recorder.matching(prefix: "obs:failed"), [])
    }

    /// Existing observers need not implement the callback.
    func testReportingIsOptional() {
        final class Minimal: HTTPExchangeObserving {
            func requestHead(_: HTTPRequestHead) {}
            func requestBody(_: ByteBuffer) {}
            func responseHead(_: HTTPResponseHead) {}
            func responseBody(_: ByteBuffer) {}
            func responseEnd() {}
        }
        Minimal().exchangeFailed(host: "api.example.com", reason: HTTPExchangeFailureReason.aborted.rawValue)
        XCTAssertEqual(HTTPExchangeFailureReason.allCases.map(\.rawValue), [
            "aborted", "upstream_reset", "upstream_502", "upstream_504", "tls_client_rejected", "tls_upstream_failed",
            "unsupported_upgrade",
        ])
    }
}
