//
//  SharedStoreLock.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

public enum SharedStoreLockError: LocalizedError, Equatable {
    /// The App Group container cannot be found, so neither the shared files nor their locks can be reached.
    case sharedContainerUnavailable

    public var errorDescription: String? {
        switch self {
            case .sharedContainerUnavailable:
                NSLocalizedString("ERROR_APP_GROUP_UNAVAILABLE", bundle: .module, comment: "")
        }
    }
}

/// Serializes writes to the shared capture history between the app and the packet tunnel.
///
/// Not reentrant: calling `withLock` again inside `body` with the same URL never returns. Hold it for one short, bounded
/// transaction at a time, because the other process waits meanwhile and iOS terminates a process that is suspended while
/// it holds a lock in the App Group container.
public enum SharedStoreLock {
    /// Runs `body` while no other thread or process holds the lock at `lockURL`, by default the one of the shared store.
    /// Without running `body`, throws a `POSIXError` when the lock cannot be taken, and
    /// `SharedStoreLockError.sharedContainerUnavailable` when the shared store has no container to lock.
    public static func withLock<T>(lockURL: URL? = nil, _ body: () throws -> T) throws -> T {
        try withLock(at: lockURL ?? defaultURL(), body)
    }

    private static func withLock<T>(at lockURL: URL, _ body: () throws -> T) throws -> T {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lastError() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw lastError() }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Next to the shared store. The file is never deleted: a new one would not exclude the holders of the old one.
    static func defaultURL(findDirectory: () -> URL? = findSharedDirectory) throws -> URL {
        try sharedDirectory(findDirectory: findDirectory).appendingPathComponent("mudmouth-store.lock")
    }

    /// `nil` when the App Group container is unavailable. That can be temporary, so the result must not be kept.
    @Sendable
    static func findSharedDirectory() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.jp.qleap.intrcptr")
    }

    /// Looked up on every call, so a failure is never kept. There is no substitute: a lock or a file elsewhere would
    /// not be shared with the other process.
    static func sharedDirectory(findDirectory: () -> URL? = findSharedDirectory) throws -> URL {
        guard let directory = findDirectory() else { throw SharedStoreLockError.sharedContainerUnavailable }
        return directory
    }

    private static func lastError() -> POSIXError {
        .init(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
