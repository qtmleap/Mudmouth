//
//  MITMRunHandle.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

/// Ends one run of the proxy, and no other. It exists before its run does, so a stop never has to wait for a start.
public final class MITMRunHandle: Sendable {
    // MARK: Public

    /// Whether the run was asked to end through this handle.
    public var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    /// Invalidates the run and returns at once. A run that has not begun never will; one that is starting or running accepts no
    /// further listener or connection, and what it has is closed in the background. May be called repeatedly, from any thread.
    public func cancel() {
        _ = requestEnd()
    }

    /// Same as `cancel()`, but also waits until the connections are closed and what was captured is written, with the
    /// time limits of `MITM.stopTunnel()`. Returns at once for a run that has not begun.
    public func stop() async {
        await requestEnd()?.value
    }

    // MARK: Internal

    init() {}

    /// Whether a start has taken this handle.
    var isAttached: Bool {
        state.withLock { $0.end != nil }
    }

    func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }

    /// Binds the handle to the run that just began. Atomic with `cancel()`: either this throws, or the cancellation calls `end`.
    /// - Parameter end: Invalidates the run before it returns. Harmless once the run is over.
    func attach(end: @escaping @Sendable () -> Task<Void, Never>) throws {
        try state.withLock { state in
            guard !state.isCancelled else { throw CancellationError() }
            guard state.end == nil else { throw LocalProxyChannels.Failure.alreadyRunning }
            state.end = end
        }
    }

    // MARK: Private

    private struct State {
        var isCancelled = false
        var end: (@Sendable () -> Task<Void, Never>)?
    }

    private func requestEnd() -> Task<Void, Never>? {
        let end = state.withLock { state in
            state.isCancelled = true
            return state.end
        }
        return end?()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
}
