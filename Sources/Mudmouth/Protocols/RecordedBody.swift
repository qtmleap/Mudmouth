//
//  RecordedBody.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import NIOCore

/// A message whose body is recorded while it is forwarded.
protocol RecordedBody: AnyObject {
    var data: Data? { get }
    var isBodyTruncated: Bool { get set }
    func add(_ buffer: ByteBuffer)
}

extension RecordedBody {
    /// How much `add(_:)` would keep of `buffer`.
    func recordableByteCount(of buffer: ByteBuffer) -> Int {
        min(buffer.readableBytes, max(0, HTTP.maxRecordedBodySize - (data?.count ?? 0)))
    }
}

extension HTTP.Request: RecordedBody {}
extension HTTP.Response: RecordedBody {}
