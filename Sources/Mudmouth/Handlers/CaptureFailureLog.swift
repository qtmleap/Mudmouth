//
//  CaptureFailureLog.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// The latest failures in a file shared by the app and the packet tunnel. Every change happens under a lock of its own,
/// so an update of one process never brings back what the other one erased.
struct CaptureFailureLog: Sendable {
    struct Contents: Codable, Equatable {
        /// Grows with every clear and is never reset. A failure that happened before a clear is not added after it.
        var clearGeneration = 0
        var failures: [CaptureFailure] = []
    }

    static let maxFailures = 50
    static let shared: CaptureFailureLog = .init(directory: SharedStoreLock.defaultURL.deletingLastPathComponent())

    let fileURL: URL
    /// Not the lock of the history, which is held while records are saved and deleted.
    let lockURL: URL

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("mudmouth-failures.json")
        lockURL = directory.appendingPathComponent("mudmouth-failures.lock")
    }

    /// Needs no lock: the file is only ever replaced as a whole.
    func read() throws -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .init()
        }
        // A damaged file has nothing left to keep, and must not prevent new failures or a clear.
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? .init()
    }

    /// Returns `false` without adding anything when the log was cleared since `generation` was read.
    func append(_ failure: CaptureFailure, generation: Int) throws -> Bool {
        try SharedStoreLock.withLock(lockURL: lockURL) {
            var contents = try read()
            guard contents.clearGeneration == generation else { return false }
            contents.failures = (contents.failures + [failure]).suffix(Self.maxFailures)
            try write(contents)
            return true
        }
    }

    /// Returns whether there was anything to erase. The new generation is written either way.
    func clear() throws -> Bool {
        try SharedStoreLock.withLock(lockURL: lockURL) {
            let contents = try read()
            try write(.init(clearGeneration: contents.clearGeneration + 1))
            return !contents.failures.isEmpty
        }
    }

    private func write(_ contents: Contents) throws {
        try JSONEncoder().encode(contents)
            .write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
