//
//  CaptureFailureLog.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// The latest failures in a file shared by the app and the packet tunnel. Every change happens under a lock of its own,
/// so an update of one process never brings back what the other one erased.
///
/// Clears are counted in a marker file of their own. A failure carries the count from when it happened, so one that is
/// written late is told apart from a new one whatever the clock says, also after the log itself was damaged. The log keeps
/// the count too, for when the marker file is lost. While that one is damaged nothing is read or added until the next clear.
struct CaptureFailureLog: Sendable {
    struct Contents: Codable, Equatable {
        /// The clears before the failures were written. Failures from before the latest clear are not there any more.
        /// 0 for the files of earlier versions, which may not have it.
        var clearGeneration = 0
        var failures: [CaptureFailure] = []
    }

    /// The content of the marker file.
    private struct ClearMarker: Codable {
        let clearGeneration: Int
    }

    static let maxFailures = 50
    /// Seconds a change waits for the other process, which may be suspended or stuck while it holds the lock.
    static let lockTimeout: TimeInterval = 5.0
    static let shared: CaptureFailureLog = .init(findSharedDirectory: SharedStoreLock.findSharedDirectory)

    private struct Files {
        let fileURL: URL
        /// Not the lock of the history, which is held while records are saved and deleted.
        let lockURL: URL

        /// Small, because it is read on the event loop. Never deleted: the count must not start over.
        var markerURL: URL { fileURL.appendingPathExtension("cleared") }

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

    init(fileURL: URL, lockURL: URL) {
        findFiles = { .init(fileURL: fileURL, lockURL: lockURL) }
    }

    init(directory: URL) {
        findFiles = { .init(directory: directory) }
    }

    /// Looks the directory up for every operation, which throws `SharedStoreLockError.sharedContainerUnavailable` as long
    /// as there is none.
    init(findSharedDirectory: @escaping @Sendable () -> URL?) {
        findFiles = { try .init(directory: SharedStoreLock.sharedDirectory(findDirectory: findSharedDirectory)) }
    }

    /// Empty only when nothing was written yet or everything was erased. Throws when the log or the marker file cannot be
    /// read, and a `DecodingError` when one is damaged. Needs no lock: the files are only ever replaced as a whole.
    func read() throws -> Contents {
        let files = try findFiles()
        let contents = try decode(files.fileURL)
        // Read last, so that a clear in between is noticed.
        return try contents.after(clearGeneration: markedGeneration(in: files) ?? 0)
    }

    private func decode(_ fileURL: URL) throws -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .init()
        }
        return try JSONDecoder().decode(Contents.self, from: data)
    }

    /// How often the log was cleared, by either process. Takes no lock and reads only the marker file, so this is quick
    /// enough for an event loop. The log is read as well only while there is no marker file, which the next append writes.
    /// Throws when the marker file is damaged or cannot be read.
    func clearGeneration() throws -> Int {
        let files = try findFiles()
        if let generation = try markedGeneration(in: files) {
            return generation
        }
        do {
            return try decode(files.fileURL).clearGeneration
        } catch is DecodingError {
            return 0
        }
    }

    /// `nil` only when there is no marker file. One that is damaged or cannot be read throws instead: how many clears it
    /// counted is unknown then, and a lower number would bring back what they erased.
    private func markedGeneration(in files: Files) throws -> Int? {
        let data: Data
        do {
            data = try Data(contentsOf: files.markerURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(ClearMarker.self, from: data).clearGeneration
    }

    /// Adds a failure that happened just now.
    func append(_ failure: CaptureFailure) throws -> Bool {
        try append([.init(failure: failure, clearGeneration: clearGeneration())])
    }

    /// Adds the failures, oldest first, except for those that happened before the log was cleared. Returns whether any was
    /// added. Throws without adding any when the marker file is damaged or cannot be read, until the next clear replaces it,
    /// and `SharedStoreLockError.lockTimeout` when the lock stays taken. While the pending failures are drained, the lock is
    /// waited for until their deadline instead, after which this throws `SharedStoreLockError.cancelled`.
    func append(_ failures: [PendingFailure]) throws -> Bool {
        let files = try findFiles()
        let timeout = pending.drainDeadline == nil ? appendTimeout : nil
        // Asked again for every attempt, because the drain may begin while this is waiting.
        let shouldCancel = { pending.drainDeadline.map { $0 <= .now } ?? false }
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout, shouldCancel: shouldCancel) {
            let marked = try markedGeneration(in: files)
            var contents: Contents
            do {
                contents = try decode(files.fileURL).after(clearGeneration: marked ?? 0)
            } catch is DecodingError {
                // A damaged file has nothing left to keep. One that cannot be read may have, so it is not replaced.
                contents = .init(clearGeneration: marked ?? 0)
            }
            // The higher count of both files, so a lost marker does not bring back what was erased.
            let generation = contents.clearGeneration
            if marked != generation {
                try write(ClearMarker(clearGeneration: generation), to: files.markerURL)
            }
            let added = failures.filter { $0.clearGeneration >= generation }.map(\.failure)
            guard !added.isEmpty else { return false }
            contents.failures = (contents.failures + added).suffix(Self.maxFailures)
            try write(contents, to: files.fileURL)
            return true
        }
    }

    /// Returns whether there was anything to erase, which includes a log that is damaged or cannot be read. The clear is
    /// counted either way, and replaces a marker file that is damaged or cannot be read. Throws
    /// `SharedStoreLockError.lockTimeout` without erasing anything when the lock stays taken.
    func clear(timeout: TimeInterval = lockTimeout) throws -> Bool {
        let files = try findFiles()
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout) {
            let contents = try? decode(files.fileURL)
            // Replacing the marker would keep its permissions. Not deleted, so there is no moment without one.
            chmod(files.markerURL.path, 0o600)
            let marked = (try? markedGeneration(in: files)) ?? 0
            let generation = max(marked, contents?.clearGeneration ?? 0) + 1
            // Counted first, so failures that survive an interrupted clear are not read any more.
            try write(ClearMarker(clearGeneration: generation), to: files.markerURL)
            if contents == nil {
                // Replacing the file would keep its permissions, and with them the reason why it cannot be read.
                unlink(files.fileURL.path)
            }
            try write(Contents(clearGeneration: generation), to: files.fileURL)
            return contents?.failures.isEmpty != true
        }
    }

    private func write(_ value: some Encodable, to fileURL: URL) throws {
        try JSONEncoder().encode(value)
            .write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension CaptureFailureLog.Contents {
    /// An empty object holds no failures. Anything that is present must be intact.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try container.decodeIfPresent(Int.self, forKey: .clearGeneration) ?? 0
        failures = try container.decodeIfPresent([CaptureFailure].self, forKey: .failures) ?? []
    }

    /// Empty when the log was cleared since these were written.
    fileprivate func after(clearGeneration generation: Int) -> Self {
        clearGeneration < generation ? .init(clearGeneration: generation) : self
    }
}
