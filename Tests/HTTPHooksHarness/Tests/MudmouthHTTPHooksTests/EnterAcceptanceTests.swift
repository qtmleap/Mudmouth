//
//  EnterAcceptanceTests.swift
//  MudmouthHTTPHooksTests
//
//  The side effects of an enter phase happen exactly when its result is committed.
//

import Foundation
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import XCTest

@available(macOS 14, iOS 17, *)
final class EnterAcceptanceTests: XCTestCase {
    private static let phases: [HTTPPluginPhase] = [.requestEnter, .responseEnter]
    private static let answer = #"{"ok":true}"#

    // MARK: Accepted

    func testAnAcceptedResultIsCommittedOnceAfterTheFinalCheck() async throws {
        for (phase, body) in Self.phases.flatMap({ [($0, Data(Fixture.mutated.utf8)), ($0, nil)] }) {
            try await run(phase) { scene in
                scene.rig.processor.setResult(phase, .success(body))
                try await scene.suspendFinalCheck()
                XCTAssertEqual(scene.accepted.count, 0, "\(phase): the final check is still running")

                await scene.finalCheck.open()
                let expected = body == nil ? scene.original : Fixture.mutated
                try await expectEqual(scene.forwarded(), [expected], "\(phase)")
                try await expectTrue(scene.rig.eventually { scene.accepted.count == 1 }, "\(phase)")
                // Neither the leave phase nor the deadline commits it again.
                await scene.rig.loop.advanceTime(by: .seconds(20))
                try await scene.rig.quiet()
                XCTAssertEqual(scene.accepted.count, 1, "\(phase)")
            }
        }
    }

