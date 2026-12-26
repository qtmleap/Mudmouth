//
//  LeaveTaskTracker.swift
//  MudmouthHTTPHooks
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

/// Keeps `response.onLeave` callbacks that outlive their connection, so that they can still be bounded and cancelled.
///
/// The response was already forwarded, so an ordinary close must not cost the callback. Its handler is gone by then and no
/// longer receives an `HTTPHookAbort`, hence one tracker is shared by all connections that are shut down together.
public final class LeaveTaskTracker: @unchecked Sendable {
    // MARK: Lifecycle

    package init(budget: Budget = .process) {
        self.budget = budget
    }

    // MARK: Public

    /// For handlers that do not belong to a run with a tracker of its own.
    public static let shared = LeaveTaskTracker()

    // MARK: Package

    /// Shared by the trackers of overlapping runs. A cancelled callback counts until it really returned.
    package final class Budget: @unchecked Sendable {
        /// The packet tunnel has little memory, and the callbacks of all connections end up in one plugin runtime.
        package static let process = Budget(maxTasks: 16, maxBytes: 512 * 1024)

        package init(maxTasks: Int, maxBytes: Int) {
            self.maxTasks = maxTasks
            self.maxBytes = maxBytes
        }

        fileprivate func reserve(bytes: Int) -> Bool {
            lock.withLock {
                guard self.tasks < maxTasks, bytes <= maxBytes - self.bytes else { return false }
                self.tasks += 1
                self.bytes += bytes
                return true
            }
        }

        fileprivate func release(bytes: Int) {
            lock.withLock {
                self.tasks -= 1
                self.bytes -= bytes
            }
        }

        private let maxTasks: Int
        private let maxBytes: Int
        private let lock = NSLock()
        private var tasks = 0
        private var bytes = 0
    }

    /// Lets a running callback finish without its connection.
    /// - Parameter bytes: The bodies it retains.
    /// - Returns: `false` when there was no capacity left. The callback is cancelled then.
    package func adopt(_ task: Task<Void, Never>, bytes: Int) -> Bool {
        let id = UUID()
        let (isKept, isFull) = lock.withLock { () -> (Bool, Bool) in
            // A connection may close right after the run it belongs to.
            guard !invalidated else { return (false, false) }
            guard budget.reserve(bytes: bytes) else { return (false, true) }
            tasks[id] = task
            return (true, false)
        }
        guard isKept else {
            task.cancel()
            return !isFull
        }
        // Independent of the event loop, and correct for a callback that has already finished.
        Task {
            await task.value
            lock.withLock { _ = tasks.removeValue(forKey: id) }
            budget.release(bytes: bytes)
        }
        return true
    }

    /// Cancels every callback that outlived its connection.
    package func cancelAll() {
        // Outside of the lock, because cancellation handlers run synchronously.
        lock.withLock { Array(tasks.values) }.forEach { $0.cancel() }
    }

    /// Same as `cancelAll()`, but also for the callbacks of connections that have yet to close.
    package func invalidate() {
        lock.withLock { invalidated = true }
        cancelAll()
    }

    // MARK: Private

    private let budget: Budget
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var invalidated = false
}

@available(macOS 14, iOS 17, *)
extension HTTPHookHandler {
    /// A leave callback of an open connection, and the bodies it retains.
    struct Leave {
        let phase: HTTPPluginPhase
        let request: HTTPPluginRequest
        let responseBytes: Int
        var task: Task<Void, Never>?
    }

    enum LeaveResult {
        case completed
        case failed
        case cancelled
        /// The activation or consent ended before the callback ran.
        case revoked
    }

    static func runLeave(
        _ phase: HTTPPluginPhase, on processor: any HTTPPluginProcessing,
        request: HTTPPluginRequest, response: HTTPPluginResponse?,
    ) async -> LeaveResult {
        // A processor may also refuse because of the cancellation, which revokes nothing.
        guard await processor.isAuthorized() else { return Task.isCancelled ? .cancelled : .revoked }
        do {
            _ = try await processor.process(phase, request: request, response: response)
            return .completed
        } catch {
            return Task.isCancelled ? .cancelled : .failed
        }
    }

    /// The connection closed. `response.onLeave` was earned by a forwarded response and only ends early when `isAborted`.
    func endLeaves(_ leaves: [Leave], isAborted: Bool) {
        for leave in leaves {
            guard let task = leave.task else { continue }
            if isAborted || leave.phase != .responseLeave {
                task.cancel()
            } else if !leaveTracker.adopt(task, bytes: leave.request.body.count + leave.responseBytes) {
                report(.rejectedBusy, for: leave.request)
            }
        }
    }
}
