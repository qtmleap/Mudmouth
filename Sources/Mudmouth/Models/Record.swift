//
//  Record.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/16.
//

import Foundation
import NIOCore
import NIOHTTP1
import SwiftData

@Model
public final class RecordGroup: Identifiable {
    @Attribute(.unique)
    public var host: String

    @Relationship(deleteRule: .cascade, inverse: \Record.host)
    public var records: [Record]

    init(host: String, records: [Record]) {
        self.host = host
        self.records = records
    }
}

@Model
public final class Record: Identifiable {
    @Attribute(.unique) public var id: UUID
    public var capturedAt: Date = Date()
    public var method: String
    public var path: String
    public var host: RecordGroup?
    @Relationship(deleteRule: .cascade)
    public var request: HTTP.Request
    @Relationship(deleteRule: .cascade)
    public var response: HTTP.Response
    /// Header and body bytes of both messages, so the history size is known without loading any body.
    /// `0` marks a record saved before this was tracked.
    var storedByteCount: Int = 0
    /// Copies of the response status, so lists and searches need not load the response and its body.
    /// `nil` on records saved before these were kept.
    public var cachedStatusCode: Int?
    public var cachedStatusPhrase: String?

    init(container: HTTP.MessageContainer) {
        id = .init()
        method = container.request.method
        path = container.request.path
        request = container.request
        response = container.response
        storedByteCount = container.request.storedByteCount + container.response.storedByteCount
        cachedStatusCode = Int(container.response.code)
        cachedStatusPhrase = container.response.phrase
    }

    init(method: HTTPMethod, path: String, request: HTTP.Request, response: HTTP.Response) {
        id = .init()
        self.method = method.rawValue
        self.path = path
        self.request = request
        self.response = response
        storedByteCount = request.storedByteCount + response.storedByteCount
        cachedStatusCode = Int(response.code)
        cachedStatusPhrase = response.phrase
    }

    public var queries: HTTP.Parameters {
        guard let url: URL = .init(string: path),
              let components: URLComponents = .init(url: url, resolvingAgainstBaseURL: false),
              let queryItems: [URLQueryItem] = components.queryItems
        else {
            return .init([])
        }
        return .init(queryItems.compactMap { queryItem in
            guard let value: String = queryItem.value else { return nil }
            return HTTP.Parameter(key: queryItem.name, value: value)
        }
        .sorted(by: { $0.key < $1.key }))
    }

    public var code: UInt {
        cachedStatusCode.flatMap(UInt.init(exactly:)) ?? response.code
    }

    public var phrase: String {
        cachedStatusPhrase ?? response.phrase
    }

    public var cookies: HTTP.Parameters {
        request.cookies
    }
}

/// One header line exactly as received, so repeated names and their order survive.
public struct HeaderField: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public enum HTTP {
    public protocol Message {
        var header: Data { get }
        var data: Data? { get set }
        /// デコード済みのボディ
        var body: Data? { get }

        var headers: HTTP.Parameters { get }
    }

    struct MessageContainer: Sendable {
        var request: HTTP.Request
        /// ないってことはないと思う
        var response: HTTP.Response!
    }

    @dynamicMemberLookup
    public struct Parameters: Hashable, Codable {
        public let values: [Parameter]

        subscript(dynamicMember member: String) -> String? {
            values.first(where: { $0.key == member })?.value
        }

        public var isEmpty: Bool {
            values.isEmpty
        }

        init(_ values: [Parameter]) {
            self.values = values
        }
    }

    public struct Parameter: Hashable, Codable {
        public let key: String
        public let value: String
    }

    @Model
    public class Request: HTTP.Message, @unchecked Sendable {
        @Attribute(.unique)
        public var id: UUID
        public var version: String
        public var host: String
        public var path: String
        public var header: Data
        public var method: String
        public var data: Data?
        /// JSON-encoded `[HeaderField]`; `nil` on records saved before ordered headers were kept.
        public var rawHeadersData: Data?
        /// The body was longer than what is recorded in `data`.
        public var isBodyTruncated: Bool = false

