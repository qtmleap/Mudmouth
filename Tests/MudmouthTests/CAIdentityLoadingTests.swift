//
//  CAIdentityLoadingTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import KeychainAccess
@testable import Mudmouth
import os
import X509
import XCTest

/// Counts every access, and answers only when the test says so, like a Keychain that is busy.
private final class SlowStorage: CAIdentityStorage {
    private struct State {
        var items: [String: Data] = [:]
        var reads = 0
        var writes = 0
        var ranOnMainThread = false
        var readError: Status?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate = NSCondition()
    private let isBlocked: TestFlag

    init(isBlocked: Bool = false) {
        self.isBlocked = .init(isBlocked)
    }

    var reads: Int { state.withLock { $0.reads } }
    var writes: Int { state.withLock { $0.writes } }
    var ranOnMainThread: Bool { state.withLock { $0.ranOnMainThread } }
    var items: [String: Data] { state.withLock { $0.items } }

    func setReadError(_ error: Status?) {
        state.withLock { $0.readError = error }
    }

    func setBlocked(_ blocked: Bool) {
        gate.withLock {
            isBlocked.isOn = blocked
            gate.broadcast()
        }
    }

    func readData(forKey key: String) throws -> Data? {
        try access { state in
            state.reads += 1
            if let readError = state.readError {
                throw readError
            }
            return state.items[key]
        }
    }

    func writeData(_ data: Data, forKey key: String) throws {
        try access { state in
            state.writes += 1
            state.items[key] = data
        }
    }

    func deleteData(forKey key: String) throws {
        try access { $0.items[key] = nil }
    }

    func readLegacyData(forKey _: String) throws -> Data? {
        try access { state in
            state.reads += 1
            return nil
        }
    }

    private func access<T: Sendable>(_ body: @Sendable (inout State) throws -> T) throws -> T {
        let isMainThread = pthread_main_np() != 0
        let result = Result {
            try state.withLock { state in
                state.ranOnMainThread = state.ranOnMainThread || isMainThread
                return try body(&state)
            }
        }
        gate.withLock {
            // Opens by itself at some point, which fails the test instead of hanging it when the main thread waits here.
            let deadline = Date(timeIntervalSinceNow: 10)
            while isBlocked.isOn {
                if !gate.wait(until: deadline) {
                    isBlocked.isOn = false
                }
            }
        }
        return try result.get()
    }
}

/// The app creates `Mudmouth` while it launches, before the user has consented to anything. The Keychain may also take long.
@MainActor
public final class CAIdentityLoadingTests: XCTestCase {
    func testTheInitializerDoesNotTouchTheKeychain() async throws {
        let storage = SlowStorage(isBlocked: true)
        let start = ContinuousClock.now
        let mudmouth = makeMudmouth(storage)
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        // Nothing was only postponed either.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(storage.reads, 0)
        XCTAssertEqual(storage.writes, 0)
        XCTAssertNil(mudmouth.certificate)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertFalse(mudmouth.isCAIdentityValid)
        storage.setBlocked(false)
    }

    /// The app also becomes active during its launch. The handler itself needs a host app.
    func testTheCAIsOnlyLoadedUnaskedWithConsent() async throws {
        let previous = CaptureAuthorization.defaults.integer(forKey: CaptureAuthorization.key)
        defer { CaptureAuthorization.defaults.set(previous, forKey: CaptureAuthorization.key) }
        CaptureAuthorization.revoke()
        let storage = SlowStorage()
        let mudmouth = makeMudmouth(storage)
        mudmouth.refreshCertificateStatusIfAuthorized()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(storage.reads, 0)
        XCTAssertNil(mudmouth.certificate)

        CaptureAuthorization.grant()
        mudmouth.refreshCertificateStatusIfAuthorized()
        try await wait { mudmouth.isTrusted }
        XCTAssertNotNil(mudmouth.certificate)
        XCTAssertFalse(storage.ranOnMainThread)
    }

    func testADelayedKeychainDoesNotBlockTheMainActorAndIsAskedOnce() async throws {
        let storage = SlowStorage(isBlocked: true)
        let mudmouth = makeMudmouth(storage)
        let loads = [mudmouth.reloadCAIdentity(), mudmouth.reloadCAIdentity()]
        let status = mudmouth.refreshCertificateStatus()
        let ifNeeded = Task { await mudmouth.reloadCAIdentityIfNeeded() }
        try await wait { storage.reads == 1 }
        // This test runs on the main actor, so it only gets here because the load does not.
        XCTAssertNil(mudmouth.certificate)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertFalse(mudmouth.isTrusted)

        storage.setBlocked(false)
        let certificates = try await [loads[0].value.get(), loads[1].value.get(), ifNeeded.value.get()].map(\.certificate)
        let certificate = try XCTUnwrap(mudmouth.certificate)
        XCTAssertEqual(certificates, [certificate, certificate, certificate])
        // The refresh waited for the certificate instead of reporting that there is none.
        let result = await status.value
        XCTAssertTrue(result.isTrusted)
        XCTAssertTrue(mudmouth.isTrusted)
        // More would mean that a second CA was generated.
        XCTAssertEqual(storage.writes, 1)
        XCTAssertFalse(storage.ranOnMainThread)
    }

    func testAnUnavailableKeychainIsReportedAndCanBeRetried() async {
        let storage = SlowStorage()
        storage.setReadError(.interactionNotAllowed)
        let mudmouth = makeMudmouth(storage)
        let status = await mudmouth.refreshCertificateStatus().value
        XCTAssertEqual(status, .init())
        XCTAssertNil(mudmouth.certificate)
        guard case .keychainUnavailable = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertEqual(storage.writes, 0)

        storage.setReadError(nil)
        let retried = await mudmouth.refreshCertificateStatus().value
        XCTAssertTrue(retried.isTrusted)
        XCTAssertNotNil(mudmouth.certificate)
        XCTAssertNil(mudmouth.caLoadError)
    }

    /// Interleaved, they could store the key of one CA with the certificate of the other, or publish the replaced one.
    func testARegenerationWaitsForTheLoadBeforeIt() async throws {
        let storage = SlowStorage(isBlocked: true)
        let mudmouth = makeMudmouth(storage)
        let load = mudmouth.reloadCAIdentity()
        let regeneration = Task { try await mudmouth.regenerateCAKeyPair() }
        try await wait { storage.reads == 1 }
        storage.setBlocked(false)
        let loaded = try await load.value.get()
        try await regeneration.value
        XCTAssertNotEqual(mudmouth.certificate, loaded.certificate)
        let stored = try CAIdentityStore(storage: storage, permittedDNSDomains: []).loadStored()
        XCTAssertEqual(mudmouth.certificate, stored?.certificate)
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertEqual(storage.writes, 2)
    }

    /// The app uses the shared one next to those it creates itself.
    func testTwoInstancesDoNotGenerateTwoCAs() async throws {
        let storage = SlowStorage()
        let (first, second) = (makeMudmouth(storage), makeMudmouth(storage))
        let loads = (first.reloadCAIdentity(), second.reloadCAIdentity())
        _ = try await (loads.0.value.get(), loads.1.value.get())
        XCTAssertNotNil(first.certificate)
        XCTAssertEqual(first.certificate, second.certificate)
        XCTAssertEqual(storage.writes, 1)
    }

    // MARK: - Helpers

    private func makeMudmouth(_ storage: SlowStorage) -> Mudmouth {
        .init(storage: storage, observeLifecycle: false, evaluateCertificateStatus: { _ in .init(isVerified: true, isTrusted: true) })
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
