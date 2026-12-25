//
//  SharedStoreLock.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

/// Serializes writes to the shared capture history between the app and the packet tunnel.
///
/// Not reentrant: calling `withLock` again inside `body` with the same URL never returns. Hold it for one short, bounded
/// transaction at a time, because the other process waits meanwhile and iOS terminates a process that is suspended while
/// it holds a lock in the App Group container.
public enum SharedStoreLock {
    /// Runs `body` while no other thread or process holds the lock at `lockURL`, by default the one of the shared store.
    /// Throws a `POSIXError` without running `body` when the lock cannot be taken.
    public static func withLock<T>(lockURL: URL? = nil, _ body: () throws -> T) throws -> T {
        let descriptor = open((lockURL ?? defaultURL).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lastError() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw lastError() }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Next to the shared store. The file is never deleted: a new one would not exclude the holders of the old one.
    static let defaultURL: URL = ((try? ModelContainer.sharedDirectory()) ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("mudmouth-store.lock")

    private static func lastError() -> POSIXError {
        .init(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
