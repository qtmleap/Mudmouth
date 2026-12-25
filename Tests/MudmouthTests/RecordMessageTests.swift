//
//  RecordMessageTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import Gzip
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import XCTest

@MainActor
public final class RecordMessageTests: XCTestCase {
    // MARK: - Ordered headers

    func testOrderedHeadersKeepOrderCaseAndRepeatedNames() {
        let headers: HTTPHeaders = ["Host": "example.com", "X-Z": "1", "accept": "a", "X-A": "2", "Accept": "b"]
        let expected = [
            HeaderField(name: "Host", value: "example.com"), HeaderField(name: "X-Z", value: "1"),
            HeaderField(name: "accept", value: "a"), HeaderField(name: "X-A", value: "2"), HeaderField(name: "Accept", value: "b"),
        ]
        XCTAssertEqual(makeRequest(headers).orderedHeaders, expected)
        XCTAssertEqual(makeResponse(headers).orderedHeaders, expected)
    }

    func testRecordsWithoutRawHeadersFallBackToSortedHeaders() {
        let request = makeRequest(["Host": "example.com", "B": "2", "A": "1"])
        let response = makeResponse(["B": "2", "A": "1"])
        for raw in [nil, Data("broken".utf8)] {
            request.rawHeadersData = raw
            response.rawHeadersData = raw
            XCTAssertEqual(request.orderedHeaders.map(\.name), ["A", "B", "Host"])
            XCTAssertEqual(response.orderedHeaders, [HeaderField(name: "A", value: "1"), HeaderField(name: "B", value: "2")])
        }
    }

    // MARK: - Set-Cookie

    private static let setCookies: HTTPHeaders = [
        "Set-Cookie": "session=a=b==; Path=/; Domain=example.com; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Max-Age=60",
        "set-cookie": "theme=dark; secure; HTTPONLY; samesite=Lax; Priority=High; Partitioned",
        "SET-COOKIE": "empty=;path=/x",
    ]

    func testEachSetCookieHeaderIsParsedWithoutItsAttributes() {
        let expected = ["empty": "", "session": "a=b==", "theme": "dark"]
        let response = makeResponse(Self.setCookies)
        XCTAssertEqual(pairs(response.cookies), expected)
        // Records of older versions only have the merged value.
        response.rawHeadersData = nil
        XCTAssertEqual(pairs(response.cookies), expected)
    }

    func testCookieMayBeNamedLikeAnAttribute() {
        XCTAssertEqual(pairs(makeResponse(["Set-Cookie": "path=1; Path=/"]).cookies), ["path": "1"])
    }

    func testMergedLegacyCookiesOfTheSameHeaderNameAreAllFound() {
        let response = makeResponse(["Set-Cookie": "a=1; Path=/; Secure", "Set-Cookie": "b=2; HttpOnly"])
        response.rawHeadersData = nil
        XCTAssertEqual(pairs(response.cookies), ["a": "1", "b": "2"])
    }

    // MARK: - Truncation flag

    func testTruncationIsFlaggedOnlyWhenBytesAreDropped() {
        let request = makeRequest()
        let response = makeResponse()
        let full = ByteBuffer(repeating: 0x61, count: HTTP.maxRecordedBodySize)
        for buffer in [full, ByteBuffer()] {
            request.add(buffer)
            response.add(buffer)
            XCTAssertFalse(request.isBodyTruncated)
            XCTAssertFalse(response.isBodyTruncated)
        }
        request.add(ByteBuffer(string: "b"))
        response.add(ByteBuffer(string: "b"))
        XCTAssertTrue(request.isBodyTruncated)
        XCTAssertTrue(response.isBodyTruncated)

        let single = makeResponse()
        single.add(ByteBuffer(repeating: 0x61, count: HTTP.maxRecordedBodySize + 1))
        XCTAssertTrue(single.isBodyTruncated)
    }

    // MARK: - Bounded body

    func testUncompressedBodyIsCapped() {
        let response = makeResponse()
        XCTAssertNil(response.boundedBodyData())
        response.data = Data("hello".utf8)
        XCTAssertEqual(response.boundedBodyData(), Data("hello".utf8))
        XCTAssertEqual(response.boundedBodyData(maxBytes: 2), Data("he".utf8))
        XCTAssertEqual(response.boundedBodyData(maxBytes: 0), Data())
    }

    func testGzipBodyIsDecodedUpToTheCap() throws {
        let plain = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let request = makeRequest(["Host": "example.com", "Content-Encoding": "gzip"])
        request.data = try plain.gzipped()
        XCTAssertEqual(request.boundedBodyData(), plain)
        XCTAssertEqual(request.body, plain)
        for cap in [1, 65_536, 65_537, plain.count - 1, plain.count] {
            XCTAssertEqual(request.boundedBodyData(maxBytes: cap), plain.prefix(cap), "cap \(cap)")
        }
        // Several members are one body.
        request.data = try Data("ab".utf8).gzipped() + Data("cd".utf8).gzipped()
        XCTAssertEqual(request.body, Data("abcd".utf8))
    }

    func testGzipBombIsCappedAlsoByBody() throws {
        let response = makeResponse(["Content-Encoding": "gzip"])
        response.data = try Data(count: 32 * 1_024 * 1_024).gzipped()
        XCTAssertLessThan(try XCTUnwrap(response.data).count, 64 * 1_024)
        XCTAssertEqual(response.boundedBodyData()?.count, 4 * 1_024 * 1_024)
        XCTAssertEqual(response.body?.count, 4 * 1_024 * 1_024)
    }

    func testCutOffGzipYieldsItsPrefixAndCorruptGzipNothing() throws {
        // Incompressible enough that cutting the stream leaves complete blocks behind.
        var generator = SystemRandomNumberGenerator()
        let plain = Data((0 ..< 200_000).map { _ in UInt8.random(in: 0 ... 255, using: &generator) })
        let response = makeResponse(["Content-Encoding": "gzip"])
        response.data = try plain.gzipped().prefix(150_000)
        let decoded = try XCTUnwrap(response.boundedBodyData())
        XCTAssertGreaterThan(decoded.count, 100_000)
        XCTAssertEqual(decoded, plain.prefix(decoded.count))

        response.data = Data("not gzip at all".utf8)
        XCTAssertNil(response.boundedBodyData())
        response.data = Data()
        XCTAssertEqual(response.boundedBodyData(), Data())
    }

    // MARK: - Helpers

    private func pairs(_ parameters: HTTP.Parameters) -> [String: String] {
        Dictionary(uniqueKeysWithValues: parameters.values.map { ($0.key, $0.value) })
    }

    private func makeRequest(_ headers: HTTPHeaders = ["Host": "example.com"]) -> HTTP.Request {
        .init(head: .init(version: .http1_1, method: .GET, uri: "/", headers: headers))
    }

    private func makeResponse(_ headers: HTTPHeaders = [:]) -> HTTP.Response {
        .init(head: .init(version: .http1_1, status: .ok, headers: headers))
    }
}
