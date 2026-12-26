//
//  HTTPPluginTypes.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// The four lifecycle phases. Raw values match the runtime's dotted phase names.
public enum HTTPPluginPhase: String, Sendable, CaseIterable {
    case requestEnter = "request.onEnter"
    case requestLeave = "request.onLeave"
    case responseEnter = "response.onEnter"
    case responseLeave = "response.onLeave"
}

/// A request leg as seen by a plugin. `host` is the authenticated CONNECT authority, never the Host header.
public struct HTTPPluginRequest: Sendable, Equatable {
    public var id: UUID
    public var method: String
    public var host: String
    /// Request path without the query.
    public var path: String
    /// Query items parsed from the original URI before the query was removed from `path`.
    public var query: [String: String]
    /// Lowercase header names.
    public var headers: [String: String]
    public var body: Data

    public init(
        id: UUID, method: String, host: String, path: String, query: [String: String] = [:],
        headers: [String: String], body: Data,
    ) {
        self.id = id
        self.method = method
        self.host = host
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

/// A response leg as seen by a plugin.
public struct HTTPPluginResponse: Sendable, Equatable {
    public var status: Int
    /// Lowercase header names.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// What an enter phase produced.
public struct HTTPPluginEnterResult: Sendable {
    /// Replaces that leg's JSON body; `nil` means no mutation.
    public var body: Data?
    /// Whether everything that contributed to this result may still do so, for a revocation that
    /// `HTTPPluginProcessing.isAuthorized` does not see. Asked at most once, after that check succeeded again and within the
    /// same deadline. `false` rejects the whole result exactly like a failed `HTTPPluginProcessing.isAuthorized`; `nil` leaves
    /// the decision to that check alone.
    public var isAuthorized: (@Sendable () async -> Bool)?
    /// Whether the result may still be applied, for a revocation recorded after the authorization checks answered, while
    /// the result was waiting for the event loop. Asked at most once, on the event loop and immediately before the result
    /// is applied, so it must return without blocking. `false` rejects the whole result exactly like a failed
    /// `isAuthorized`; `nil` applies it.
    public var isStillValid: (@Sendable () -> Bool)?
    /// The side effects of the phase. Called at most once, and only when the result is committed: the phase finished in
    /// time, the authorization checks after it succeeded, `isStillValid` agreed, the connection is still open and `body`
    /// could be applied. Otherwise it is released without a call, and the original message is forwarded or the connection
    /// closes.
    ///
    /// Runs on a serial queue of the connection, never on its event loop, so it may take locks. It does not delay the
    /// message, which may already be forwarded, or its connection closed, by the time it runs.
    public var onAccept: (@Sendable () -> Void)?

    public init(
        body: Data? = nil,
        isAuthorized: (@Sendable () async -> Bool)? = nil,
        isStillValid: (@Sendable () -> Bool)? = nil,
        onAccept: (@Sendable () -> Void)? = nil,
    ) {
        self.body = body
        self.isAuthorized = isAuthorized
        self.isStillValid = isStillValid
        self.onAccept = onAccept
    }
}

/// Async seam between the NIO transport and a plugin runtime. The transport never blocks its event loop on it.
@available(macOS 14, iOS 17, *)
public protocol HTTPPluginProcessing: Sendable {
    /// Cheap, synchronous match on the request head (body is empty). Called on the event loop.
    func matches(_ request: HTTPPluginRequest) -> Bool
    /// Whether the activation grant and capture consent are still valid. Checked before a callback and before applying a result.
    func isAuthorized() async -> Bool
    /// Runs one phase. On an enter phase the returned data replaces that leg's JSON body; `nil` means no mutation.
    /// Data returned from a leave phase is ignored.
    func process(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?) async throws -> Data?
    /// Runs one enter phase. The transport calls this instead of `process` for `requestEnter` and `responseEnter`, whose result
    /// may still be discarded after it returned. Implement it to defer side effects to `HTTPPluginEnterResult.onAccept`; the
    /// default calls `process` and has none.
    func processEnter(
        _ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?,
    ) async throws -> HTTPPluginEnterResult
}

@available(macOS 14, iOS 17, *)
public extension HTTPPluginProcessing {
    func processEnter(
        _ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?,
    ) async throws -> HTTPPluginEnterResult {
        try await HTTPPluginEnterResult(body: process(phase, request: request, response: response))
    }
}
