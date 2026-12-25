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

    public var errorDescription: String? {
        switch self {
            case .appGroupUnavailable:
                NSLocalizedString("ERROR_APP_GROUP_UNAVAILABLE", bundle: .module, comment: "")
        }
    }
}

/// Keeps the opened shared container, so `openShared()` and `default` never use two containers for one file.
private final class SharedContainerCache: @unchecked Sendable {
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
    func reset(removing remove: () throws -> Void) rethrows {
        try lock.withLock {
            container = nil
            try remove()
        }
    }
}

public extension ModelContainer {
    /// The shared store, or an empty in-memory one when it cannot be opened. Captures kept in the latter are lost,
    /// so callers that can report a failure should use `openShared()`.
    static let `default`: ModelContainer = (try? openShared()) ?? fallbackInMemoryContainer

    /// Opens the capture history in the App Group container. The opened container is reused by later calls.
    static func openShared() throws -> ModelContainer {
        try sharedCache.container { try open(at: sharedStoreURL()) }
    }

    /// Permanently deletes the capture history. Never called automatically: only on an explicit user request,
    /// while the tunnel is stopped. Containers opened earlier must not be used afterwards.
    static func resetSharedStore() throws {
        try sharedCache.reset { try removeStore(at: sharedStoreURL()) }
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

    static func sharedDirectory() throws -> URL {
        guard let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.jp.qleap.intrcptr")
        else { throw SharedStoreError.appGroupUnavailable }
        return directory
    }

    private static func sharedStoreURL() throws -> URL {
        try sharedDirectory().appendingPathComponent("Mudmouth.sqlite")
    }

    static func open(at url: URL) throws -> ModelContainer {
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var directory = url.deletingLastPathComponent()
        try? directory.setResourceValues(excluded)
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
