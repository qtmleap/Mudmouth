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
        /// When the log was last erased. A failure that happened before is not added after it.
        /// Optional, because the files of earlier versions do not have it.
        var clearedAt: Date?
        var failures: [CaptureFailure] = []
    }

    static let maxFailures = 50
    static let shared: CaptureFailureLog = .init(directory: SharedStoreLock.defaultURL.deletingLastPathComponent())

    let fileURL: URL
    /// Not the lock of the history, which is held while records are saved and deleted.
    let lockURL: URL
    private let now: @Sendable () -> Date

    init(fileURL: URL, lockURL: URL, now: @escaping @Sendable () -> Date = { .init() }) {
        self.fileURL = fileURL
        self.lockURL = lockURL
        self.now = now
    }

    init(directory: URL, now: @escaping @Sendable () -> Date = { .init() }) {
        self.init(
            fileURL: directory.appendingPathComponent("mudmouth-failures.json"),
            lockURL: directory.appendingPathComponent("mudmouth-failures.lock"),
            now: now,
        )
    }

    /// Empty only when nothing was written yet or everything was erased. Throws when the file cannot be read, and a
    /// `DecodingError` when it is damaged. Needs no lock: the file is only ever replaced as a whole.
    func read() throws -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .init()
        }
        return try JSONDecoder().decode(Contents.self, from: data)
    }

    /// Returns `false` without adding anything when the log was cleared after the failure happened.
    func append(_ failure: CaptureFailure) throws -> Bool {
        try SharedStoreLock.withLock(lockURL: lockURL) {
            var contents: Contents
            do {
                contents = try read()
            } catch is DecodingError {
                // A damaged file has nothing left to keep. One that cannot be read may have, so it is not replaced.
                contents = .init()
            }
            // A clear in the future means that the clock was set back since, so the two dates say nothing.
            if let clearedAt = contents.clearedAt, failure.date <= clearedAt, clearedAt <= now() {
                return false
            }
            contents.failures = (contents.failures + [failure]).suffix(Self.maxFailures)
            try write(contents)
            return true
        }
    }

    /// Returns whether there was anything to erase, which includes a file that is damaged or cannot be read. The time is
    /// written either way.
    func clear() throws -> Bool {
        try SharedStoreLock.withLock(lockURL: lockURL) {
            let contents = try? read()
            if contents == nil {
                // Replacing the file would keep its permissions, and with them the reason why it cannot be read.
                unlink(fileURL.path)
            }
            try write(.init(clearedAt: now()))
            return contents?.failures.isEmpty != true
        }
    }

    private func write(_ contents: Contents) throws {
        try JSONEncoder().encode(contents)
            .write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension CaptureFailureLog.Contents {
    /// An empty object holds no failures. Anything that is present must be intact.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearedAt = try container.decodeIfPresent(Date.self, forKey: .clearedAt)
        failures = try container.decodeIfPresent([CaptureFailure].self, forKey: .failures) ?? []
    }
}
