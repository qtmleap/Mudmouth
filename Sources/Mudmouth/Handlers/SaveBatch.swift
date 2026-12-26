//
//  SaveBatch.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftData

/// Saves several exchanges in one transaction, which takes hardly longer than saving one of them. Each still has an outcome
/// of its own: one that must not or cannot be saved does not affect the others.
///
/// Only for use on the queue of the writer, while the lock of the history is held.
struct SaveBatch {
    enum Outcome {
        case saved(UUID)
        /// Without consent or after an erasure. Not a loss.
        case unwanted
        case lost(ProxyRecorder.RecordingError)

        /// `nil` unless the exchange was saved.
        var recordID: UUID? {
            if case let .saved(id) = self { id } else { nil }
        }
    }

    /// Exchanges saved while the lock is held once. The host limit deletes more than this in one pass, so it is met right away.
    static let maxExchanges = 16
    /// Bytes saved in one transaction, as many as a single exchange can have. The tunnel has a small memory limit.
    static let maxBytes = 2 * HTTP.maxRecordedBodySize

    private let context: ModelContext
    private let operations: RecordStore.Operations
    /// `false` once a drain gave up on the exchange.
    private let isPending: (PendingSaves.Save) -> Bool
    private(set) var outcomes: [Int: Outcome] = [:]

    /// - Parameter epochURL: The file of the epoch. It cannot change while the lock is held.
    init(
        saving saves: [PendingSaves.Save],
        in context: ModelContext,
        epochURL: URL?,
        operations: RecordStore.Operations,
        isPending: @escaping (PendingSaves.Save) -> Bool,
    ) {
        self.context = context
        self.operations = operations
        self.isPending = isPending
        // Without a file it is unknown whether the history was erased, just like with one that is damaged.
        let current = try? HistoryErasureEpoch.current(epochURL: epochURL)
        commit(saves.filter { save in
            guard let current, let epoch = try? save.epoch.get() else {
                outcomes[save.id] = .lost(.saveFailed)
                return false
            }
            outcomes[save.id] = .unwanted
            return epoch == current
        })
    }

    private mutating func commit(_ saves: [PendingSaves.Save]) {
        let inserted = insert(saves.filter { isWanted($0) })
        guard !inserted.isEmpty else { return }
        // The app erases the history after a withdrawal, so nothing may be added to it from then on.
        let wanted = inserted.filter { isWanted($0.save) }
        guard wanted.count == inserted.count else {
            context.rollback()
            return commit(wanted.map(\.save))
        }
        do {
            try operations.save(context)
        } catch {
            // Otherwise the rejected objects stay pending and fail every later save as well.
            context.rollback()
            guard inserted.count > 1 else {
                outcomes[inserted[0].save.id] = .lost(.saveFailed)
                return
            }
            // One of them may be the reason, which must not cost the others.
            for (save, _) in inserted {
                outcomes[save.id] = .lost(.saveFailed)
                if isPending(save) {
                    commit([save])
                }
            }
            return
        }
        for (save, recordID) in inserted {
            outcomes[save.id] = .saved(recordID)
        }
    }

    private mutating func isWanted(_ save: PendingSaves.Save) -> Bool {
        guard !save.isWanted() else { return true }
        outcomes[save.id] = .unwanted
        return false
    }

    /// Inserts copies, because the objects of an attempt that is rolled back cannot be inserted again.
    private mutating func insert(_ saves: [PendingSaves.Save]) -> [(save: PendingSaves.Save, recordID: UUID)] {
        var groups: [String: RecordGroup] = [:]
        var inserted: [(save: PendingSaves.Save, recordID: UUID)] = []
        for save in saves {
            let host = save.message.request.host
            do {
                groups[host] = try groups[host] ?? operations.findGroup(host, context)
            } catch {
                // Not the same as a missing group: inserting one now could duplicate or replace the existing history.
                outcomes[save.id] = .lost(.fetchFailed)
                continue
            }
            let record = Record(container: save.message.copy())
            context.insert(record)
            if let group = groups[host] {
                group.records.append(record)
            } else {
                let group = RecordGroup(host: host, records: [record])
                context.insert(group)
                groups[host] = group
            }
            inserted.append((save, record.id))
        }
        return inserted
    }
}

private extension HTTP.MessageContainer {
    /// The bodies are shared with the copy until one of them changes.
    func copy() -> Self {
        .init(request: .init(copying: request), response: .init(copying: response))
    }
}
