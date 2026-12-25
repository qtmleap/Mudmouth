//
//  BoundedGzip.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import zlib

/// Gzip decoding with a hard output cap, so a small captured body cannot expand without bound.
enum BoundedGzip {
    private static let chunkSize = 64 * 1_024

    /// Returns at most `maxBytes` decoded bytes. Input that merely ends early (a truncated recording) yields what
    /// could be decoded; corrupt input yields `nil`.
    static func decode(_ data: Data, maxBytes: Int) -> Data? {
        guard !data.isEmpty, maxBytes > 0 else { return Data() }
        // zlib keeps a pointer back to the stream, so its address must not change.
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer {
            stream.deinitialize(count: 1)
            stream.deallocate()
        }
        guard inflateInit2_(stream, MAX_WBITS + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(stream) }
        return data.withUnsafeBytes { input in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.pointee.avail_in = uInt(clamping: input.count)
            return inflateAll(stream, maxBytes: maxBytes)
        }
    }

    private static func inflateAll(_ stream: UnsafeMutablePointer<z_stream>, maxBytes: Int) -> Data? {
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: min(maxBytes, chunkSize))
        while output.count < maxBytes {
            let capacity = min(chunk.count, maxBytes - output.count)
            let status = chunk.withUnsafeMutableBufferPointer { buffer in
                stream.pointee.next_out = buffer.baseAddress
                stream.pointee.avail_out = uInt(capacity)
                return inflate(stream, Z_NO_FLUSH)
            }
            output.append(contentsOf: chunk.prefix(capacity - Int(stream.pointee.avail_out)))
            switch status {
                case Z_OK:
                    continue
                case Z_STREAM_END:
                    // A gzip body may consist of several members.
                    guard stream.pointee.avail_in > 0 else { return output }
                    guard inflateReset(stream) == Z_OK else { return nil }
                case Z_BUF_ERROR:
                    return output.isEmpty ? nil : output
                default:
                    return nil
            }
        }
        return output
    }
}
