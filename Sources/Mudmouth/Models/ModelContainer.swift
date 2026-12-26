//
//  ModelContainer.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/16.
//

import Foundation
import SwiftData

/// Why the shared capture history cannot be reached at all.
public enum SharedStoreError: LocalizedError, Equatable {
    case appGroupUnavailable
    /// The captured traffic would end up in backups, so the history is not opened.
    case backupExclusionFailed

    public var errorDescription: String? {
        switch self {
            case .appGroupUnavailable:
                NSLocalizedString("ERROR_APP_GROUP_UNAVAILABLE", bundle: .module, comment: "")
            case .backupExclusionFailed:
                NSLocalizedString("ERROR_BACKUP_EXCLUSION_FAILED", bundle: .module, comment: "")
        }
    }
}

/// Keeps the opened shared container, so `openShared()` and `default` never use two containers for one file.
final class SharedContainerCache: @unchecked Sendable {
    private let lock = NSLock()
    private var container: ModelContainer?

    func container(orOpen open: () throws -> ModelContainer) throws -> ModelContainer {
        try lock.withLock {
            if let container {
                return container
            }
            let opened = try open()
            container = opened
            return opened
        }
    }

    /// Forgets the container before `remove` deletes its files, so the next open starts from the new store.
    /// `prepare` runs once nobody is opening the container any more, which can take long. The container stays when it throws.
    func reset(preparing prepare: () throws -> Void, removing remove: () throws -> Void) rethrows {
        try lock.withLock {
            try prepare()
            container = nil
            try remove()
        }
    }
}

/// Keeps a directory and everything in it out of backups. The steps are replaceable so tests can fail them.
struct BackupExclusion: Sendable {
    var exclude: @Sendable (URL) throws -> Void = { directory in
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    var isExcluded: @Sendable (URL) throws -> Bool = { directory in
        // A new URL, because the one that was changed may answer from its cache instead of the disk.
        try URL(fileURLWithPath: directory.path, isDirectory: true)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    /// Returns only when the exclusion was read back from the disk.
    func apply(to directory: URL) throws {
        try exclude(directory)
        guard try isExcluded(directory) else { throw SharedStoreError.backupExclusionFailed }
    }
}

public extension ModelContainer {
    /// The shared store, or an empty in-memory one when it cannot be opened. Captures kept in the latter are lost,
    /// so callers that can report a failure should use `openShared()`.
    static let `default`: ModelContainer = (try? openShared()) ?? fallbackInMemoryContainer

    /// Opens the capture history in the App Group container. The opened container is reused by later calls.
    /// Throws without opening it when it cannot be kept out of backups.
    static func openShared() throws -> ModelContainer {
        try openShared(in: sharedCache, directory: sharedDirectory)
    }

    /// Permanently deletes the capture history. Never called automatically: only on an explicit user request,
    /// while the tunnel is stopped. Containers opened earlier must not be used afterwards.
    ///
    /// Must not be called while holding the `SharedStoreLock` of the store. Blocks the calling thread for up to 5 seconds
    /// while someone else holds it, then throws `SharedStoreLockError.lockTimeout` without deleting anything.
    /// - Parameter shouldCancel: Asked on the calling thread about every 10 milliseconds while it waits, and once more right
    ///   before the first change. Once it returns `true`, `SharedStoreLockError.cancelled` is thrown without deleting
    ///   anything. It is not asked any more after that, so that the history is never erased only in part.
    static func resetSharedStore(shouldCancel: (() -> Bool)? = nil) throws {
        try resetSharedStore(in: sharedCache, directory: sharedDirectory(), shouldCancel: shouldCancel)
    }
}

extension ModelContainer {
    private static let sharedCache = SharedContainerCache()

    private static let fallbackInMemoryContainer: ModelContainer = {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        // Touches no file: this can only fail when the schema itself is invalid.
        // swiftlint:disable:next force_try
        return try! ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
    }()

    static func openShared(
        in cache: SharedContainerCache, directory: () throws -> URL, backupExclusion: BackupExclusion = .init(),
    ) throws -> ModelContainer {
        try cache.container { try open(at: storeURL(in: directory()), backupExclusion: backupExclusion) }
    }

    /// The lock comes first: without it the files stay, and so must the container that is open for them. Whoever holds it
    /// may also be opening the store, so waiting for it while the cache is locked could block both.
    /// Exchanges that are still queued belong to the old store, so the epoch ends before that is deleted.
    /// Whether to cancel is asked again after waiting for both, because the caller may have run out of time meanwhile.
    static func resetSharedStore(
        in cache: SharedContainerCache, directory: URL, lockTimeout: TimeInterval = 5.0, shouldCancel: (() -> Bool)? = nil,
    ) throws {
        let lockURL = try SharedStoreLock.defaultURL(findDirectory: { directory })
        try SharedStoreLock.withLock(lockURL: lockURL, timeout: lockTimeout, shouldCancel: shouldCancel) {
            try cache.reset(preparing: {
                guard shouldCancel?() != true else { throw SharedStoreLockError.cancelled }
                try HistoryErasureEpoch.advance(epochURL: HistoryErasureEpoch.url(in: directory))
            }, removing: {
                try removeStore(at: storeURL(in: directory))
            })
        }
    }

    private static func sharedDirectory() throws -> URL {
        guard let directory = SharedStoreLock.findSharedDirectory() else { throw SharedStoreError.appGroupUnavailable }
        return directory
    }

    private static func storeURL(in directory: URL) -> URL {
        directory.appendingPathComponent("Mudmouth.sqlite")
    }

    /// The directory is excluded from backups before the store is created in it, and nothing is created if that fails.
    static func open(at url: URL, backupExclusion: BackupExclusion = .init()) throws -> ModelContainer {
        try backupExclusion.apply(to: url.deletingLastPathComponent())
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
    }

    /// Removes the SQLite file and its siblings. Files that do not exist are not an error.
    static func removeStore(at url: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            do {
                try FileManager.default.removeItem(atPath: url.path + suffix)
            } catch CocoaError.fileNoSuchFile {
                continue
            }
        }
    }
}
