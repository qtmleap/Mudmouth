//
//  HistoryEpochCache.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

/// When a request arrived, as far as erasures of the history are concerned.
struct HistoryArrival: Sendable {
    /// The last epoch that was known by then, which another process may have ended already. `nil` when none was known.
    let epoch: String?
    /// See `HistoryErasureEpoch.Marker.startedAt`.
    let instant: UInt64

    /// Whether the history was not erased between the arrival and the start of `marker`, the current one. Either is enough:
    /// - Its epoch was known already when the request arrived. No epoch ever repeats, so none has ended since.
    /// - The request arrived after that epoch started. An epoch that started before the device did only seems to be later, which
    ///   never keeps an exchange that was erased. The first rule covers such an epoch, because it was there to be read.
    func belongs(to marker: HistoryErasureEpoch.Marker) -> Bool {
        guard let epoch else { return false }
        return epoch == marker.epoch || marker.startedAt.map { instant > $0 } ?? false
    }

    /// `false` when it is unknown.
    func isErased(asOf marker: HistoryErasureEpoch.Marker?) -> Bool {
        guard epoch != nil, let marker else { return false }
        return !belongs(to: marker)
    }
}

/// The last known epoch of the history, for the event loop that forwards traffic: that must never wait for the file, because
/// every connection of the tunnel shares it. The file is only read on `queue`, or by callers that may block.
final class HistoryEpochCache: Sendable {
    /// How the file is accessed, replaceable so tests can block it.
    struct Storage: Sendable {
        var current: @Sendable () throws -> HistoryErasureEpoch.Marker?
        var ensureCurrent: @Sendable () throws -> HistoryErasureEpoch.Marker

        init(epochURL: URL? = nil) {
            current = { try HistoryErasureEpoch.currentMarker(epochURL: epochURL) }
            ensureCurrent = { try HistoryErasureEpoch.ensureCurrentMarker(epochURL: epochURL) }
        }
    }

    private struct State {
        var latest: HistoryErasureEpoch.Marker?
        var isRefreshing = false
    }

    private let storage: Storage
    private let queue = DispatchQueue(label: "jp.qleap.mudmouth.epoch", qos: .utility)
    /// Never held while the file is accessed.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Reads the file, and starts the first epoch if there is none, so do not call it on an event loop. Without a readable file
    /// every arrival tries again in the background.
    init(storage: Storage) {
        self.storage = storage
        load()
    }

    /// The last one that could be read. It stays when the file cannot be read later: what is saved is checked against the file.
    var latest: HistoryErasureEpoch.Marker? {
        state.withLock { $0.latest }
    }

    // MARK: Without blocking

    /// For a request that arrives now.
    func arrival() -> HistoryArrival {
        let arrival = HistoryArrival(epoch: latest?.epoch, instant: HistoryErasureEpoch.now())
        if arrival.epoch == nil {
            refresh()
        }
        return arrival
    }

    /// Reads the file in the background, at most once at a time however long that takes.
    func refresh() {
        let isIdle = state.withLock { state in
            defer { state.isRefreshing = true }
            return !state.isRefreshing
        }
        guard isIdle else { return }
        queue.async { [self] in
            load()
            state.withLock { $0.isRefreshing = false }
        }
    }

    /// Notices an erasure that happened before the call, unless the file cannot be read by `deadline`. Never starts an epoch.
    func update(by deadline: ContinuousClock.Instant) async {
        queue.async { [self] in
            keep(try? storage.current())
        }
        _ = await queue.finishesPendingWork(by: deadline)
    }

    // MARK: Blocking

    /// What the file contains right now.
    func current() throws -> HistoryErasureEpoch.Marker? {
        try storage.current()
    }

    /// Like `arrival()`, but with what the file contains right now.
    func currentArrival() -> HistoryArrival {
        // First, so that an erasure meanwhile covers it.
        let instant = HistoryErasureEpoch.now()
        return .init(epoch: try? storage.ensureCurrent().epoch, instant: instant)
    }

    private func load() {
        keep(try? storage.ensureCurrent())
    }

    private func keep(_ marker: HistoryErasureEpoch.Marker?) {
        guard let marker else { return }
        state.withLock { $0.latest = marker }
    }
}
