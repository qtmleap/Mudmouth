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
/// The latest clear is kept in a marker file of its own. A failure carries the clear that was the latest when it happened,
/// so one that is written late is told apart from a new one whatever the clock says, also after the log itself was damaged.
/// The log keeps the clear too, for when the marker file is lost. While that one is damaged nothing is read or added until
/// the next clear.
struct CaptureFailureLog: Sendable {
    struct Contents: Codable, Equatable {
        /// The clears before the failures were written. Failures from before the latest clear are not there any more.
        /// 0 for the files of earlier versions, which may not have it.
        var clearGeneration = 0
        /// The epoch of the latest clear, see `ClearMarker`.
        var clearEpoch: String?
        var failures: [CaptureFailure] = []
    }

    /// Identifies the latest clear. The content of the marker file.
    struct ClearMarker: Codable, Equatable {
        /// How many clears there were. Starts over when both files are damaged, so it does not identify a clear by itself.
        var clearGeneration = 0
        /// A random value that no other clear has. `nil` when there was none yet, or only ones of earlier versions.
        var clearEpoch: String?

        /// The next clear. The count starts over instead of overflowing: only the epoch has to be new.
        fileprivate static func after(_ clearGeneration: Int) -> Self {
            .init(clearGeneration: clearGeneration >= .max ? 1 : clearGeneration + 1, clearEpoch: UUID().uuidString)
        }
    }

    static let maxFailures = 50
    /// Seconds a change waits for the other process, which may be suspended or stuck while it holds the lock.
    static let lockTimeout: TimeInterval = 5.0
    static let shared: CaptureFailureLog = .init(findSharedDirectory: SharedStoreLock.findSharedDirectory)

    private struct Files {
        let fileURL: URL
        /// Not the lock of the history, which is held while records are saved and deleted.
        let lockURL: URL

        /// Small, because it is read on the event loop. Never deleted: the log may be damaged as well.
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
        return try contents.after(readMarker(in: files))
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

    /// The latest clear by either process. Takes no lock and reads only the marker file, so this is quick enough for an
    /// event loop. The log is read as well only while there is no marker file, which the next append writes.
    /// Throws when the marker file is damaged or cannot be read.
    func latestClear() throws -> ClearMarker {
        let files = try findFiles()
        if let marker = try readMarker(in: files) {
            return marker
        }
        do {
            return try decode(files.fileURL).latestClear
        } catch is DecodingError {
            return .init()
        }
    }

    /// `nil` only when there is no marker file. One that is damaged or cannot be read throws instead: which clear was the
    /// latest is unknown then, and an earlier one would bring back what was erased since.
    private func readMarker(in files: Files) throws -> ClearMarker? {
        let data: Data
        do {
            data = try Data(contentsOf: files.markerURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(ClearMarker.self, from: data)
    }

    /// Adds a failure that happened just now.
    func append(_ failure: CaptureFailure) throws -> Bool {
        try append([.init(failure: failure, latestClear: latestClear())])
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
            let marker = try readMarker(in: files)
            var contents: Contents
            do {
                contents = try decode(files.fileURL).after(marker)
            } catch is DecodingError {
                // A damaged file has nothing left to keep. One that cannot be read may have, so it is not replaced.
                contents = .init(latestClear: marker ?? .init())
            }
            let latestClear = contents.latestClear
            if marker != latestClear {
                // So that the clear is still known when the log is lost too.
                try write(latestClear, to: files.markerURL)
            }
            let added = failures.filter { $0.latestClear == latestClear }.map(\.failure)
            guard !added.isEmpty else { return false }
            contents.failures = (contents.failures + added).suffix(Self.maxFailures)
            try write(contents, to: files.fileURL)
            return true
        }
    }

    /// Returns whether there was anything to erase, which includes a log that is damaged or cannot be read. Failures from
    /// before are not added any more either way, even when both files were damaged. Also replaces a marker file that is
    /// damaged or cannot be read. Throws `SharedStoreLockError.lockTimeout` without erasing anything when the lock stays
    /// taken.
    func clear(timeout: TimeInterval = lockTimeout) throws -> Bool {
        let files = try findFiles()
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout) {
            let contents = try? decode(files.fileURL)
            // Replacing the marker would keep its permissions. Not deleted, so there is no moment without one.
            chmod(files.markerURL.path, 0o600)
            let marked = (try? readMarker(in: files))?.clearGeneration ?? 0
            let marker = ClearMarker.after(max(marked, contents?.clearGeneration ?? 0))
            // Written first, so failures that survive an interrupted clear are not read any more.
            try write(marker, to: files.markerURL)
            if contents == nil {
                // Replacing the file would keep its permissions, and with them the reason why it cannot be read.
                unlink(files.fileURL.path)
            }
            try write(Contents(latestClear: marker), to: files.fileURL)
            return contents?.failures.isEmpty != true
        }
    }

    private func write(_ value: some Encodable, to fileURL: URL) throws {
        try JSONEncoder().encode(value)
            .write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension CaptureFailureLog.ClearMarker {
    /// A count that cannot be right is read as none, by both files alike.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decode(Int.self, forKey: .clearGeneration))
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
    }
}

extension CaptureFailureLog.Contents {
    /// An empty object holds no failures. Anything that is present must be intact.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decodeIfPresent(Int.self, forKey: .clearGeneration) ?? 0)
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
        failures = try container.decodeIfPresent([CaptureFailure].self, forKey: .failures) ?? []
    }

    fileprivate init(latestClear: CaptureFailureLog.ClearMarker) {
        self.init(clearGeneration: latestClear.clearGeneration, clearEpoch: latestClear.clearEpoch)
    }

    fileprivate var latestClear: CaptureFailureLog.ClearMarker {
        .init(clearGeneration: clearGeneration, clearEpoch: clearEpoch)
    }

    /// Empty when the log was cleared since these were written. Without a marker, or with one of an earlier version that
    /// is behind the log, only the log knows the latest clear.
    fileprivate func after(_ marker: CaptureFailureLog.ClearMarker?) -> Self {
        guard let marker, marker != latestClear else { return self }
        if marker.clearEpoch == nil, marker.clearGeneration <= clearGeneration {
            return self
        }
        return .init(latestClear: marker)
    }
}
