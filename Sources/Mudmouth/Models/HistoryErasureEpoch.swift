//
//  HistoryErasureEpoch.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// Tells exchanges that were captured before the history was erased from later ones, in a file shared by the app and the
/// packet tunnel. An exchange may still wait to be saved while the history is erased, and must not appear afterwards.
///
/// Every erasure has a random value of its own. Unlike a count, it cannot repeat after the file was lost or damaged.
public enum HistoryErasureEpoch {
    /// The content of the file.
    struct Marker: Codable, Sendable, Equatable {
        let epoch: String
        /// When the epoch started, see `now()`. Tells on which side of the erasure a request arrived whose process did not know
        /// about it yet. `nil` in a file of an earlier version.
        var startedAt: UInt64?
    }

    /// Nanoseconds of a clock that is the same for all processes, runs while the device sleeps and cannot be set.
    /// It starts again with the device.
    static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    /// The value of the latest erasure, or `nil` when there is no file. That does not mean that the history was never erased,
    /// because the file may have been lost since, so two `nil` must not be taken for the same epoch.
    /// Throws when the file is damaged or cannot be read, and `SharedStoreLockError.sharedContainerUnavailable` while the App
    /// Group container cannot be found. Needs no lock: the file is only ever replaced as a whole.
    /// - Parameter epochURL: The file to use, by default the one next to the shared store.
    public static func current(epochURL: URL? = nil) throws -> String? {
        try currentMarker(epochURL: epochURL)?.epoch
    }

    /// Blocks while the file is read, so never call it on an event loop. The same goes for everything else that uses the file.
    static func currentMarker(epochURL: URL? = nil) throws -> Marker? {
        let data: Data
        do {
            data = try Data(contentsOf: epochURL ?? defaultURL())
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let marker = try JSONDecoder().decode(Marker.self, from: data)
        guard UUID(uuidString: marker.epoch) != nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The epoch is not a UUID"))
        }
        return marker
    }

    /// Like `current(epochURL:)`, but starts the first epoch when there is no file. It identifies what is captured before the
    /// history is erased for the first time, or after the file was lost.
    ///
    /// Needs no lock: an epoch that another thread or process starts meanwhile is never replaced, but returned instead.
    /// Neither is a file that is damaged or cannot be read, for which this throws like `current(epochURL:)`.
    /// - Parameter epochURL: The file to use, by default the one next to the shared store.
    public static func ensureCurrent(epochURL: URL? = nil) throws -> String {
        try ensureCurrentMarker(epochURL: epochURL).epoch
    }

    static func ensureCurrentMarker(epochURL: URL? = nil) throws -> Marker {
        let url = try epochURL ?? defaultURL()
        if let marker = try currentMarker(epochURL: url) {
            return marker
        }
        // Written elsewhere first, so that nobody ever reads a part of it.
        let temporaryURL = url.appendingPathExtension(UUID().uuidString)
        defer { unlink(temporaryURL.path) }
        let marker = try writeNewMarker(to: temporaryURL)
        if renamex_np(temporaryURL.path, url.path, UInt32(RENAME_EXCL)) == 0 {
            return marker
        }
        let error = POSIXError(.init(rawValue: errno) ?? .EIO)
        guard error.code == .EEXIST, let marker = try currentMarker(epochURL: url) else { throw error }
        return marker
    }

    /// Starts a new epoch and returns it. Exchanges enqueued before are not saved any more. Also replaces a file that is
    /// damaged or cannot be read.
    ///
    /// Call it while holding the `SharedStoreLock` of the history, and before looking up or deleting what is to be erased.
    /// Do not erase anything when this throws: exchanges that are still queued would be saved afterwards.
    /// - Parameter epochURL: The file to use, by default the one next to the shared store.
    @discardableResult
    public static func advance(epochURL: URL? = nil) throws -> String {
        let url = try epochURL ?? defaultURL()
        // Replacing the file keeps its permissions, and with them the reason why it cannot be read.
        chmod(url.path, 0o600)
        return try writeNewMarker(to: url).epoch
    }

    /// Whatever arrived before the call counts as earlier than the new epoch, and whatever arrives after it returned as later.
    private static func writeNewMarker(to url: URL) throws -> Marker {
        let marker = Marker(epoch: UUID().uuidString, startedAt: now())
        try JSONEncoder().encode(marker)
            .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // A new file has the default permissions.
        chmod(url.path, 0o600)
        return marker
    }

    /// Next to the shared store. The file is never deleted: without it, nothing that is still queued can be saved.
    /// Throws `SharedStoreLockError.sharedContainerUnavailable` while the App Group container cannot be found.
    public static func defaultURL() throws -> URL {
        try url(in: SharedStoreLock.sharedDirectory())
    }

    static func url(in directory: URL) -> URL {
        directory.appendingPathComponent("mudmouth-history-epoch.json")
    }
}
