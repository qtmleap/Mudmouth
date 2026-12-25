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
    /// Another thread or process kept the lock for longer than the caller was willing to wait.
    case lockTimeout
    /// The caller gave up before the lock was free.
    case cancelled

    public var errorDescription: String? {
        switch self {
            case .sharedContainerUnavailable:
                NSLocalizedString("ERROR_APP_GROUP_UNAVAILABLE", bundle: .module, comment: "")
            case .lockTimeout:
                NSLocalizedString("ERROR_SHARED_STORE_LOCK_TIMEOUT", bundle: .module, comment: "")
            case .cancelled:
                NSLocalizedString("ERROR_SHARED_STORE_LOCK_CANCELLED", bundle: .module, comment: "")
        }
    }
}

/// Serializes writes to the shared capture history between the app and the packet tunnel.
///
/// Not reentrant: calling `withLock` again inside `body` with the same URL never returns, or times out. Hold it for one
/// short, bounded transaction at a time, because the other process waits meanwhile and iOS terminates a process that is
/// suspended while it holds a lock in the App Group container.
public enum SharedStoreLock {
    /// Runs `body` while no other thread or process holds the lock at `lockURL`, by default the one of the shared store.
    /// Without running `body`, throws a `POSIXError` when the lock cannot be taken, and
    /// `SharedStoreLockError.sharedContainerUnavailable` when the shared store has no container to lock.
    /// - Parameter timeout: Seconds to block the calling thread at most until the lock is free, after which
    ///   `SharedStoreLockError.lockTimeout` is thrown. It does not limit `body`. `nil` waits as long as it takes.
    /// - Parameter shouldCancel: Asked on the calling thread before every attempt to take the lock, about every 10
    ///   milliseconds, even when `timeout` is `nil`. Once it returns `true`, `SharedStoreLockError.cancelled` is thrown, also
    ///   when the lock is free. It is not asked any more while `body` runs.
    public static func withLock<T>(
        lockURL: URL? = nil, timeout: TimeInterval? = nil, shouldCancel: (() -> Bool)? = nil, _ body: () throws -> T,
    ) throws -> T {
        try withLock(at: lockURL ?? defaultURL(), timeout: timeout, shouldCancel: shouldCancel, body)
    }

    private static func withLock<T>(
        at lockURL: URL, timeout: TimeInterval?, shouldCancel: (() -> Bool)?, _ body: () throws -> T,
    ) throws -> T {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lastError() }
        defer { close(descriptor) }
        if timeout != nil || shouldCancel != nil {
            try acquire(descriptor, timeout: timeout ?? .infinity, shouldCancel: shouldCancel)
        } else {
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { throw lastError() }
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// `flock` has no deadline of its own and cannot be cancelled, so a free lock is looked for every 10 milliseconds, and
    /// at least once unless the caller cancelled before.
    private static func acquire(_ descriptor: Int32, timeout: TimeInterval, shouldCancel: (() -> Bool)?) throws {
        // Not a `Date`, which jumps when the clock is set. Compared in seconds, because a `Duration` cannot be infinite.
        let start = ContinuousClock.now
        while true {
            guard shouldCancel?() != true else { throw SharedStoreLockError.cancelled }
            guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return }
            guard errno == EWOULDBLOCK || errno == EINTR else { throw lastError() }
            guard start.duration(to: .now) / .seconds(1) < timeout else { throw SharedStoreLockError.lockTimeout }
            usleep(10_000)
        }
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
