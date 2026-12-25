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
    /// Seconds a change waits for the other process, which may be suspended or stuck while it holds the lock.
    static let lockTimeout: TimeInterval = 5.0
    static let shared: CaptureFailureLog = .init(findSharedDirectory: SharedStoreLock.findSharedDirectory)

    private struct Files {
        let fileURL: URL
        /// Not the lock of the history, which is held while records are saved and deleted.
        let lockURL: URL

        init(fileURL: URL, lockURL: URL) {
            self.fileURL = fileURL
            self.lockURL = lockURL
        }

        init(directory: URL) {
            self.init(
                fileURL: directory.appendingPathComponent("mudmouth-failures.json"),
                lockURL: directory.appendingPathComponent("mudmouth-failures.lock"),
            )
        }
    }

    private let findFiles: @Sendable () throws -> Files
    private let now: @Sendable () -> Date
    /// Shared by every copy of this log.
    let pending = PendingFailures()
    /// Seconds an append waits for the lock.
    var appendTimeout = Self.lockTimeout
    /// How long the lock is not waited for again after that took too long.
    var contentionCooldown: Duration = .seconds(2)

    /// Throws `SharedStoreLockError.sharedContainerUnavailable` while the directory of a shared log cannot be found.
    var fileURL: URL {
        get throws { try findFiles().fileURL }
    }

    init(fileURL: URL, lockURL: URL, now: @escaping @Sendable () -> Date = { .init() }) {
        findFiles = { .init(fileURL: fileURL, lockURL: lockURL) }
        self.now = now
    }

    init(directory: URL, now: @escaping @Sendable () -> Date = { .init() }) {
        findFiles = { .init(directory: directory) }
        self.now = now
    }

    /// Looks the directory up for every operation, which throws `SharedStoreLockError.sharedContainerUnavailable` as long
    /// as there is none.
    init(findSharedDirectory: @escaping @Sendable () -> URL?, now: @escaping @Sendable () -> Date = { .init() }) {
        findFiles = { try .init(directory: SharedStoreLock.sharedDirectory(findDirectory: findSharedDirectory)) }
        self.now = now
    }

    /// Empty only when nothing was written yet or everything was erased. Throws when the file cannot be read, and a
    /// `DecodingError` when it is damaged. Needs no lock: the file is only ever replaced as a whole.
    func read() throws -> Contents {
        try read(from: fileURL)
    }

    private func read(from fileURL: URL) throws -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .init()
        }
        return try JSONDecoder().decode(Contents.self, from: data)
    }

    func append(_ failure: CaptureFailure) throws -> Bool {
        try append([failure])
    }

    /// Adds the failures, oldest first, except for those that happened before the log was cleared. Returns whether any was
    /// added. Throws `SharedStoreLockError.lockTimeout` without adding any when the lock stays taken.
    func append(_ failures: [CaptureFailure]) throws -> Bool {
        let files = try findFiles()
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: appendTimeout) {
            var contents: Contents
            do {
                contents = try read(from: files.fileURL)
            } catch is DecodingError {
                // A damaged file has nothing left to keep. One that cannot be read may have, so it is not replaced.
                contents = .init()
            }
            // A clear in the future means that the clock was set back since, so the two dates say nothing.
            var added = failures
            if let clearedAt = contents.clearedAt, clearedAt <= now() {
                added.removeAll { $0.date <= clearedAt }
            }
            guard !added.isEmpty else { return false }
            contents.failures = (contents.failures + added).suffix(Self.maxFailures)
            try write(contents, to: files.fileURL)
            return true
        }
    }

    /// Returns whether there was anything to erase, which includes a file that is damaged or cannot be read. The time is
    /// written either way. Throws `SharedStoreLockError.lockTimeout` without erasing anything when the lock stays taken.
    func clear(timeout: TimeInterval = lockTimeout) throws -> Bool {
        let files = try findFiles()
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout) {
            let contents = try? read(from: files.fileURL)
            if contents == nil {
                // Replacing the file would keep its permissions, and with them the reason why it cannot be read.
                unlink(files.fileURL.path)
            }
            try write(.init(clearedAt: now()), to: files.fileURL)
            return contents?.failures.isEmpty != true
        }
    }

    private func write(_ contents: Contents, to fileURL: URL) throws {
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
