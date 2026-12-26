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
/// The latest clear is kept in a marker file of its own. A failure carries the last clear that was known when it happened, and
/// the instant, so one that is written late is told apart from a new one whatever the clock says, also after the log itself
/// was damaged. Neither needs a file, see `PendingFailures`: failures happen on an event loop that must not wait for one.
/// The log keeps the clear too, for when the marker file is lost. While that one is damaged nothing is read or added until
/// the next clear.
///
/// The time before the first clear has a random epoch as well, started before the first failure is written. So when both files
/// are lost, the new ones do not match any failure that happened before.
struct CaptureFailureLog: Sendable {
    struct Contents: Codable, Equatable {
        /// The clears before the failures were written. Failures from before the latest clear are not there any more.
        /// 0 for the files of earlier versions, which may not have it.
        var clearGeneration = 0
        /// The epoch of the latest clear, see `ClearMarker`. `nil` for the files of earlier versions, until the next failure.
        var clearEpoch: String?
        /// See `ClearMarker.startedAt`.
        var clearStartedAt: UInt64?
        var failures: [CaptureFailure] = []
    }

    /// Identifies the latest clear. The content of the marker file.
    struct ClearMarker: Codable, Equatable {
        /// How many clears there were. Starts over when both files are damaged, so it does not identify a clear by itself.
        var clearGeneration = 0
        /// A random value that no other clear has, nor the time before the first one. `nil` when it is not known, for example
        /// in the files of earlier versions. Two `nil` are not the same epoch.
        var clearEpoch: String?
        /// When the epoch started, see `HistoryErasureEpoch.now()`. Tells on which side of the clear a failure happened whose
        /// process did not know about it yet. `nil` in the files of earlier versions.
        var startedAt: UInt64?

        /// The epoch of what happens after a number of clears of earlier versions, usually 0. What happened before it started
        /// may have been erased by a clear that is not known any more.
        fileprivate static func starting(_ clearGeneration: Int) -> Self {
            .init(clearGeneration: clearGeneration, clearEpoch: UUID().uuidString, startedAt: HistoryErasureEpoch.now())
        }

        /// The next clear. The count starts over instead of overflowing: only the epoch has to be new.
        fileprivate static func after(_ clearGeneration: Int) -> Self {
            .init(
                clearGeneration: clearGeneration >= .max ? 1 : clearGeneration + 1,
                clearEpoch: UUID().uuidString,
                startedAt: HistoryErasureEpoch.now(),
            )
        }

        /// Whether both files mean the same clear, even if only one of them has the time.
        fileprivate func isSameClear(as other: Self) -> Bool {
            clearGeneration == other.clearGeneration && clearEpoch == other.clearEpoch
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

        /// Never deleted: the log may be damaged as well.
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

    /// The latest clear by either process, always with an epoch: the first one is started here when there is none yet.
    ///
    /// Blocks while the files are used, so never call it on an event loop. The failures that are added from then on carry the
    /// result. It never waits for the lock, which is needed only once, to add an epoch to the files of an earlier version.
    /// Throws `SharedStoreLockError.lockTimeout` when it is taken at that moment, and when the marker file is damaged, or cannot
    /// be read or written.
    func latestClear() throws -> ClearMarker {
        let latestClear = try findLatestClear()
        pending.keep(latestClear)
        return latestClear
    }

    private func findLatestClear() throws -> ClearMarker {
        let files = try findFiles()
        let marker = try readMarker(in: files)
        if let marker, marker.clearEpoch != nil {
            return marker
        }
        let contents = try decodeForUpdate(in: files, marker: marker)
        if contents.clearEpoch != nil {
            return contents.latestClear
        }
        if marker == nil, contents.failures.isEmpty {
            return try createMarker(.starting(contents.clearGeneration), in: files)
        }
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: 0) { try prepareForUpdate(in: files).latestClear }
    }

    /// What is left of the log after the clear of the marker. A damaged file has nothing left to keep. One that cannot be read
    /// may have, so this throws and it is not replaced.
    private func decodeForUpdate(in files: Files, marker: ClearMarker?) throws -> Contents {
        do {
            return try decode(files.fileURL).after(marker)
        } catch is DecodingError {
            return .init(latestClear: marker ?? .init())
        }
    }

    /// Reads the log and makes sure that both the result and the marker file have the same epoch. The lock must be held.
    private func prepareForUpdate(in files: Files) throws -> Contents {
        let marker = try readMarker(in: files)
        var contents = try decodeForUpdate(in: files, marker: marker)
        if contents.clearEpoch == nil {
            contents = .init(latestClear: .starting(contents.clearGeneration), failures: contents.failures)
            if !contents.failures.isEmpty {
                // Before the marker, which would otherwise erase these failures of an earlier version.
                try write(contents, to: files.fileURL)
            }
        }
        guard marker != contents.latestClear else { return contents }
        guard marker == nil else {
            try write(contents.latestClear, to: files.markerURL)
            return contents
        }
        // So that the clear is still known when the log is lost too.
        return try contents.after(createMarker(contents.latestClear, in: files))
    }

