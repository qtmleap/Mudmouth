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
    /// これより後の書き込みと削除は反映されない。プロセスがそこで強制終了した場合と同じ状態になる
    var remainingChanges = Int.max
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
        try change()
        local[key] = data
    }

    func deleteData(forKey key: String) throws {
        try change()
        local[key] = nil
    }

    private func change() throws {
        guard remainingChanges > 0 else {
            throw Status.notAvailable
        }
        remainingChanges -= 1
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
        XCTAssertEqual(storage.writeCount, 1)
        // 次回起動時は保存済みのCAをそのまま使う
        let next = await makeMudmouth()
        XCTAssertEqual(next.certificate, certificate)
        XCTAssertEqual(storage.writeCount, 1)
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
        XCTAssertEqual(try storedCertificate(), mudmouth.certificate)
        XCTAssertEqual(Array(storage.local.keys), ["caIdentity"])
        // 他の端末がまだ使っているかもしれないので、同期項目は残す
        XCTAssertEqual(storage.legacy.count, 2)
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

    // MARK: - Replacement

    func testRegenerationReplacesIdentity() async throws {
        let mudmouth = await makeMudmouth()
        let previous = mudmouth.certificate
        try await mudmouth.regenerateCAKeyPair()
        XCTAssertNotEqual(mudmouth.certificate, previous)
        XCTAssertEqual(mudmouth.certificate, try storedCertificate())
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testFailedWriteKeepsPreviousIdentity() async throws {
        let mudmouth = await makeMudmouth()
        let certificate = try XCTUnwrap(mudmouth.certificate)
        let stored = storage.local
        storage.failingWriteKey = "caIdentity"

        await assertRegenerationFails(mudmouth) { error in
            guard case .storageWriteFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(storage.local, stored)
        XCTAssertEqual(mudmouth.certificate, certificate)
        XCTAssertTrue(mudmouth.isCAIdentityValid)
    }

    func testFailedWriteOnFirstLaunchLeavesNoItem() async {
        storage.failingWriteKey = "caIdentity"
        let unloaded = await makeMudmouth()
        XCTAssertNil(unloaded.certificate)
        XCTAssertTrue(storage.local.isEmpty)
    }

    // MARK: - Single item

    func testIdentityIsStoredAsOneItem() async throws {
        let first = await makeMudmouth()
        let certificate = try XCTUnwrap(first.certificate)
        XCTAssertEqual(Array(storage.local.keys), ["caIdentity"])
        XCTAssertEqual(storage.writeCount, 1)

        let next = await makeMudmouth()
        XCTAssertEqual(next.certificate, certificate)
        XCTAssertTrue(next.isCAIdentityValid)
        try await next.regenerateCAKeyPair()
        XCTAssertEqual(Array(storage.local.keys), ["caIdentity"])
        XCTAssertEqual(storage.writeCount, 2)
        let last = await makeMudmouth()
        XCTAssertNotEqual(last.certificate, certificate)
        XCTAssertEqual(last.certificate, next.certificate)
    }

    func testSeparateItemsAreUsedUntilTheIdentityIsReplaced() async throws {
        let items = try makeItems()
        storage.local = items
        let mudmouth = await makeMudmouth()
        XCTAssertEqual(mudmouth.certificate?.derRepresentation, items["certificate"])
        XCTAssertTrue(mudmouth.isCAIdentityValid)
        XCTAssertEqual(storage.local, items)
        XCTAssertEqual(try X509Proxy(storage: storage).storedCertificate(), mudmouth.certificate)

        try await mudmouth.regenerateCAKeyPair()
        XCTAssertEqual(Array(storage.local.keys), ["caIdentity"])
        let next = await makeMudmouth()
        XCTAssertEqual(next.certificate, mudmouth.certificate)
        XCTAssertNotEqual(next.certificate?.derRepresentation, items["certificate"])
    }

    /// 利用者がダウンロードして信頼する証明書は、通信の復号に使うCAのものでなければならない
    func testCertificateServerUsesTheStoredIdentity() async throws {
        let proxy = X509Proxy(storage: storage)
        XCTAssertThrowsError(try proxy.storedCertificate()) { error in
            guard case CAIdentityError.caUnavailable = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(storage.writeCount, 0)
        let mudmouth = await makeMudmouth()
        XCTAssertEqual(try proxy.storedCertificate(), mudmouth.certificate)
        // 削除しきれなかった古い項目は使わない
        try storage.local.merge(makeItems()) { $1 }
        XCTAssertEqual(try proxy.storedCertificate(), mudmouth.certificate)
    }

    func testDamagedItemIsReportedInsteadOfUsingLeftovers() async throws {
        storage.local = try makeItems()
        storage.local["caIdentity"] = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let stored = storage.local
        let mudmouth = await makeMudmouth()
        guard case .corruptedIdentity = mudmouth.caLoadError else {
            return XCTFail("Unexpected error: \(String(describing: mudmouth.caLoadError))")
        }
        XCTAssertNil(mudmouth.certificate)
        XCTAssertEqual(storage.local, stored)

        let (first, second) = try (makeItems(), makeItems())
        storage.local["caIdentity"] = try PropertyListEncoder().encode([
            "certificateDER": first["certificate"], "privateKeyDER": second["privateKey"],
        ])
        await assertMismatch(makeMudmouth())
    }

    // MARK: - Interruption

    /// 書き込みと削除のどの時点で強制終了しても、次回の起動では以前か新しいCAのどちらかを読み込める
    func testInterruptedReplacementLeavesAValidIdentity() async throws {
        let separate = try makeItems()
        _ = await makeMudmouth()
        let single = storage.local
        // 最後の一つは、前回も削除の途中で強制終了した状態
        let starts = try [separate, single, single.merging(makeItems()) { $1 }]
        for (index, start) in starts.enumerated() {
            for changes in 0 ... 3 {
                storage.local = start
                storage.remainingChanges = .max
                let mudmouth = await makeMudmouth()
                let previous = try XCTUnwrap(mudmouth.certificate)
                storage.remainingChanges = changes
                try? await mudmouth.regenerateCAKeyPair()

                storage.remainingChanges = .max
                let next = await makeMudmouth()
                let context = "start \(index), \(changes) changes"
                XCTAssertNil(next.caLoadError, context)
                XCTAssertTrue(next.isCAIdentityValid, context)
                XCTAssertEqual(next.certificate, mudmouth.certificate, context)
                XCTAssertEqual(next.certificate == previous, changes == 0, context)
                // 残った項目は次の保存で削除される
                try await next.regenerateCAKeyPair()
                XCTAssertEqual(Array(storage.local.keys), ["caIdentity"], context)
            }
        }
    }

    func testInterruptedMigrationIsRepeated() async throws {
        storage.legacy = try makeItems()
        for changes in 0 ... 3 {
            storage.local = [:]
            storage.remainingChanges = changes
            _ = await makeMudmouth()
            storage.remainingChanges = .max
            let next = await makeMudmouth()
            XCTAssertEqual(next.certificate?.derRepresentation, storage.legacy["certificate"])
            XCTAssertTrue(next.isCAIdentityValid)
        }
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

    private func storedCertificate() throws -> Certificate? {
        try CAIdentityStore(storage: storage, permittedDNSDomains: []).loadStored()?.certificate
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
