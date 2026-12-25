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

    func testFirstLaunchCreatesAndPersistsIdentity() throws {
        let mudmouth = makeMudmouth()

        let certificate = try XCTUnwrap(mudmouth.certificate)
        XCTAssertEqual(try certificate.extensions.basicConstraints, .isCertificateAuthority(maxPathLength: 0))
        XCTAssertEqual(try certificate.extensions.nameConstraints.map { Array($0.permittedDNSDomains) }, ["nintendo.net", "nintendo.com"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertEqual(storage.writeCount, 2)
        // 次回起動時は保存済みのCAをそのまま使う
        XCTAssertEqual(makeMudmouth().certificate, certificate)
        XCTAssertEqual(storage.writeCount, 2)
    }

    func testPermittedDomainsAreInjectable() throws {
        let mudmouth = Mudmouth(storage: storage, permittedDNSDomains: ["nintendo.net"], observeLifecycle: false)
        let constraints = try XCTUnwrap(mudmouth.certificate?.extensions.nameConstraints)
        XCTAssertEqual(Array(constraints.permittedDNSDomains), ["nintendo.net"])
    }

    // MARK: - Transient failures

    func testTransientReadFailureKeepsIdentityAndRecovers() throws {
        storage.local = try makeItems()
        let stored = storage.local
        storage.readError = .interactionNotAllowed

        let mudmouth = makeMudmouth()
        XCTAssertNil(mudmouth.certificate)
        XCTAssertFalse(mudmouth.isCAIdentityValid)
        guard case let .keychainUnavailable(status, _) = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertEqual(status, errSecInteractionNotAllowed)
        XCTAssertThrowsError(try mudmouth.generateSiteKeyPair(hosts: ["api.lp1.av5ja.srv.nintendo.net"]))
        XCTAssertThrowsError(try mudmouth.regenerateCAKeyPair())
        XCTAssertEqual(storage.writeCount, 0)

        storage.readError = nil
        mudmouth.reloadCAIdentityIfNeeded()
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, stored["certificate"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertNil(mudmouth.caLoadError)
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertEqual(storage.local, stored)
    }

    // MARK: - Inconsistent data

    func testMismatchedPairIsReportedWithoutOverwriting() throws {
        storage.local = try makeItems()
        storage.local["privateKey"] = try makeItems()["privateKey"]

        let mudmouth = makeMudmouth()
        assertMismatch(mudmouth)
        XCTAssertThrowsError(try mudmouth.generateSiteKeyPair(hosts: ["api.lp1.av5ja.srv.nintendo.net"])) { error in
            guard case CAIdentityError.keyCertificateMismatch = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testMissingHalfIsReportedWithoutOverwriting() throws {
        let items = try makeItems()
        for key in items.keys {
            storage.local = items.filter { $0.key == key }
            assertMismatch(makeMudmouth())
        }
        storage.local = [:]
        storage.legacy = items.filter { $0.key == "privateKey" }
        assertMismatch(makeMudmouth())
    }

    func testCorruptedDataIsReportedWithoutOverwriting() throws {
        for key in try makeItems().keys {
            storage.local = try makeItems()
            storage.local[key] = Data([0xDE, 0xAD, 0xBE, 0xEF])
            let mudmouth = makeMudmouth()
            guard case .corruptedIdentity = mudmouth.caLoadError else {
                return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
            }
            XCTAssertNil(mudmouth.certificate)
        }
        XCTAssertEqual(storage.writeCount, 0)
    }

    // MARK: - Legacy migration

    func testLegacyIdentityIsMigrated() throws {
        storage.legacy = try makeItems()

        let mudmouth = makeMudmouth()
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, storage.legacy["certificate"])
        XCTAssertEqual(storage.local, storage.legacy)
    }

    func testLegacyIdentityIsIgnoredWhileKeychainIsUnavailable() throws {
        storage.legacy = try makeItems()
        storage.readError = .interactionNotAllowed
        XCTAssertNil(makeMudmouth().certificate)

        storage.readError = nil
        storage.legacyReadError = .interactionNotAllowed
        let mudmouth = makeMudmouth()
        guard case .keychainUnavailable = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertEqual(storage.writeCount, 0)
        XCTAssertTrue(storage.local.isEmpty)
    }

    // MARK: - Rollback

    func testRegenerationReplacesIdentity() throws {
        let mudmouth = makeMudmouth()
        let previous = mudmouth.certificate
        try mudmouth.regenerateCAKeyPair()
        XCTAssertNotEqual(mudmouth.certificate, previous)
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, storage.local["certificate"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testPartialWriteRollsBackToPreviousIdentity() throws {
        let mudmouth = makeMudmouth()
        let certificate = try XCTUnwrap(mudmouth.certificate)
        let stored = storage.local
        storage.failingWriteKey = "certificate"

        XCTAssertThrowsError(try mudmouth.regenerateCAKeyPair()) { error in
            guard case CAIdentityError.storageWriteFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(storage.local, stored)
        XCTAssertEqual(mudmouth.certificate, certificate)
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testPartialWriteOnFirstLaunchLeavesNoOrphanKey() {
        storage.failingWriteKey = "certificate"
        XCTAssertNil(makeMudmouth().certificate)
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

    private func makeMudmouth() -> Mudmouth {
        .init(storage: storage, observeLifecycle: false)
    }

    private func makeItems() throws -> [String: Data] {
        let key: Certificate.PrivateKey = .default
        return try [
            "privateKey": key.derRepresentation,
            "certificate": Certificate(key).derRepresentation,
        ]
    }

    private func assertMismatch(_ mudmouth: Mudmouth, file: StaticString = #filePath, line: UInt = #line) {
        guard case .keyCertificateMismatch = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))", file: file, line: line)
        }
        XCTAssertNil(mudmouth.certificate, file: file, line: line)
        XCTAssertEqual(storage.writeCount, 0, file: file, line: line)
    }
}
