//
//  CAIdentityStorageTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import KeychainAccess
@testable import Mudmouth
import X509
import XCTest

private final class MockCAIdentityStorage: CAIdentityStorage, @unchecked Sendable {
    var local: [String: Data] = [:]
    var legacy: [String: Data] = [:]
    var readError: Status?
    var legacyReadError: Status?
    /// 書き込みに失敗させるキー
    var failingWriteKey: String?
    private(set) var writeCount = 0

    func readData(forKey key: String) throws -> Data? {
        if let readError {
            throw readError
        }
        return local[key]
    }

    func writeData(_ data: Data, forKey key: String) throws {
        writeCount += 1
        if key == failingWriteKey {
            throw Status.diskFull
        }
        local[key] = data
    }

    func deleteData(forKey key: String) throws {
        local[key] = nil
    }

    func readLegacyData(forKey key: String) throws -> Data? {
        if let legacyReadError {
            throw legacyReadError
        }
        return legacy[key]
    }
}

@MainActor
public final class CAIdentityStorageTests: XCTestCase {
    private let storage = MockCAIdentityStorage()

    // MARK: - Creation

    func testFirstLaunchCreatesAndPersistsIdentity() async throws {
        let mudmouth = await makeMudmouth()

        let certificate = try XCTUnwrap(mudmouth.certificate)
        XCTAssertEqual(try certificate.extensions.basicConstraints, .isCertificateAuthority(maxPathLength: 0))
        XCTAssertNil(try certificate.extensions.nameConstraints)
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertEqual(storage.writeCount, 2)
        // 次回起動時は保存済みのCAをそのまま使う
        let next = await makeMudmouth()
        XCTAssertEqual(next.certificate, certificate)
        XCTAssertEqual(storage.writeCount, 2)
    }

    func testPermittedDomainsAreInjectable() async throws {
        let mudmouth = await makeMudmouth(permittedDNSDomains: ["nintendo.net"])
        let constraints = try XCTUnwrap(mudmouth.certificate?.extensions.nameConstraints)
        XCTAssertEqual(Array(constraints.permittedDNSDomains), ["nintendo.net"])
    }

    // MARK: - Transient failures