        /// - Parameter host: The canonical host to record. By default the one of the `Host` header, which must exist then.
        init(head: HTTPRequestHead, host: String? = nil) {
            id = .init()
            version = head.version.description
            self.host = host ?? head.host!
            path = head.uri
            method = head.method.rawValue
            header = head.headers.data
            data = nil
            rawHeadersData = head.headers.fieldsData
        }

        /// Everything that is stored, including the ID.
        init(copying other: Request) {
            id = other.id
            version = other.version
            host = other.host
            path = other.path
            header = other.header
            method = other.method
            data = other.data
            rawHeadersData = other.rawHeadersData
            isBodyTruncated = other.isBodyTruncated
        }

        func add(_ buffer: ByteBuffer) {
            let chunk = HTTP.recordableBytes(of: buffer, recorded: data?.count ?? 0)
            if buffer.readableBytes > chunk?.count ?? 0 {
                isBodyTruncated = true
            }
            guard let chunk else { return }
            if data == nil {
                data = chunk
            } else {
                data?.append(chunk)
            }
        }

        /// Every header line in the order it was received.
        public var orderedHeaders: [HeaderField] {
            HTTP.fields(from: rawHeadersData) ?? headers.fields
        }

        var storedByteCount: Int {
            header.count + (rawHeadersData?.count ?? 0) + (data?.count ?? 0)
        }

        /// リクエストのCookie
        public var cookies: HTTP.Parameters {
            HTTP.cookies(from: headers.values.first(where: { $0.key.lowercased() == "cookie" })?.value)
        }
    }

    @Model
    public class Response: HTTP.Message, @unchecked Sendable {
        @Attribute(.unique)
        public var id: UUID
        public var header: Data
        public var data: Data?
        public var code: UInt
        public var phrase: String
        /// JSON-encoded `[HeaderField]`; `nil` on records saved before ordered headers were kept.
        public var rawHeadersData: Data?
        /// The body was longer than what is recorded in `data`.
        public var isBodyTruncated: Bool = false

        init(head: HTTPResponseHead) {
            id = .init()
            code = head.status.code
            phrase = head.status.reasonPhrase
            header = head.headers.data
            data = nil
            rawHeadersData = head.headers.fieldsData
        }

        /// Everything that is stored, including the ID.
        init(copying other: Response) {
            id = other.id
            header = other.header
            data = other.data
            code = other.code
            phrase = other.phrase
            rawHeadersData = other.rawHeadersData
            isBodyTruncated = other.isBodyTruncated
        }

        func add(_ buffer: ByteBuffer) {
            let chunk = HTTP.recordableBytes(of: buffer, recorded: data?.count ?? 0)
            if buffer.readableBytes > chunk?.count ?? 0 {
                isBodyTruncated = true
            }
            guard let chunk else { return }
            if data == nil {
                data = chunk
            } else {
                data?.append(chunk)
            }
        }

        /// Every header line in the order it was received.
        public var orderedHeaders: [HeaderField] {
            HTTP.fields(from: rawHeadersData) ?? headers.fields
        }

        var storedByteCount: Int {
            header.count + (rawHeadersData?.count ?? 0) + (data?.count ?? 0)
        }

        /// レスポンスのCookie
        public var cookies: HTTP.Parameters {
            guard let fields = HTTP.fields(from: rawHeadersData) else {
                return HTTP.mergedSetCookies(from: headers.fields.setCookies)
            }
            return HTTP.setCookies(from: fields.setCookies)
        }
    }
}

extension HTTP {
    /// Upper bound of each recorded request or response body. The packet tunnel has a small memory limit,
    /// so the rest of a larger body is forwarded but not recorded.
    static let maxRecordedBodySize = 2 * 1_024 * 1_024

    /// The leading bytes of `buffer` that still fit in the recorded body, or `nil` once it is full.
    static func recordableBytes(of buffer: ByteBuffer, recorded: Int) -> Data? {
        let remaining = maxRecordedBodySize - recorded
        guard remaining > 0 else { return nil }
        return Data(buffer.readableBytesView.prefix(remaining))
    }

    static func fields(from data: Data?) -> [HeaderField]? {
        data.flatMap { try? JSONDecoder().decode([HeaderField].self, from: $0) }
    }

