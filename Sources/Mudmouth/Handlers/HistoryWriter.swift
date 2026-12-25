//
//  HistoryWriter.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import os
import SwiftData

/// The serial queue that writes to one history, with the only context that is used for it.
final class HistoryWriter: @unchecked Sendable {
    private struct WeakReference {
        weak var writer: HistoryWriter?
    }

    private static let writers = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: WeakReference]())

    let queue = DispatchQueue(label: "jp.qleap.mudmouth.history", autoreleaseFrequency: .workItem)
    /// Keeps the identifier of the container unique for as long as this writer can be found with it.
    private let container: ModelContainer
    private var openedContext: ModelContext?

    private init(container: ModelContainer) {
        self.container = container
    }

    /// The same one for every store of a container that is in use, for example the one of a tunnel run that just ended:
    /// SwiftData aborts the process when a context still knows a group that another context of its container deleted.
    static func shared(for container: ModelContainer) -> HistoryWriter {
        writers.withLock { writers in
            writers = writers.filter { $0.value.writer != nil }
            if let writer = writers[ObjectIdentifier(container)]?.writer {
                return writer
            }
            let writer = HistoryWriter(container: container)
            writers[ObjectIdentifier(container)] = .init(writer: writer)
            return writer
        }
    }

    /// Only for work on `queue`. Created there, because SwiftData may bind a context created on the main thread to it.
    var context: ModelContext {
        dispatchPrecondition(condition: .onQueue(queue))
        if let openedContext {
            return openedContext
        }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        openedContext = context
        return context
    }
}
