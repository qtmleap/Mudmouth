//
//  RecordTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOHTTP1
import SwiftData
import XCTest

@MainActor
public final class RecordTests: XCTestCase {
    // MARK: - Cookies

    func testCookieSegmentsWithoutNameAreIgnored() {
        for header in ["=", " = ", "=value", ";", "; ;", ""] {
            XCTAssertEqual(pairs(makeRequest(cookie: header).cookies), [:], "Cookie: '\(header)'")
            XCTAssertEqual(pairs(makeResponse(setCookie: header).cookies), [:], "Set-Cookie: '\(header)'")
        }
        XCTAssertEqual(pairs(makeRequest(cookie: "a=1; =; b=2").cookies), ["a": "1", "b": "2"])
    }

    func testEmptyCookieValueStaysEmpty() {
        XCTAssertEqual(pairs(makeRequest(cookie: "iksm_session=").cookies), ["iksm_session": ""])
        XCTAssertEqual(
            pairs(makeResponse(setCookie: "iksm_session=; Path=/; HttpOnly").cookies),
            ["iksm_session": ""],
        )
    }

    func testNormalCookiesAreParsedAndSorted() {
        let cookies = makeRequest(cookie: "b=2; a=1; signed=x=y==; b=3").cookies
        XCTAssertEqual(cookies.values.map(\.key), ["a", "b", "signed"])
        XCTAssertEqual(pairs(cookies), ["a": "1", "b": "3", "signed": "x=y=="])
        XCTAssertEqual(
            pairs(makeResponse(setCookie: "iksm_session=abc; Path=/; Secure").cookies),
            ["iksm_session": "abc"],
        )
    }

    func testMissingCookieHeaderIsEmpty() {
        XCTAssertTrue(makeRequest().cookies.isEmpty)
        XCTAssertTrue(makeResponse().cookies.isEmpty)
    }

    // MARK: - Body limit

    func testSmallBodyIsRecordedCompletely() {
        let request = makeRequest()
        let response = makeResponse()
        XCTAssertNil(request.data)
        for chunk in ["hello ", "world"] {
            request.add(ByteBuffer(string: chunk))
            response.add(ByteBuffer(string: chunk))
        }
        XCTAssertEqual(request.data, Data("hello world".utf8))
        XCTAssertEqual(response.data, Data("hello world".utf8))
    }

    func testBodyIsTruncatedAtTheLimitAcrossChunks() {
        let limit = HTTP.maxRecordedBodySize
        XCTAssertEqual(limit, 2_097_152)
        let request = makeRequest()
        let response = makeResponse()
        // The second chunk crosses the limit by one byte; the third must be ignored.
        for chunk in [
            ByteBuffer(repeating: 0x61, count: limit - 1),
            ByteBuffer(string: "bc"),
            ByteBuffer(string: "d"),
        ] {
            request.add(chunk)
            response.add(chunk)
        }
        for data in [request.data, response.data] {
            XCTAssertEqual(data?.count, limit)
            XCTAssertEqual(data?.suffix(2), Data("ab".utf8))
        }
    }

    func testSingleOversizedChunkIsTruncated() {
        let response = makeResponse()
        response.add(ByteBuffer(repeating: 0x61, count: HTTP.maxRecordedBodySize + 1_024))
        XCTAssertEqual(response.data?.count, HTTP.maxRecordedBodySize)
    }

    // MARK: - History limit

