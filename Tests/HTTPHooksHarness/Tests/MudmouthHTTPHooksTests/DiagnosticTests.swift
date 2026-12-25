//
//  DiagnosticTests.swift
//  MudmouthHTTPHooksTests
//
//  Outcomes reported for matched exchanges, and the cases that must stay silent.
//

import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import XCTest

@available(macOS 14, iOS 17, *)
final class DiagnosticTests: XCTestCase {
    private final class Diagnostics: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [HTTPHookDiagnostic] = []

        func add(_ value: HTTPHookDiagnostic) {
            lock.withLock { values.append(value) }
        }

        var all: [HTTPHookDiagnostic] {
            lock.withLock { values }
        }

        var kinds: [HTTPHookDiagnostic.Kind] {
            all.map(\.kind)
        }
    }

    private func run(
        limits: HTTPHookLimits = .init(), configure: (FakeProcessor) -> Void = { _ in },
        _ body: (Rig, Diagnostics) async throws -> Void,
    ) async throws {
        let diagnostics = Diagnostics()
        try await Rig.run(limits: limits, onDiagnostic: { diagnostics.add($0) }, configure: configure) { rig in
            try await body(rig, diagnostics)
        }
    }

    // MARK: Executed and failed

    func testBothEnterHooksReportExecutedOnceWithTheAuthorityHost() async throws {
        try await run { rig, diagnostics in
            // The Host header is untrusted and must not be what is reported.
            try await rig.sendRequest(
                .head(Fixture.requestHead(hostHeader: "evil.example.com", contentLength: Fixture.json.utf8.count)),
                .body(Fixture.buffer(Fixture.json)), .end(nil),
            )
            _ = try await rig.waitUpstream(3)
            try await rig.sendJSONResponse(Fixture.json)
            _ = try await rig.waitDownstream(3)
            try await expectTrue(rig.waitForPhase(.responseLeave))
            try await rig.quiet()
            let executed = HTTPHookDiagnostic(host: "api.example.com", kind: .executed)
            XCTAssertEqual(diagnostics.all, [executed, executed])
        }
    }

    func testThrowingHooksReportFailedAndForwardTheOriginal() async throws {
        try await run(configure: {
            $0.setResult(.requestEnter, .failure(TestError.boom))
            $0.setResult(.requestLeave, .failure(TestError.boom))
        }) { rig, diagnostics in
            try await rig.sendPost()
            let sent = try await rig.waitUpstream(3)
            XCTAssertEqual(sent[1], .body(Fixture.json))
            try await expectTrue(rig.eventually { diagnostics.all.count >= 2 })
            try await rig.quiet()
            XCTAssertEqual(diagnostics.kinds, [.failed, .failed])
        }
    }

    func testReplacementThatCannotBeAppliedReportsFailed() async throws {
        try await run(configure: { $0.setResult(.requestEnter, .success(Data("not json".utf8))) }) { rig, diagnostics in
            try await rig.sendPost()
            let sent = try await rig.waitUpstream(3)
            XCTAssertEqual(sent[1], .body(Fixture.json))
            XCTAssertEqual(diagnostics.kinds, [.failed])
        }
        try await run(configure: { $0.setResult(.requestEnter, .success(Data(Fixture.mutated.utf8))) }) { rig, diagnostics in
            try await rig.sendPost()
            let sent = try await rig.waitUpstream(3)
            XCTAssertEqual(sent[1], .body(Fixture.mutated))
            XCTAssertEqual(diagnostics.kinds, [.executed])
        }
    }

    // MARK: Timeout and capacity

    func testStalledHooksReportTimedOutOnce() async throws {
        try await run(configure: {
            $0.gate(.requestEnter)
            $0.gate(.responseEnter)
        }) { rig, diagnostics in
            try await rig.sendPost()
            try await expectTrue(rig.waitForPhase(.requestEnter))
            await rig.loop.advanceTime(by: .seconds(5))
            _ = try await rig.waitUpstream(3)
            XCTAssertEqual(diagnostics.kinds, [.timedOut])

            try await rig.sendJSONResponse(Fixture.json)
            try await expectTrue(rig.waitForPhase(.responseEnter))
            await rig.loop.advanceTime(by: .seconds(5))
            _ = try await rig.waitDownstream(3)
            try await rig.quiet()
            XCTAssertEqual(diagnostics.kinds, [.timedOut, .timedOut])
        }
    }

    func testPipeliningBeyondTheLimitReportsBusyOnlyForMatchedRequests() async throws {
        let limits = HTTPHookLimits(pipelinedExchanges: 1)
        try await run(limits: limits, configure: { $0.matcher = { $0.path == "/search" } }) { rig, diagnostics in
            try await rig.sendPost()
            _ = try await rig.waitUpstream(3)
            XCTAssertEqual(diagnostics.kinds, [.executed])
            try await rig.sendPost(uri: "/other")
            try await rig.sendPost()
            _ = try await rig.waitUpstream(9)
            try await rig.quiet()
            XCTAssertEqual(diagnostics.kinds, [.executed, .rejectedBusy])
            XCTAssertEqual(rig.processor.calls(.requestEnter).count, 1)
        }
    }

    func testQueueOverflowReportsBusy() async throws {
        try await run(limits: HTTPHookLimits(queuedParts: 2), configure: { $0.gate(.requestEnter) }) { rig, diagnostics in
            try await rig.sendPost()
            try await expectTrue(rig.waitForPhase(.requestEnter))
            try await rig.sendPost(uri: "/second")
            try await expectTrue(rig.eventually { diagnostics.kinds.contains(.rejectedBusy) })
            XCTAssertEqual(diagnostics.kinds.first, .rejectedBusy)
            XCTAssertFalse(diagnostics.kinds.contains(.timedOut))
        }
    }

    // MARK: Skipped bodies

    func testSkippedRequestBodiesReportTheReason() async throws {
        let size = Fixture.json.utf8.count
        let cases: [(HTTPRequestHead, String, HTTPHookDiagnostic.Kind)] = [
            (Fixture.requestHead(contentLength: size, extra: [("Content-Encoding", "gzip")]), Fixture.json, .skippedCompressed),
            (Fixture.requestHead(contentType: "text/plain", contentLength: size), Fixture.json, .skippedNonJSON),
            (Fixture.requestHead(contentLength: 3), "{a}", .skippedNonJSON),
            (Fixture.requestHead(contentLength: 24 * 1024 + 1), String(repeating: "1", count: 24 * 1024 + 1), .skippedBodyTooLarge),
            (Fixture.chunkedRequestHead(), String(repeating: "1", count: 24 * 1024 + 1), .skippedBodyTooLarge),
        ]
        for (head, body, kind) in cases {
            try await run { rig, diagnostics in
                try await rig.sendRequest(.head(head), .body(Fixture.buffer(body)), .end(nil))
                let sent = try await rig.waitUpstream(3)
                XCTAssertEqual(sent[1], .body(body))
                try await rig.quiet()
                XCTAssertEqual(diagnostics.kinds, [kind])
            }
        }
    }

    func testSkippedResponseBodiesReportTheReason() async throws {
        let size = Fixture.json.utf8.count
        let cases: [(HTTPResponseHead, String, HTTPHookDiagnostic.Kind)] = [
            (Fixture.responseHead(contentLength: size, extra: [("Content-Encoding", "br")]), Fixture.json, .skippedCompressed),
            (Fixture.responseHead(contentType: "text/html", contentLength: size), Fixture.json, .skippedNonJSON),
            (Fixture.responseHead(contentLength: 24 * 1024 + 1), String(repeating: "1", count: 24 * 1024 + 1), .skippedBodyTooLarge),
        ]
        for (head, body, kind) in cases {
            try await run { rig, diagnostics in
                try await rig.sendRequest(.head(Fixture.requestHead(.GET, contentType: nil, contentLength: nil)), .end(nil))
                _ = try await rig.waitUpstream(2)
                try await rig.sendResponse(.head(head), .body(Fixture.buffer(body)), .end(nil))
                _ = try await rig.waitDownstream(3)
                try await rig.quiet()
                XCTAssertEqual(diagnostics.kinds, [kind])
            }
        }
    }

    // MARK: Silence

    func testUnmatchedAndBodylessExchangesReportNothing() async throws {
        try await run(configure: { $0.matcher = { $0.method == "GET" } }) { rig, diagnostics in
            try await rig.sendRequest(
                .head(Fixture.requestHead(contentType: "text/plain", contentLength: 1)), .body(Fixture.buffer("x")), .end(nil),
            )
            try await rig.sendResponse(.head(Fixture.responseHead(contentType: "text/plain", contentLength: 1)), .body(Fixture.buffer("x")), .end(nil))
            try await rig.sendRequest(.head(Fixture.requestHead(.GET, contentType: nil, contentLength: nil)), .end(nil))
            try await rig.sendResponse(.head(Fixture.responseHead(.noContent, contentType: nil, contentLength: nil)), .end(nil))
            _ = try await rig.waitDownstream(5)
            try await rig.quiet()
            XCTAssertEqual(diagnostics.all, [])
        }
    }

    func testRevokedHookIsNotReportedAsExecuted() async throws {
        try await run(configure: { processor in
            processor.afterProcess = { [weak processor] _ in processor?.setAuthorized(false) }
        }) { rig, diagnostics in
            try await rig.sendPost()
            try await expectTrue(rig.waitForClose())
            XCTAssertEqual(diagnostics.all, [])
        }
    }

    func testDiagnosticEncodesOnlyHostAndKind() throws {
        let diagnostic = HTTPHookDiagnostic(host: "api.example.com", kind: .skippedBodyTooLarge)
        let data = try JSONEncoder().encode(diagnostic)
        XCTAssertEqual(
            try JSONDecoder().decode([String: String].self, from: data),
            ["host": "api.example.com", "kind": "skippedBodyTooLarge"],
        )
        XCTAssertEqual(try JSONDecoder().decode(HTTPHookDiagnostic.self, from: data), diagnostic)
    }
}