    /// Lowercase names of everything that may follow the cookie itself in a `Set-Cookie` value.
    private static let cookieAttributes: Set<String> = [
        "path", "domain", "expires", "max-age", "secure", "httponly", "samesite", "priority", "partitioned",
    ]

    /// One value per `Set-Cookie` line: only the first segment is the cookie, the rest are its attributes.
    static func setCookies(from values: [String]) -> Parameters {
        let pairs = values.compactMap { $0.split(separator: ";", omittingEmptySubsequences: false).first }
        return cookies(from: pairs.filter { $0.contains("=") }.joined(separator: ";"))
    }

    /// Older records merged repeated `Set-Cookie` lines with `; `, so attributes can only be told apart by name.
    static func mergedSetCookies(from values: [String]) -> Parameters {
        let pairs = values.flatMap { $0.split(separator: ";") }.filter { segment in
            guard let mark = segment.firstIndex(of: "=") else { return false }
            return !cookieAttributes.contains(segment[..<mark].trimmingCharacters(in: .whitespaces).lowercased())
        }
        return cookies(from: pairs.joined(separator: ";"))
    }

    /// Parses a `Cookie` value. The last value of a repeated name wins.
    /// Segments without a name are ignored, `name=` keeps its empty value,
    /// and segments without `=` are reported as `true`.
    static func cookies(from header: String?) -> Parameters {
        var values: [String: Parameter] = [:]
        for segment in (header ?? "").split(separator: ";") {
            let pieces = segment
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let key = pieces.first, !key.isEmpty else { continue }
            values[key] = .init(key: key, value: pieces.count > 1 ? pieces[1] : "true")
        }
        return .init(values.values.sorted(by: { $0.key < $1.key }))
    }
}

public extension HTTP.Message {
    var headers: HTTP.Parameters {
        guard let headers = try? JSONSerialization.jsonObject(with: header) as? [String: String]
        else {
            return .init([])
        }
        return .init(headers.map { .init(key: $0.key, value: $0.value) }.sorted(by: { $0.key < $1.key }))
    }

    var encoding: String? {
        guard let value = headers.values.first(where: { $0.key.lowercased() == "content-encoding" })?.value
        else {
            return nil
        }
        return value.lowercased()
    }

    var body: Data? {
        guard let data: Data = data
        else {
            return nil
        }
        return encoding == "gzip" ? boundedBodyData() : data
    }

    /// The decoded body, never more than `maxBytes`. A gzip body that was only recorded in part yields the bytes that
    /// can be decoded, and `nil` when it is corrupt. Other bodies yield their leading raw bytes.
    func boundedBodyData(maxBytes: Int = 4 * 1_024 * 1_024) -> Data? {
        guard let data else { return nil }
        return encoding == "gzip" ? BoundedGzip.decode(data, maxBytes: maxBytes) : Data(data.prefix(max(0, maxBytes)))
    }

    var json: String? {
        guard let data: Data = body,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let data: Data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

public struct HTTPHeader: Identifiable, Hashable {
    public var id: String {
        key
    }

    public let key: String
    public let value: String
}

public extension RecordGroup {
    convenience init() {
        let headers: HTTPHeaders = .init([
            ("Host", "http://localhost/"),
            ("Content-Type", "application/json"),
        ])
        self.init(host: "localhost", records: [
            .init(method: .GET, path: "/", request: .init(head: .init(version: .http3, method: .GET, uri: "http://localhost/", headers: headers)), response: .init(head: .init(version: .http3, status: .ok))),
            .init(method: .POST, path: "/", request: .init(head: .init(version: .http3, method: .POST, uri: "http://localhost/", headers: headers)), response: .init(head: .init(version: .http3, status: .ok))),
            .init(method: .PATCH, path: "/", request: .init(head: .init(version: .http3, method: .PATCH, uri: "http://localhost/", headers: headers)), response: .init(head: .init(version: .http3, status: .ok))),
            .init(method: .PUT, path: "/", request: .init(head: .init(version: .http3, method: .PUT, uri: "http://localhost/", headers: headers)), response: .init(head: .init(version: .http3, status: .ok))),
        ])
    }
}