    /// Writes the marker file unless there is one, and returns the one that is there. `latestClear()` does this without the
    /// lock, so a marker that another thread or process wrote meanwhile is never replaced: a failure may already carry it.
    private func createMarker(_ marker: ClearMarker, in files: Files) throws -> ClearMarker {
        // Written elsewhere first, so that nobody ever reads a part of it.
        let temporaryURL = files.markerURL.appendingPathExtension(UUID().uuidString)
        defer { unlink(temporaryURL.path) }
        try write(marker, to: temporaryURL)
        if renamex_np(temporaryURL.path, files.markerURL.path, UInt32(RENAME_EXCL)) == 0 {
            return marker
        }
        let error = POSIXError(.init(rawValue: errno) ?? .EIO)
        guard error.code == .EEXIST, let marker = try readMarker(in: files), marker.clearEpoch != nil else { throw error }
        return marker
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

    /// Adds a failure that happened just now. Blocks like `latestClear()`.
    func append(_ failure: CaptureFailure) throws -> Bool {
        try append([.init(failure: failure, latestClear: latestClear())])
    }

    /// Adds the failures, oldest first, except for those that happened before the log was cleared or both files were lost, or
    /// for which that is not known. Returns whether any was added. Throws without adding any when the marker file is damaged
    /// or cannot be read, until the next clear replaces it, and `SharedStoreLockError.lockTimeout` when the lock stays taken.
    /// While the pending failures are drained, the lock is waited for until the latest deadline instead, after which this throws
    /// `SharedStoreLockError.cancelled`. The wait always has an end, even if the drains are over before.
    func append(_ failures: [PendingFailure]) throws -> Bool {
        let files = try findFiles()
        // Long enough for the drains that began before. One that begins later schedules a flush of its own.
        let untilDrained = pending.drainDeadline.map { ContinuousClock.now.duration(to: $0) / .seconds(1) } ?? 0
        let timeout = max(appendTimeout, untilDrained)
        // Asked again for every attempt, because the drain may begin while this is waiting.
        let shouldCancel = { pending.drainDeadline.map { $0 <= .now } ?? false }
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout, shouldCancel: shouldCancel) {
            var contents = try prepareForUpdate(in: files)
            let latestClear = contents.latestClear
            pending.keep(latestClear)
            let added = failures.filter { $0.isLater(than: latestClear) }.map(\.failure)
            guard !added.isEmpty else { return false }
            contents.failures = (contents.failures + added).suffix(Self.maxFailures)
            try write(contents, to: files.fileURL)
            return true
        }
    }

    /// Returns whether there was anything to erase, which includes a log that is damaged or cannot be read. Failures from
    /// before are not added any more either way, even when both files were damaged. Also replaces a marker file that is
    /// damaged or cannot be read. Throws `SharedStoreLockError.lockTimeout` without erasing anything when the lock stays
    /// taken, and `SharedStoreLockError.cancelled` once `shouldCancel` returns `true`. That is asked while waiting for the
    /// lock and once more before the first change, but not any more after that.
    func clear(timeout: TimeInterval = lockTimeout, shouldCancel: (() -> Bool)? = nil) throws -> Bool {
        let files = try findFiles()
        return try SharedStoreLock.withLock(lockURL: files.lockURL, timeout: timeout, shouldCancel: shouldCancel) {
            guard shouldCancel?() != true else { throw SharedStoreLockError.cancelled }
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
        startedAt = try container.decodeIfPresent(UInt64.self, forKey: .startedAt)
    }
}

extension CaptureFailureLog.Contents {
    /// An empty object holds no failures. Anything that is present must be intact.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decodeIfPresent(Int.self, forKey: .clearGeneration) ?? 0)
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
        clearStartedAt = try container.decodeIfPresent(UInt64.self, forKey: .clearStartedAt)
        failures = try container.decodeIfPresent([CaptureFailure].self, forKey: .failures) ?? []
    }

    fileprivate init(latestClear: CaptureFailureLog.ClearMarker, failures: [CaptureFailure] = []) {
        self.init(
            clearGeneration: latestClear.clearGeneration, clearEpoch: latestClear.clearEpoch, clearStartedAt: latestClear.startedAt,
            failures: failures,
        )
    }

    fileprivate var latestClear: CaptureFailureLog.ClearMarker {
        .init(clearGeneration: clearGeneration, clearEpoch: clearEpoch, startedAt: clearStartedAt)
    }

    /// Empty when the log was cleared since these were written. Without a marker, or with one of an earlier version that
    /// is behind the log, only the log knows the latest clear.
    fileprivate func after(_ marker: CaptureFailureLog.ClearMarker?) -> Self {
        guard let marker else { return self }
        if marker.isSameClear(as: latestClear) {
            var contents = self
            contents.clearStartedAt = marker.startedAt ?? clearStartedAt
            return contents
        }
        if marker.clearEpoch == nil, marker.clearGeneration <= clearGeneration {
            return self
        }
        return .init(latestClear: marker)
    }
}