    func testTransientReadFailureKeepsIdentityAndRecovers() async throws {
        storage.local = try makeItems()
        let stored = storage.local
        storage.readError = .interactionNotAllowed

        let mudmouth = await makeMudmouth()
        XCTAssertNil(mudmouth.certificate)
        XCTAssertFalse(mudmouth.isCAIdentityValid)
        guard case let .keychainUnavailable(status, _) = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertEqual(status, errSecInteractionNotAllowed)
        XCTAssertThrowsError(try mudmouth.generateSiteKeyPair(hosts: ["api.lp1.av5ja.srv.nintendo.net"]))
        await assertRegenerationFails(mudmouth) { error in
            guard case .keychainUnavailable = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(storage.writeCount, 0)

        storage.readError = nil
        await mudmouth.reloadCAIdentityIfNeeded()
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, stored["certificate"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertEqual(storage.local, stored)
    }

    // MARK: - Inconsistent data

    func testMismatchedPairIsReportedWithoutOverwriting() async throws {
        storage.local = try makeItems()
        storage.local["privateKey"] = try makeItems()["privateKey"]

        let mudmouth = await makeMudmouth()
        assertMismatch(mudmouth)
        XCTAssertThrowsError(try mudmouth.generateSiteKeyPair(hosts: ["api.lp1.av5ja.srv.nintendo.net"])) { error in
            guard case CAIdentityError.keyCertificateMismatch = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testMissingHalfIsReportedWithoutOverwriting() async throws {
        let items = try makeItems()
        for key in items.keys {
            storage.local = items.filter { $0.key == key }
            await assertMismatch(makeMudmouth())
        }
        storage.local = [:]
        storage.legacy = items.filter { $0.key == "privateKey" }
        await assertMismatch(makeMudmouth())
    }

    func testCorruptedDataIsReportedWithoutOverwriting() async throws {
        for key in try makeItems().keys {
            storage.local = try makeItems()
            storage.local[key] = Data([0xDE, 0xAD, 0xBE, 0xEF])
            let mudmouth = await makeMudmouth()
            guard case .corruptedIdentity = mudmouth.caLoadError else {
                return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
            }
            XCTAssertNil(mudmouth.certificate)
        }
        XCTAssertEqual(storage.writeCount, 0)
    }

    // MARK: - Legacy migration

    func testLegacyIdentityIsMigrated() async throws {
        storage.legacy = try makeItems()

        let mudmouth = await makeMudmouth()
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, storage.legacy["certificate"])
        XCTAssertEqual(storage.local, storage.legacy)
    }

    func testLegacyIdentityIsIgnoredWhileKeychainIsUnavailable() async throws {
        storage.legacy = try makeItems()
        storage.readError = .interactionNotAllowed
        let unloaded = await makeMudmouth()
        XCTAssertNil(unloaded.certificate)

        storage.readError = nil
        storage.legacyReadError = .interactionNotAllowed
        let mudmouth = await makeMudmouth()
        guard case .keychainUnavailable = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertTrue(storage.local.isEmpty)
    }

    // MARK: - Rollback

    func testRegenerationReplacesIdentity() async throws {
        let mudmouth = await makeMudmouth()
        let previous = mudmouth.certificate
        try await mudmouth.regenerateCAKeyPair()
        XCTAssertNotEqual(mudmouth.certificate, previous)
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, storage.local["certificate"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testPartialWriteRollsBackToPreviousIdentity() async throws {
        let mudmouth = await makeMudmouth()
        let certificate = try XCTUnwrap(mudmouth.certificate)
        let stored = storage.local
        storage.failingWriteKey = "certificate"

        await assertRegenerationFails(mudmouth) { error in
            guard case .storageWriteFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(storage.local, stored)
        XCTAssertEqual(mudmouth.certificate, certificate)
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testPartialWriteOnFirstLaunchLeavesNoOrphanKey() async {
        storage.failingWriteKey = "certificate"
        let unloaded = await makeMudmouth()
        XCTAssertNil(unloaded.certificate)
        XCTAssertTrue(storage.local.isEmpty)
    }

    // MARK: - Trust probe

    func testTrustProbeHostStaysInsideNameConstraints() throws {
        let constrained = try Certificate(.default, permittedDNSDomains: ["nintendo.net", "nintendo.com"])
        XCTAssertEqual(Mudmouth.trustProbeHost(for: constrained), "trust-check.nintendo.net")
        XCTAssertEqual(
            Mudmouth.trustProbeHost(for: constrained, preferredHosts: ["evilnintendo.net", "accounts.nintendo.com"]),
            "accounts.nintendo.com",
        )
        let unconstrained = try Certificate(.default)
        XCTAssertEqual(Mudmouth.trustProbeHost(for: unconstrained, preferredHosts: ["accounts.nintendo.com"]), "localhost")
    }

    // MARK: - Helpers

    /// Not loaded by the initializer, see `CAIdentityLoadingTests`.
    private func makeMudmouth(permittedDNSDomains: [String] = []) async -> Mudmouth {
        let mudmouth = Mudmouth(storage: storage, permittedDNSDomains: permittedDNSDomains, observeLifecycle: false)
        await mudmouth.reloadCAIdentity().value
        return mudmouth
    }

    private func makeItems() throws -> [String: Data] {
        let key: Certificate.PrivateKey = .default
        return try [
            "privateKey": key.derRepresentation,
            "certificate": Certificate(key).derRepresentation,
        ]
    }

    private func assertRegenerationFails(
        _ mudmouth: Mudmouth, file: StaticString = #filePath, line: UInt = #line, _ check: (CAIdentityError) -> Void,
    ) async {
        do {
            try await mudmouth.regenerateCAKeyPair()
            XCTFail("The regeneration must fail", file: file, line: line)
        } catch let error as CAIdentityError {
            check(error)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func assertMismatch(_ mudmouth: Mudmouth, file: StaticString = #filePath, line: UInt = #line) {
        guard case .keyCertificateMismatch = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))", file: file, line: line)
        }
        XCTAssertNil(mudmouth.certificate, file: file, line: line)
        XCTAssertEqual(storage.writeCount, 0, file: file, line: line)
    }
}
