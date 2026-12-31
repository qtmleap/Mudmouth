//
//  HistoryErasureEpochTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOCore
import NIOEmbedded
import NIOHTTP1
import os
import SwiftData
import XCTest

/// Exchanges that still wait to be saved while the history is erased must not appear in it afterwards.
public final class HistoryErasureEpochTests: XCTestCase {
    // MARK: - File

    func testEveryErasureHasItsOwnEpoch() throws {
        let epochURL = try makeDirectory().appendingPathComponent("epoch.json")
        XCTAssertNil(try HistoryErasureEpoch.current(epochURL: epochURL))
        let first = try HistoryErasureEpoch.advance(epochURL: epochURL)
        XCTAssertEqual(try HistoryErasureEpoch.current(epochURL: epochURL), first)
        XCTAssertEqual(try permissions(of: epochURL), 0o600)
        // Not even a lost file makes one repeat.
        try FileManager.default.removeItem(at: epochURL)
        let second = try HistoryErasureEpoch.advance(epochURL: epochURL)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try HistoryErasureEpoch.current(epochURL: epochURL), second)
    }

    func testTheDefaultFileIsNextToTheStoreLock() throws {
        XCTAssertEqual(
            try HistoryErasureEpoch.defaultURL(),
            try SharedStoreLock.defaultURL().deletingLastPathComponent().appendingPathComponent("mudmouth-history-epoch.json"),
        )
    }

    func testTheFirstEpochIsStartedOnceAndNeverReplacesAnother() throws {
        let directory = try makeDirectory()
        let epochURL = directory.appendingPathComponent("epoch.json")
        let epochs = OSAllocatedUnfairLock(initialState: [String]())
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            guard let epoch = try? HistoryErasureEpoch.ensureCurrent(epochURL: epochURL) else { return }
            epochs.withLock { $0.append(epoch) }
        }
        let current = try XCTUnwrap(HistoryErasureEpoch.current(epochURL: epochURL))
        XCTAssertEqual(epochs.withLock { $0 }, Array(repeating: current, count: 32))
        XCTAssertEqual(try permissions(of: epochURL), 0o600)
        let latest = try HistoryErasureEpoch.advance(epochURL: epochURL)
        XCTAssertEqual(try HistoryErasureEpoch.ensureCurrent(epochURL: epochURL), latest)
        // Nothing else is left behind.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["epoch.json"])

        try FileManager.default.removeItem(at: epochURL)
        XCTAssertFalse(try [current, latest].contains(HistoryErasureEpoch.ensureCurrent(epochURL: epochURL)))

        let damaged = Data("damaged".utf8)
        try damaged.write(to: epochURL)
        XCTAssertThrowsError(try HistoryErasureEpoch.ensureCurrent(epochURL: epochURL))
        XCTAssertEqual(try Data(contentsOf: epochURL), damaged)
        XCTAssertThrowsError(try HistoryErasureEpoch.ensureCurrent(epochURL: directory.appendingPathComponent("missing/epoch.json")))
    }

    // MARK: - Queued exchanges

    /// Without the file, the history looks like it was never erased, which is what the exchange was captured in.
    func testAnExchangeQueuedBeforeTheFirstErasureIsNotSavedWhenTheFileIsLost() throws {
        for isReplaced in [false, true] {
            let rig = try makeRig()
            let queued = try SharedStoreLock.withLock(lockURL: rig.lockURL) {
                let queued = enqueue(message("/erased"), in: rig.store)
                try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
                try FileManager.default.removeItem(at: rig.epochURL)
                if isReplaced {
                    // By the next exchange, for example.
                    _ = try HistoryErasureEpoch.ensureCurrent(epochURL: rig.epochURL)
                }
                return queued
            }
            XCTAssertNil(queued.wait())
            XCTAssertEqual(try rig.paths(), [])
            XCTAssertFalse(rig.store.hasPendingChanges)
            // Whether it was erased is unknown only as long as there is no epoch to compare with.
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, isReplaced ? 0 : 1)
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), isReplaced ? nil : "save_failed")

            XCTAssertNotNil(rig.store.saveAndWait(message("/new")))
            XCTAssertEqual(try rig.paths(), ["/new"])
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults))
        }
    }

    func testAnExchangeQueuedBeforeAnErasureIsNotSavedAfterIt() throws {
        // Once while the first save waits for the lock, and once before the queue even looked at it.
        for isQueueBusy in [false, true] {
            let rig = try makeRig()
            XCTAssertNotNil(rig.store.saveAndWait(message("/saved")))
            // The history was erased before, so this does not depend on the file being new.
            try HistoryErasureEpoch.advance(epochURL: rig.epochURL)

            let queued = try SharedStoreLock.withLock(lockURL: rig.lockURL) {
                if isQueueBusy {
                    rig.store.writer.queue.suspend()
                }
                defer {
                    if isQueueBusy {
                        rig.store.writer.queue.resume()
                    }
                }
                let queued = ["/queued/1", "/queued/2"].map { enqueue(message($0), in: rig.store) }
                try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
                return queued
            }
            for result in queued {
                XCTAssertNil(result.wait(), "\(isQueueBusy)")
            }
            XCTAssertEqual(try rig.paths(), ["/saved"])
            assertNothingWasLost(in: rig)
            XCTAssertFalse(rig.store.hasPendingChanges)

            XCTAssertNotNil(rig.store.saveAndWait(message("/new")))
            XCTAssertEqual(try rig.paths(), ["/saved", "/new"])
            assertNothingWasLost(in: rig)
        }
    }

    /// It is not a part of the erased history, although it is captured before the erasure ends.
    func testAnExchangeCapturedDuringAnErasureIsSaved() throws {
        let rig = try makeRig()
        let queued = try SharedStoreLock.withLock(lockURL: rig.lockURL) {
            try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
            return enqueue(message("/new"), in: rig.store)
        }
        XCTAssertNotNil(queued.wait())
        XCTAssertEqual(try rig.paths(), ["/new"])
        assertNothingWasLost(in: rig)
    }

    func testAnErasedExchangeIsNoLossHoweverTheAttemptToSaveItEnds() async throws {
        for isDrained in [false, true] {
            let rig = try makeRig(lockTimeout: isDrained ? 30 : 0.3)
            let lock = open(rig.lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
            defer { close(lock) }
            let queued = ["/1", "/2"].map { enqueue(message($0), in: rig.store) }
            try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
            if isDrained {
                await rig.store.drain(lockDeadline: .now + .milliseconds(100), deadline: .now + .seconds(5))
            }
            for result in queued {
                XCTAssertNil(result.wait())
            }
            assertNothingWasLost(in: rig)
        }
    }

    /// The exchange is buffered by the recorder when the history is erased: its response has not arrived yet, or the end of
    /// it is still being written. The store only gets to know it afterwards.
    func testAnExchangeStillBufferedByTheRecorderIsCoveredByAnErasure() throws {
        for isAnswered in [false, true] {
            let rig = try makeRig()
            let recorder = rig.makeRecorder()
            let written = EmbeddedEventLoop().makePromise(of: Void.self)
            recorder.requestHead(requestHead("/erased"))
            if isAnswered {
                recorder.responseHead(.init(version: .http1_1, status: .ok))
                recorder.responseEnd(written: written.futureResult)
            }
            try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
            if !isAnswered {
                recorder.responseHead(.init(version: .http1_1, status: .ok))
                recorder.responseEnd(written: written.futureResult)
            }
            written.succeed(())
            XCTAssertFalse(rig.store.hasPendingChanges)
            XCTAssertEqual(try rig.paths(), [], "\(isAnswered)")
            assertNothingWasLost(in: rig)

            recorder.requestHead(requestHead("/new"))
            recorder.responseHead(.init(version: .http1_1, status: .ok))
            recorder.responseEnd()
            XCTAssertFalse(rig.store.hasPendingChanges)
            XCTAssertEqual(try rig.paths(), ["/new"], "\(isAnswered)")
            assertNothingWasLost(in: rig)
        }
    }

    // MARK: - Damaged file

    func testNothingIsSavedWhileTheEpochIsUnknown() throws {
        let damages: [(name: String, apply: (URL) throws -> Void)] = [
            ("damaged", { try Data("damaged".utf8).write(to: $0) }),
            ("empty", { try Data().write(to: $0) }),
            ("no epoch", { try Data("{}".utf8).write(to: $0) }),
            ("no UUID", { try Data(#"{"epoch":""}"#.utf8).write(to: $0) }),
            ("unreadable", { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: $0.path) }),
        ]
        for damage in damages {
            let rig = try makeRig()
            try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
            // Queued while the file was still intact.
            let queued = try SharedStoreLock.withLock(lockURL: rig.lockURL) {
                let queued = enqueue(message("/before"), in: rig.store)
                try damage.apply(rig.epochURL)
                return queued
            }
            XCTAssertNil(queued.wait(), damage.name)
            XCTAssertThrowsError(try HistoryErasureEpoch.current(epochURL: rig.epochURL), damage.name)
            XCTAssertNil(rig.store.saveAndWait(message("/damaged")), damage.name)
            // Whether they were erased is unknown, so the user is told that something is missing.
            XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 2, damage.name)
            XCTAssertEqual(ProxyRecorder.lastRecordingError(in: rig.defaults), "save_failed", damage.name)

            // Still unknown for what was queued before the file was replaced.
            let unknown = try SharedStoreLock.withLock(lockURL: rig.lockURL) {
                let unknown = enqueue(message("/unknown"), in: rig.store)
                try HistoryErasureEpoch.advance(epochURL: rig.epochURL)
                return unknown
            }
            XCTAssertNil(unknown.wait(), damage.name)
            XCTAssertEqual(try permissions(of: rig.epochURL), 0o600, damage.name)
            XCTAssertEqual(try rig.paths(), [], damage.name)
            XCTAssertNotNil(rig.store.saveAndWait(message("/new")), damage.name)
            XCTAssertEqual(try rig.paths(), ["/new"], damage.name)
            XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults), damage.name)
        }
    }

    // MARK: - Reset

    func testAnExchangeQueuedBeforeAResetIsNotSavedAfterIt() throws {
        let directory = try makeDirectory()
        let cache = SharedContainerCache()
        let container = try ModelContainer.openShared(in: cache, directory: { directory })
        let epochURL = directory.appendingPathComponent("mudmouth-history-epoch.json")
        let defaults = try makeDefaults()
        let store = try RecordStore(
            container: container, defaults: defaults, lockURL: SharedStoreLock.defaultURL(findDirectory: { directory }), epochURL: epochURL,
        )
        let storeURL = directory.appendingPathComponent("History/Mudmouth.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))
        store.writer.queue.suspend()
        let queued = enqueue(message("/queued"), in: store)
        let reset = Result { try ModelContainer.resetSharedStore(in: cache, directory: directory) }
        store.writer.queue.resume()
        try reset.get()
        XCTAssertNil(queued.wait())
        XCTAssertNotNil(try HistoryErasureEpoch.current(epochURL: epochURL))
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: defaults).count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path))
    }

    func testAResetDeletesNothingWhenTheEpochCannotAdvance() throws {
        let directory = try makeDirectory()
        let storeURLs = ["Mudmouth.sqlite", "History/Mudmouth.sqlite"].map { directory.appendingPathComponent($0) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("History"), withIntermediateDirectories: true)
        for storeURL in storeURLs {
            try Data("x".utf8).write(to: storeURL)
        }
        // Not empty, so that it cannot be replaced by a file.
        let blocker = directory.appendingPathComponent("mudmouth-history-epoch.json/blocker")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ModelContainer.resetSharedStore(in: .init(), directory: directory))
        for storeURL in storeURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path), storeURL.path)
        }
    }

    // MARK: - Helpers

    private struct Rig {
        let defaults: UserDefaults
        let container: ModelContainer
        let lockURL: URL
        let epochURL: URL
        let store: RecordStore

        /// Its store is another one than `store`, but uses the same queue and files.
        func makeRecorder() -> ProxyRecorder {
            let stores = RecordStoreProvider(
                defaults: defaults, open: { [container] in container }, lockURL: lockURL, epochURL: epochURL,
            )
            return .init(options: [.init(host: "example.com", paths: [], notify: false)], stores: stores) { true }
        }

        func paths() throws -> [String] {
            try container.makeContext().fetch(FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])).map(\.path)
        }
    }

    /// What became of an exchange that was enqueued without waiting for it.
    private final class SaveResult: Sendable {
        private let id = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        private let isFinished = DispatchSemaphore(value: 0)

        func finish(_ id: UUID?) {
            self.id.withLock { $0 = id }
            isFinished.signal()
        }

        func wait() -> UUID? {
            XCTAssertEqual(isFinished.wait(timeout: .now() + 10), .success)
            return id.withLock { $0 }
        }
    }

    private func enqueue(_ message: HTTP.MessageContainer, in store: RecordStore) -> SaveResult {
        let result = SaveResult()
        store.enqueue(message, isConsentGranted: { true }, completion: { result.finish($0) })
        return result
    }

    private func assertNothingWasLost(in rig: Rig, line: UInt = #line) {
        XCTAssertEqual(ProxyRecorder.droppedExchangeSummary(in: rig.defaults).count, 0, line: line)
        XCTAssertNil(ProxyRecorder.lastRecordingError(in: rig.defaults), line: line)
    }

    private func makeRig(lockTimeout: TimeInterval = 5) throws -> Rig {
        let directory = try makeDirectory()
        let defaults = try makeDefaults()
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let lockURL = directory.appendingPathComponent("test.lock")
        let epochURL = directory.appendingPathComponent("epoch.json")
        let store = RecordStore(
            container: container, defaults: defaults, lockURL: lockURL, lockTimeout: lockTimeout, epochURL: epochURL,
        )
        return .init(defaults: defaults, container: container, lockURL: lockURL, epochURL: epochURL, store: store)
    }

    private func requestHead(_ path: String) -> HTTPRequestHead {
        .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": "example.com"])
    }

    private func message(_ path: String) -> HTTP.MessageContainer {
        .init(
            request: .init(head: requestHead(path)),
            response: .init(head: .init(version: .http1_1, status: .ok)),
        )
    }

    private func permissions(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MudmouthTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