    func testPruneDeletesOnlyTheOldestRecordsOfTheHost() throws {
        let container = try makeContainer()
        let context = container.mainContext
        try insertRecords(5, host: "a.example.com", in: context)
        try insertRecords(5, host: "b.example.com", in: context)

        XCTAssertFalse(try ProxyRecorder.pruneHistory(forHost: "a.example.com", keeping: 3, in: context))

        XCTAssertEqual(try paths(host: "a.example.com", in: context), ["/2", "/3", "/4"])
        XCTAssertEqual(try paths(host: "b.example.com", in: context), ["/0", "/1", "/2", "/3", "/4"])
        // The cascade removes the messages, which hold the captured secrets.
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Request>()), 8)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<HTTP.Response>()), 8)
        XCTAssertFalse(context.hasChanges)
    }

    func testPruneKeepsHistoryWithinTheLimit() throws {
        let container = try makeContainer()
        let context = container.mainContext
        try insertRecords(3, host: "a.example.com", in: context)

        XCTAssertFalse(try ProxyRecorder.pruneHistory(forHost: "a.example.com", keeping: 3, in: context))

        XCTAssertEqual(try paths(host: "a.example.com", in: context), ["/0", "/1", "/2"])
        XCTAssertEqual(ProxyRecorder.maxRecordsPerHost, 500)
    }

    func testPruneOfLargeBacklogIsBoundedPerSave() throws {
        let container = try makeContainer()
        let context = container.mainContext
        try insertRecords(6, host: "a.example.com", in: context)

        XCTAssertTrue(try ProxyRecorder.pruneHistory(forHost: "a.example.com", keeping: 1, batch: 2, in: context))
        XCTAssertEqual(try paths(host: "a.example.com", in: context), ["/2", "/3", "/4", "/5"])

        for hasMore in [true, false, false] {
            XCTAssertEqual(try ProxyRecorder.pruneHistory(forHost: "a.example.com", keeping: 1, batch: 2, in: context), hasMore)
        }
        XCTAssertEqual(try paths(host: "a.example.com", in: context), ["/5"])
    }

    // MARK: - Summary

    func testStatusIsCachedOnTheRecordAndSearchable() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let response = HTTP.Response(head: .init(version: .http1_1, status: .notFound))
        context.insert(Record(method: .GET, path: "/missing", request: makeRequest(path: "/missing"), response: response))
        context.insert(Record(container: .init(request: makeRequest(path: "/ok"), response: makeResponse())))
        try context.save()

        let descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.cachedStatusCode == 404 })
        let record = try XCTUnwrap(context.fetch(descriptor).first)
        XCTAssertEqual(try context.fetchCount(descriptor), 1)
        XCTAssertEqual(record.path, "/missing")
        XCTAssertEqual(record.cachedStatusPhrase, "Not Found")
        XCTAssertEqual(record.code, 404)
        XCTAssertEqual(record.phrase, "Not Found")

        let other = try XCTUnwrap(context.fetch(FetchDescriptor<Record>(predicate: #Predicate { $0.path == "/ok" })).first)
        XCTAssertEqual(other.cachedStatusCode, 200)
        XCTAssertEqual(other.cachedStatusPhrase, "OK")
    }

    // MARK: - Consent

    func testConsentToPreviousDisclosureIsNotAccepted() throws {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }

        XCTAssertEqual(CaptureAuthorization.version, 4)
        for previous in 1 ... 2 {
            store.set(previous, forKey: CaptureAuthorization.key)
            XCTAssertFalse(CaptureAuthorization.isGranted(in: store))
        }
        CaptureAuthorization.grant(in: store)
        XCTAssertTrue(CaptureAuthorization.isGranted(in: store))
        CaptureAuthorization.revoke(in: store)
        XCTAssertFalse(CaptureAuthorization.isGranted(in: store))
    }

    // MARK: - Helpers

    private func pairs(_ parameters: HTTP.Parameters) -> [String: String] {
        Dictionary(uniqueKeysWithValues: parameters.values.map { ($0.key, $0.value) })
    }

    private func makeRequest(host: String = "example.com", path: String = "/", cookie: String? = nil) -> HTTP.Request {
        var headers: HTTPHeaders = ["Host": host]
        if let cookie {
            headers.add(name: "Cookie", value: cookie)
        }
        return .init(head: .init(version: .http1_1, method: .GET, uri: path, headers: headers))
    }

    private func makeResponse(setCookie: String? = nil) -> HTTP.Response {
        var headers: HTTPHeaders = [:]
        if let setCookie {
            headers.add(name: "Set-Cookie", value: setCookie)
        }
        return .init(head: .init(version: .http1_1, status: .ok, headers: headers))
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
    }

    /// Inserts records with paths `/0`, `/1`, ... from oldest to newest, in shuffled insertion order.
    private func insertRecords(_ count: Int, host: String, in context: ModelContext) throws {
        let group = RecordGroup(host: host, records: [])
        context.insert(group)
        for index in (0 ..< count).shuffled() {
            let record = Record(method: .GET, path: "/\(index)", request: makeRequest(host: host, path: "/\(index)"), response: makeResponse())
            record.capturedAt = Date(timeIntervalSince1970: TimeInterval(index))
            context.insert(record)
            group.records.append(record)
        }
        try context.save()
    }

    private func paths(host: String, in context: ModelContext) throws -> [String] {
        let descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.request.host == host }, sortBy: [SortDescriptor(\Record.capturedAt)])
        return try context.fetch(descriptor).map(\.path)
    }
}
