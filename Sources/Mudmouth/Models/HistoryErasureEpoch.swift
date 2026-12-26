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
    private struct Marker: Codable {
        let epoch: String
    }

    /// The value of the latest erasure, or `nil` when there is no file because the history was never erased.
    /// Throws when the file is damaged or cannot be read, and `SharedStoreLockError.sharedContainerUnavailable` while the App
    /// Group container cannot be found. Needs no lock: the file is only ever replaced as a whole.
    /// - Parameter epochURL: The file to use, by default the one next to the shared store.
    public static func current(epochURL: URL? = nil) throws -> String? {
        let data: Data
        do {
            data = try Data(contentsOf: epochURL ?? defaultURL())
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let epoch = try JSONDecoder().decode(Marker.self, from: data).epoch
        guard UUID(uuidString: epoch) != nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The epoch is not a UUID"))
        }
        return epoch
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
        let epoch = UUID().uuidString
        let data = try JSONEncoder().encode(Marker(epoch: epoch))
        // Replacing the file keeps its permissions, and with them the reason why it cannot be read.
        chmod(url.path, 0o600)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // A new file has the default ones instead.
        chmod(url.path, 0o600)
        return epoch
    }

    /// Next to the shared store. The file is never deleted: without it, an erasure would look like it never happened.
    /// Throws `SharedStoreLockError.sharedContainerUnavailable` while the App Group container cannot be found.
    public static func defaultURL() throws -> URL {
        try url(in: SharedStoreLock.sharedDirectory())
    }

    static func url(in directory: URL) -> URL {
        directory.appendingPathComponent("mudmouth-history-epoch.json")
    }
}
