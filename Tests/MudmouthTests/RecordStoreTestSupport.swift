//
//  RecordStoreTestSupport.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import os
import SwiftData

/// Read by the closures of a store, which run on its queue.
final class TestFlag: Sendable {
    private let state: OSAllocatedUnfairLock<Bool>

    init(_ isOn: Bool) {
        state = .init(initialState: isOn)
    }

    var isOn: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

extension RecordStore {
    /// Blocks the calling thread, so this never returns if saving needs the main actor.
    /// - Parameter isPausing: Nothing else runs on the queue afterwards, such as a follow-up, until it is resumed.
    func saveAndWait(
        _ message: HTTP.MessageContainer, isPausing: Bool = false, isConsentGranted: @escaping @Sendable () -> Bool = { true },
    ) -> UUID? {
        let result = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        let isSaved = DispatchSemaphore(value: 0)
        enqueue(message, isConsentGranted: isConsentGranted) { [writer] id in
            if isPausing {
                writer.queue.suspend()
            }
            result.withLock { $0 = id }
            isSaved.signal()
        }
        isSaved.wait()
        return result.withLock { $0 }
    }

    /// Whether anything is left behind in the context the store writes with.
    var hasPendingChanges: Bool {
        let result = OSAllocatedUnfairLock(initialState: false)
        let isRead = DispatchSemaphore(value: 0)
        writer.queue.async { [writer] in
            let hasChanges = writer.context.hasChanges
            result.withLock { $0 = hasChanges }
            isRead.signal()
        }
        isRead.wait()
        return result.withLock { $0 }
    }
}

extension ModelContainer {
    /// Reads what is really stored. The main context would still know the objects that the store deleted since, which
    /// can abort the process.
    func makeContext() -> ModelContext {
        let context = ModelContext(self)
        context.autosaveEnabled = false
        return context
    }
}
