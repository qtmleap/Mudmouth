//
//  CertificateStatusTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

@testable import Mudmouth
import Observation
import os
import XCTest

private struct EmptyStorage: CAIdentityStorage {
    func readData(forKey _: String) throws -> Data? { nil }
    func writeData(_: Data, forKey _: String) throws {}
    func deleteData(forKey _: String) throws {}
    func readLegacyData(forKey _: String) throws -> Data? { nil }
}

/// The evaluation of the certificate may take long, so it must neither block the main actor nor end in the wrong order.
@MainActor
public final class CertificateStatusTests: XCTestCase {
    /// Evaluations that end when the test says so, whatever order they began in.
    private final class Evaluator: Sendable {
        private struct State {
            var evaluations: [CheckedContinuation<CertificateStatus, Never>] = []
            var ranOnMainThread = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var count: Int { state.withLock { $0.evaluations.count } }
        var ranOnMainThread: Bool { state.withLock { $0.ranOnMainThread } }

        func evaluate() async -> CertificateStatus {
            let isMainThread = pthread_main_np() != 0
            return await withCheckedContinuation { continuation in
                state.withLock { state in
                    state.evaluations.append(continuation)
                    state.ranOnMainThread = state.ranOnMainThread || isMainThread
                }
            }
        }

        func finish(_ index: Int, isVerified: Bool, isTrusted: Bool) {
            state.withLock { $0.evaluations[index] }.resume(returning: .init(isVerified: isVerified, isTrusted: isTrusted))
        }
    }

    func testOnlyTheLatestEvaluationIsPublished() async throws {
        let evaluator = Evaluator()
        let mudmouth = makeMudmouth(evaluator)
        let first = mudmouth.refreshCertificateStatus()
        try await waitForEvaluations(1, of: evaluator)
        let second = mudmouth.refreshCertificateStatus()
        try await waitForEvaluations(2, of: evaluator)
        XCTAssertFalse(mudmouth.isVerified)
        XCTAssertFalse(evaluator.ranOnMainThread)

        let isObserved = expectation(description: "Observed")
        withObservationTracking {
            _ = mudmouth.isTrusted
        } onChange: {
            isObserved.fulfill()
        }
        evaluator.finish(1, isVerified: true, isTrusted: true)
        _ = await second.value
        XCTAssertTrue(mudmouth.isVerified)
        XCTAssertTrue(mudmouth.isTrusted)
        await fulfillment(of: [isObserved], timeout: 5)

        // Began before the certificate was trusted.
        evaluator.finish(0, isVerified: true, isTrusted: false)
        let stale = await first.value
        XCTAssertFalse(stale.isTrusted)
        XCTAssertTrue(mudmouth.isTrusted)
    }

    func testAnEvaluationOfThePreviousCAIsNotPublished() async throws {
        let evaluator = Evaluator()
        let mudmouth = makeMudmouth(evaluator)
        let previous = mudmouth.refreshCertificateStatus()
        try await waitForEvaluations(1, of: evaluator)
        try await mudmouth.regenerateCAKeyPair()
        try await waitForEvaluations(2, of: evaluator)
        evaluator.finish(0, isVerified: true, isTrusted: true)
        _ = await previous.value
        XCTAssertFalse(mudmouth.isVerified)
        XCTAssertFalse(mudmouth.isTrusted)
        evaluator.finish(1, isVerified: true, isTrusted: false)
        for _ in 0 ..< 500 where !mudmouth.isVerified {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(mudmouth.isVerified)
        XCTAssertFalse(mudmouth.isTrusted)

        // Known at once, without waiting for the new one.
        try await mudmouth.regenerateCAKeyPair()
        XCTAssertFalse(mudmouth.isVerified)
        try await waitForEvaluations(3, of: evaluator)
        evaluator.finish(2, isVerified: false, isTrusted: false)
    }

    /// The tunnel is started with the result of its own check, even if the app becomes active meanwhile.
    func testTheRequiredTrustDoesNotDependOnOtherEvaluations() async throws {
        for isTrusted in [true, false] {
            let evaluator = Evaluator()
            let mudmouth = makeMudmouth(evaluator)
            let required = Task { try await mudmouth.requireTrustedCertificate() }
            try await waitForEvaluations(1, of: evaluator)
            let other = mudmouth.refreshCertificateStatus()
            try await waitForEvaluations(2, of: evaluator)
            evaluator.finish(1, isVerified: true, isTrusted: !isTrusted)
            _ = await other.value
            evaluator.finish(0, isVerified: true, isTrusted: isTrusted)
            let result = await required.result
            XCTAssertEqual((try? result.get()) != nil, isTrusted)
        }
    }

    func testACertificateThatWasNotInstalledIsNotTrusted() async {
        let mudmouth = Mudmouth(storage: EmptyStorage(), observeLifecycle: false)
        let status = await mudmouth.refreshCertificateStatus().value
        XCTAssertEqual(status, .init(isVerified: false, isTrusted: false))
    }

    // MARK: - Helpers

    private func makeMudmouth(_ evaluator: Evaluator) -> Mudmouth {
        .init(storage: EmptyStorage(), observeLifecycle: false, evaluateCertificateStatus: { _ in await evaluator.evaluate() })
    }

    private func waitForEvaluations(_ count: Int, of evaluator: Evaluator) async throws {
        for _ in 0 ..< 500 where evaluator.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(evaluator.count, count)
    }
}
