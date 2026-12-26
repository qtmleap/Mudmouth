//
//  DispatchQueue.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os

extension DispatchQueue {
    /// Suspends until everything submitted to this serial queue so far has run, but not beyond `deadline`. Returns whether
    /// it has. No thread is blocked, and a cancelled task waits just as long.
    func finishesPendingWork(by deadline: ContinuousClock.Instant) async -> Bool {
        await withCheckedContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: continuation)
            let resume: @Sendable (Bool) -> Void = { isFinished in
                let continuation = waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }
                continuation?.resume(returning: isFinished)
            }
            async { resume(true) }
            let remaining = ContinuousClock.now.duration(to: deadline) / .seconds(1)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, remaining)) { resume(false) }
        }
    }
}
