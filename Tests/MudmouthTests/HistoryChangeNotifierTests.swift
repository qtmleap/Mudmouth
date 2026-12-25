//
//  HistoryChangeNotifierTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@testable import Mudmouth
import NIOHTTP1
import notify
import os
import SwiftData
import XCTest

@MainActor
public final class HistoryChangeNotifierTests: XCTestCase {
    func testBurstIsPostedOnceImmediatelyAndOnceAtTheEndOfTheInterval() throws {
        let probe = Probe()
        let notifier = probe.makeNotifier()
        for _ in 0 ..< 100 {
            notifier.historyDidChange()
        }
        XCTAssertEqual(probe.posts, 1)
        XCTAssertEqual(probe.delays, [.milliseconds(500)])

        // The last change of the burst is announced, and that post starts a new interval.
        probe.advance(by: .milliseconds(500))
        try probe.runScheduled()
        XCTAssertEqual(probe.posts, 2)
        probe.advance(by: .milliseconds(200))
        notifier.historyDidChange()
        XCTAssertEqual(probe.posts, 2)
        XCTAssertEqual(probe.delays, [.milliseconds(300)])
    }

    func testChangesFurtherApartArePostedImmediately() {
        let probe = Probe()
        let notifier = probe.makeNotifier()
        for expected in 1 ... 3 {
            notifier.historyDidChange()
            XCTAssertEqual(probe.posts, expected)
            probe.advance(by: .milliseconds(500))
        }
        XCTAssertEqual(probe.delays, [])
    }

    func testSavesAndChangedRecordingErrorsAreAnnounced() throws {
        let suite = "MudmouthTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let lockURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).lock")
        addTeardownBlock { try? FileManager.default.removeItem(at: lockURL) }
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        let container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        let store = RecordStore(container: container, defaults: defaults, lockURL: lockURL)
        var operations = RecordStore.Operations()
        operations.save = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let failing = RecordStore(container: container, defaults: defaults, operations: operations, lockURL: lockURL)

        let probe = Probe()
        try HistoryChangeNotifier.$shared.withValue(probe.makeNotifier()) {
            func posts(after change: () -> Void) throws -> Int {
                probe.advance(by: HistoryChangeNotifier.interval)
                let before = probe.posts
                change()
                while !probe.delays.isEmpty {
                    probe.advance(by: HistoryChangeNotifier.interval)
                    try probe.runScheduled()
                }
                return probe.posts - before
            }
            XCTAssertEqual(try posts { XCTAssertNotNil(store.saveAndWait(message())) }, 1)
            // One for the count of the lost exchanges and one for the reason.
            XCTAssertEqual(try posts { XCTAssertNil(failing.saveAndWait(message())) }, 2)
            // The same reason again is not a change, but one more exchange was lost.
            XCTAssertEqual(try posts { XCTAssertNil(failing.saveAndWait(message())) }, 1)
            XCTAssertEqual(try posts { ProxyRecorder.clearRecordingError(in: defaults) }, 1)
            XCTAssertEqual(try posts { ProxyRecorder.clearRecordingError(in: defaults) }, 0)
        }
    }

    /// Other processes may post the same system-wide notification, so only its arrival is checked.
    func testDarwinNotificationIsDelivered() async {
        XCTAssertEqual(ProxyRecorder.historyDidChangeNotification, "jp.qleap.mudmouth.historyDidChange")
        let received = expectation(description: "Darwin notification")
        received.assertForOverFulfill = false
        var token = NOTIFY_TOKEN_INVALID
        // Called on a background queue, so it must not inherit the isolation of the test.
        let status = notify_register_dispatch(ProxyRecorder.historyDidChangeNotification, &token, .global()) { @Sendable _ in
            received.fulfill()
        }
        XCTAssertEqual(status, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        HistoryChangeNotifier().historyDidChange()
        await fulfillment(of: [received], timeout: 5)
    }

    private func message() -> HTTP.MessageContainer {
        .init(
            request: .init(head: .init(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "example.com"])),
            response: .init(head: .init(version: .http1_1, status: .ok)),
        )
    }

    /// Counts the posts, with a clock and a scheduler that only move on request.
    private final class Probe: Sendable {
        private struct State {
            var posts = 0
            var now: ContinuousClock.Instant = .now
            var scheduled: [(delay: Duration, work: @Sendable () -> Void)] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var posts: Int { state.withLock { $0.posts } }
        var delays: [Duration] { state.withLock { $0.scheduled.map(\.delay) } }

        func makeNotifier() -> HistoryChangeNotifier {
            .init(
                post: { self.state.withLock { $0.posts += 1 } },
                now: { self.state.withLock { $0.now } },
                schedule: { delay, work in self.state.withLock { $0.scheduled.append((delay, work)) } },
            )
        }

        func advance(by duration: Duration) {
            state.withLock { $0.now += duration }
        }

        func runScheduled() throws {
            let next = state.withLock { $0.scheduled.isEmpty ? nil : $0.scheduled.removeFirst() }
            try XCTUnwrap(next).work()
        }
    }
}
