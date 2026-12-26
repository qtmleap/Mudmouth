import Foundation
import MudmouthHTTPHooks
import NIOCore
import XCTest

/// `response.onLeave` was earned by a forwarded response. Actual TCP connections, because the order in which they close is
/// what used to cancel it.
@available(macOS 14, iOS 17, *)
final class LeaveCompletionTests: XCTestCase {
    func testResponseLeaveCompletesAfterTheOriginClosesTheConnection() async throws {
        try await LeaveRig.run { rig in
            let client = try await rig.exchange(originCloses: true)
            try await rig.waitUntilClosed(client)
            try await rig.assertLeaveCompletes()
        }
    }

    func testResponseLeaveCompletesAfterTheClientClosesTheConnection() async throws {
        try await LeaveRig.run { rig in
            let client = try await rig.exchange(originCloses: false)
            try await client.close().get()
            try await rig.waitUntilClosed(client)
            try await rig.assertLeaveCompletes()
        }
    }

    /// The failed write of a later response closes the connection as well.
    func testResponseLeaveCompletesAfterALaterResponseCannotBeWritten() async throws {
        try await Rig.run(leaveTracker: LeaveTaskTracker(budget: .init(maxTasks: 4, maxBytes: 4096))) { rig in
            rig.processor.gate(.responseLeave)
            try await rig.sendPost()
            _ = try await rig.waitUpstream(3)
            try await rig.sendJSONResponse(Fixture.json)
            try await expectTrue(rig.waitForPhase(.responseLeave))
            try await rig.sendPost()
            _ = try await rig.waitUpstream(6)
            rig.downstreamControl.failEnd = ChannelError.ioOnClosedChannel
            try await rig.sendJSONResponse(Fixture.json)
            try await expectTrue(rig.waitForClose())
            try await rig.quiet()
            XCTAssertFalse(rig.recorder.all.contains("cancel response.onLeave"))
        }
    }

    func testAbortCancelsAResponseLeaveOfAnOpenConnection() async throws {
        try await LeaveRig.run { rig in
            _ = try await rig.exchange(originCloses: false)
            XCTAssertFalse(rig.isCancelled)
            try await rig.abort()
            try await expectTrue(rig.eventually { rig.isCancelled })
        }
    }

    /// The handler of the closed connection does not receive the event any more.
    func testAbortOfOneConnectionCancelsAResponseLeaveThatOutlivedAnother() async throws {
        try await LeaveRig.run { rig in
            try await rig.waitUntilClosed(rig.exchange(originCloses: true))
            XCTAssertFalse(rig.isCancelled)
            _ = try await rig.connect()
            try await rig.abort()
            try await expectTrue(rig.eventually { rig.isCancelled })
        }
    }

    func testAnInvalidatedTrackerCancelsWhatItHasAndWhatStillArrives() async throws {
        try await LeaveRig.run { rig in
            try await rig.waitUntilClosed(rig.exchange(originCloses: true))
            let open = try await rig.exchange(originCloses: false)
            XCTAssertEqual(rig.cancellations, 0)
            rig.tracker.invalidate()
            try await expectTrue(rig.eventually { rig.cancellations == 1 })
            try await open.close().get()
            try await expectTrue(rig.eventually { rig.cancellations == 2 })
            XCTAssertEqual(rig.diagnostics.matching(prefix: "rejectedBusy"), [], "a shutdown is not a lack of capacity")
        }
    }

    func testWithdrawnConsentCancelsAResponseLeaveWhenTheConnectionCloses() async throws {
        try await LeaveRig.run { rig in
            let client = try await rig.exchange(originCloses: false)
            rig.consent.set(false)
            try await client.close().get()
            try await expectTrue(rig.eventually { rig.isCancelled })
        }
    }

    func testRevokedActivationCancelsAResponseLeaveThatOutlivedItsConnection() async throws {
        try await LeaveRig.run { rig in
            try await rig.waitUntilClosed(rig.exchange(originCloses: true))
            _ = try await rig.connect()
            rig.processor.isActive.set(false)
            try await rig.send()
            try await expectTrue(rig.eventually { rig.isCancelled })
        }
    }

    /// Cancelling `request.onLeave` makes the processor refuse it, which must not count as a revocation.
    func testCancelledRequestLeaveDoesNotCancelTheResponseLeaveOfAnotherConnection() async throws {
        try await LeaveRig.run { rig in
            try await rig.waitUntilClosed(rig.exchange(originCloses: true))
            // The response of this exchange never comes, so only its `request.onLeave` runs, and waits to be authorized.
            rig.originIsSilent.set(true)
            rig.processor.isRequestLeaveHeld.set(true)
            let client = try await rig.connect()
            try await rig.send()
            try await expectTrue(rig.eventually { rig.processor.events.all.contains("request leave waits") })
            try await client.close().get()
            try await expectTrue(rig.eventually { rig.processor.events.all.contains("request leave refused") })
            try await rig.waitUntilClosed(client)
            try await rig.assertLeaveCompletes()
        }
    }

    // MARK: Capacity

    func testAResponseLeaveBeyondTheProcessWideLimitIsCancelledAndReported() async throws {
        for budget in [LeaveTaskTracker.Budget(maxTasks: 1, maxBytes: 1024), .init(maxTasks: 8, maxBytes: LeaveRig.body.utf8.count * 3)] {
            try await LeaveRig.run(budget: budget) { rig in
                try await rig.waitUntilClosed(rig.exchange(originCloses: true))
                XCTAssertEqual(rig.diagnostics.matching(prefix: "rejectedBusy"), [])
                // The second one is cancelled so early that it may not even have started.
                rig.originCloses.set(true)
                let client = try await rig.connect()
                try await rig.send()
                try await rig.waitUntilClosed(client)
                try await expectTrue(rig.eventually { rig.diagnostics.matching(prefix: "rejectedBusy") == ["rejectedBusy api.example.com"] })
                rig.processor.isLeaveHeld.set(false)
                try await expectTrue(rig.eventually { rig.completions == 1 })
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertEqual(rig.completions, 1)
                XCTAssertEqual(rig.diagnostics.matching(prefix: "failed"), [], "it is only reported once")
            }
        }
    }

    func testTheBudgetIsSharedByTrackersAndFreedWhenACallbackReturned() async throws {
        let budget = LeaveTaskTracker.Budget(maxTasks: 1, maxBytes: 10)
        let (first, second) = (LeaveTaskTracker(budget: budget), LeaveTaskTracker(budget: budget))
        let mayReturn = Flag(false)
        // Ignores its cancellation, so it still retains its bodies.
        let stubborn = Task {
            while !mayReturn.get {
                await Task.yield()
            }
        }
        XCTAssertTrue(first.adopt(stubborn, bytes: 10))
        first.cancelAll()
        XCTAssertTrue(stubborn.isCancelled)
        let rejected = Task { _ = try? await Task.sleep(for: .seconds(30)) }
        XCTAssertFalse(second.adopt(rejected, bytes: 0))
        XCTAssertTrue(rejected.isCancelled)
        mayReturn.set(true)
        await stubborn.value

        var isFree = false
        for _ in 0 ..< 500 where !isFree {
            isFree = second.adopt(Task {}, bytes: 10)
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(isFree)
    }
}