    func testABlockedCommitDelaysNeitherTheMessageNorTheEventLoop() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                let mayReturn = DispatchSemaphore(value: 0)
                scene.rig.processor.onAccept = { [accepted = scene.accepted] in
                    mayReturn.wait()
                    accepted.increment()
                }
                await scene.finalCheck.open()
                try await scene.start()
                try await expectEqual(scene.forwarded(), [scene.original], "\(phase)")
                XCTAssertEqual(scene.accepted.count, 0, "\(phase)")
                mayReturn.signal()
                try await expectTrue(scene.rig.eventually { scene.accepted.count == 1 }, "\(phase)")
            }
        }
    }

    func testAResultThatIsStillAuthorizedIsCommitted() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                let checks = scene.replaceBody { true }
                try await scene.suspendFinalCheck()
                XCTAssertEqual(checks.count, 0, "\(phase): the general check comes first")

                await scene.finalCheck.open()
                try await expectEqual(scene.forwarded(), [Fixture.mutated], "\(phase)")
                try await expectTrue(scene.rig.eventually { scene.accepted.count == 1 }, "\(phase)")
                await scene.rig.loop.advanceTime(by: .seconds(20))
                try await scene.rig.quiet()
                XCTAssertEqual(scene.accepted.count, 1, "\(phase)")
                XCTAssertEqual(checks.count, 1, "\(phase)")
            }
        }
    }

    func testAResultWithoutItsOwnCheckOnlyNeedsTheGeneralOne() async throws {
        for (phase, isAuthorized) in Self.phases.flatMap({ [($0, true), ($0, false)] }) {
            try await run(phase) { scene in
                scene.rig.processor.setResult(phase, .success(Data(Fixture.mutated.utf8)))
                XCTAssertNil(scene.rig.processor.isResultAuthorized)
                try await scene.suspendFinalCheck()
                scene.rig.processor.setAuthorized(isAuthorized)
                await scene.finalCheck.open()
                if isAuthorized {
                    try await expectEqual(scene.forwarded(), [Fixture.mutated], "\(phase)")
                    try await expectTrue(scene.rig.eventually { scene.accepted.count == 1 }, "\(phase)")
                } else {
                    try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                    try await scene.assertDiscarded(isClosed: true)
                }
            }
        }
    }

    // MARK: Discarded

    /// The general check still succeeds: only a contributor of this result was revoked.
    func testAResultThatIsNoLongerAuthorizedIsDiscarded() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                let checks = scene.replaceBody { false }
                await scene.finalCheck.open()
                try await scene.start()
                try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                try await scene.assertDiscarded(isClosed: true)
                XCTAssertEqual(checks.count, 1, "\(phase)")
                XCTAssertEqual(scene.rig.processor.authorizationCheckCount, scene.finalNumber, "\(phase)")
                try await expectTrue(scene.rig.processor.isAuthorized(), "\(phase)")
            }
        }
    }

    func testAnAuthorizedResultCannotReplaceTheGeneralCheck() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                let checks = scene.replaceBody { true }
                try await scene.suspendFinalCheck()
                scene.rig.processor.setAuthorized(false)
                await scene.finalCheck.open()
                try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                try await scene.assertDiscarded(isClosed: true)
                XCTAssertEqual(checks.count, 0, "\(phase)")
            }
        }
    }

    func testADeadlineDuringTheCheckOfTheResultDiscardsIt() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                let resultCheck = Gate()
                let checks = scene.replaceBody {
                    await resultCheck.wait()
                    return true
                }
                await scene.finalCheck.open()
                try await scene.start()
                try await expectTrue(scene.rig.eventually { checks.count == 1 }, "\(phase)")
                await scene.rig.loop.advanceTime(by: .seconds(5))
                let bodies = try await scene.forwarded()
                // Its late success must not matter any more.
                await resultCheck.open()
                XCTAssertEqual(bodies, [scene.original], "\(phase): the original is forwarded instead")
                try await scene.assertDiscarded()
                try await expectEqual(scene.forwarded(), [scene.original], "\(phase)")
                XCTAssertTrue(scene.rig.downstream.isActive, "\(phase)")
            }
        }
    }

    func testADeadlineDuringTheFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                try await scene.suspendFinalCheck()
                await scene.rig.loop.advanceTime(by: .seconds(5))
                try await expectEqual(scene.forwarded(), [scene.original], "\(phase): the original is forwarded instead")
                try await scene.assertDiscarded()
                XCTAssertTrue(scene.rig.downstream.isActive, "\(phase)")
            }
        }
    }

    func testAnOverflowDuringTheFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase, limits: .init(queuedParts: 2)) { scene in
                try await scene.suspendFinalCheck()
                try await scene.sendFollowing()
                let bodies = try await scene.forwarded(count: 2)
                XCTAssertEqual(bodies.first, scene.original, "\(phase)")
                XCTAssertEqual(bodies.count, 2, "\(phase)")
                try await scene.assertDiscarded()
            }
        }
    }

    func testAnAbortDuringTheFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                try await scene.suspendFinalCheck()
                try await scene.fire { $0.fireUserInboundEventTriggered(HTTPHookAbort()) }
                try await scene.assertDiscarded(isClosed: true)
            }
        }
    }

    func testAClosedConnectionDuringTheFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                try await scene.suspendFinalCheck()
                // The client is gone. A close from the other side would wait for the response instead.
                try await scene.fire { $0.fireChannelInactive() }
                try await scene.assertDiscarded(isClosed: true)
            }
        }
    }

    func testARejectedFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                try await scene.suspendFinalCheck()
                scene.rig.processor.setAuthorized(false)
                await scene.finalCheck.open()
                try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                try await scene.assertDiscarded(isClosed: true)
            }
        }
    }

    func testConsentWithdrawnDuringTheFinalCheckDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                try await scene.suspendFinalCheck()
                scene.rig.consent.set(false)
                await scene.finalCheck.open()
                try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                try await scene.assertDiscarded(isClosed: true)
            }
        }
    }

    /// Not even the check that replaces the suspended one answers.
    func testAFinalCheckThatNeverAnswersDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase, isRecheckHeld: true) { scene in
                try await scene.suspendFinalCheck()
                await scene.rig.loop.advanceTime(by: .seconds(5))
                await scene.rig.loop.advanceTime(by: .seconds(5))
                try await expectTrue(scene.rig.waitForClose(), "\(phase)")
                try await scene.assertDiscarded(isClosed: true)
            }
        }
    }

    func testAReplacementThatCannotBeAppliedDiscardsTheSideEffects() async throws {
        for phase in Self.phases {
            try await run(phase) { scene in
                scene.rig.processor.setResult(phase, .success(Data("not json".utf8)))
                await scene.finalCheck.open()
                try await scene.start()
                try await expectEqual(scene.forwarded(), [scene.original], "\(phase)")
                try await scene.assertDiscarded()
            }
        }
    }

    // MARK: Helpers

    /// One message that is about to enter `phase`. Its final authorization check waits for `finalCheck`.
    private struct Scene {
        let rig: Rig
        let phase: HTTPPluginPhase
        let accepted: Counter
        let finalCheck: Gate
        let finalNumber: Int

        var original: String {
            phase == .requestEnter ? Fixture.json : EnterAcceptanceTests.answer
        }

        func start() async throws {
            if phase == .requestEnter {
                try await rig.sendPost()
            } else {
                try await rig.sendJSONResponse(original)
            }
        }

        /// Makes the phase return a replacement with its own authorization check, whose calls are counted.
        func replaceBody(isAuthorized: @escaping @Sendable () async -> Bool) -> Counter {
            let checks = Counter()
            rig.processor.setResult(phase, .success(Data(Fixture.mutated.utf8)))
            rig.processor.isResultAuthorized = {
                checks.increment()
                return await isAuthorized()
            }
            return checks
        }

        func suspendFinalCheck() async throws {
            try await start()
            try await expectTrue(rig.eventually { rig.processor.authorizationCheckCount == finalNumber }, "\(phase)")
            try await rig.quiet()
            try await expectEqual(bodies(), [], "\(phase)")
        }

        func fire(_ event: @escaping @Sendable (ChannelPipeline) -> Void) async throws {
            let pipeline = rig.downstream.pipeline
            let done = rig.loop.submit { event(pipeline) }
            await rig.loop.run()
            try await done.get()
        }

        /// The next message in the same direction, whose parts are queued behind the suspended one.
        func sendFollowing() async throws {
            if phase == .requestEnter {
                try await rig.sendPost(uri: "/following")
            } else {
                try await rig.sendJSONResponse(#"{"following":true}"#)
            }
        }

        func forwarded(count: Int = 1) async throws -> [String] {
            _ = try await rig.eventually { try await bodies().count >= count }
            return try await bodies()
        }

        /// Lets the abandoned check succeed late, which must not matter any more.
        func assertDiscarded(isClosed: Bool = false, line: UInt = #line) async throws {
            await finalCheck.open()
            try await rig.quiet()
            // The queue of the callbacks is independent of the event loop.
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(accepted.count, 0, "\(phase)", line: line)
            if isClosed {
                try await expectEqual(bodies(), [], "\(phase)", line: line)
            }
        }

        private func bodies() async throws -> [String] {
            let wire = phase == .requestEnter ? try await rig.collectUpstream() : try await rig.collectDownstream()
            return wire.compactMap { part in
                guard case let .body(text) = part else { return nil }
                return text
            }
        }
    }

    private func run(
        _ phase: HTTPPluginPhase, limits: HTTPHookLimits = .init(), isRecheckHeld: Bool = false, _ body: (Scene) async throws -> Void,
    ) async throws {
        try await Rig.run(limits: limits) { rig in
            if phase == .responseEnter {
                // The second one is only answered by `sendFollowing`.
                for count in 1 ... 2 {
                    try await rig.sendPost()
                    try await expectTrue(rig.waitForPhase(.requestLeave, count: count))
                    try await rig.quiet()
                }
            }
            let (accepted, finalCheck) = (Counter(), Gate())
            let number = rig.processor.authorizationCheckCount + 2
            rig.processor.onAccept = { accepted.increment() }
            rig.processor.holdCheck = { check in
                if check == number || (isRecheckHeld && check == number + 1) {
                    await finalCheck.wait()
                }
            }
            do {
                try await body(Scene(rig: rig, phase: phase, accepted: accepted, finalCheck: finalCheck, finalNumber: number))
            } catch {
                await finalCheck.open()
                throw error
            }
            await finalCheck.open()
        }
    }
}

/// Ignores the cancellation of whoever waits.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
