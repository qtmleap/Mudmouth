//
//  HistoryChangeNotifier.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

/// Tells other processes that the history changed, at most once per interval. The first change is announced
/// immediately and the ones that follow within the interval together at its end, so the last change is never missed.
final class HistoryChangeNotifier: Sendable {
    static let interval: Duration = .milliseconds(500)

    /// The limit applies to the whole process. Task-local only so that tests can replace it.
    @TaskLocal static var shared: HistoryChangeNotifier = .init()

    private struct State {
        var postedAt: ContinuousClock.Instant?
        var isScheduled = false
    }

    private enum Action {
        case post
        case schedule(Duration)
        case none
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let post: @Sendable () -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

    init(
        post: @escaping @Sendable () -> Void = HistoryChangeNotifier.postDarwinNotification,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        schedule: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = { delay, work in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (delay / .seconds(1)), execute: work)
        },
    ) {
        self.post = post
        self.now = now
        self.schedule = schedule
    }

    /// May be called from any thread, including the event loop forwarding traffic.
    func historyDidChange() {
        let action: Action = state.withLock { state in
            guard !state.isScheduled else { return .none }
            let current = now()
            if let postedAt = state.postedAt, current - postedAt < Self.interval {
                state.isScheduled = true
                return .schedule(Self.interval - (current - postedAt))
            }
            state.postedAt = current
            return .post
        }
        switch action {
            case .post:
                post()
            case let .schedule(delay):
                schedule(delay) { self.postScheduled() }
            case .none:
                break
        }
    }

    /// Announces a change that still waits for the end of the interval right away, because the process may end before.
    func flush() {
        postScheduled()
    }

    private func postScheduled() {
        let isPending = state.withLock { state in
            // Already announced by `flush()`.
            guard state.isScheduled else { return false }
            // Reset before posting, so a change that arrives meanwhile is announced again.
            state = State(postedAt: now())
            return true
        }
        if isPending {
            post()
        }
    }

    private static func postDarwinNotification() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(ProxyRecorder.historyDidChangeNotification as CFString),
            nil,
            nil,
            true,
        )
    }
}
