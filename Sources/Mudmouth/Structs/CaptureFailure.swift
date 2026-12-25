//
//  CaptureFailure.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// An exchange that never completed. Holds nothing that was exchanged: no path, header, body or error text.
public struct CaptureFailure: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let host: String
    /// A fixed category, see `HTTPExchangeFailureReason`.
    public let reason: String
    public let date: Date

    public init(id: UUID = .init(), host: String, reason: String, date: Date = .init()) {
        self.id = id
        self.host = host
        self.reason = reason
        self.date = date
    }
}
