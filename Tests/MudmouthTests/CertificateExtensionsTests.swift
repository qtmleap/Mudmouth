//
//  CertificateExtensionsTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import CryptoKit
import Foundation
@testable import Mudmouth
import Security
import X509
import XCTest

public final class CertificateExtensionsTests: XCTestCase {
    private let captureHost = "api.lp1.av5ja.srv.nintendo.net"
    private let domains = ["nintendo.net", "nintendo.com"]

    // MARK: - Leaf

    func testLeafIsRestrictedToServerAuthentication() throws {
        let authority = try makeAuthority(permittedDNSDomains: domains)
        let leaf = try makeLeaf(authority: authority, hosts: [captureHost]).certificate

        XCTAssertEqual(try leaf.extensions.basicConstraints, .notCertificateAuthority)
        XCTAssertEqual(try leaf.extensions.keyUsage, KeyUsage(digitalSignature: true))
        XCTAssertEqual(try leaf.extensions.extendedKeyUsage, try ExtendedKeyUsage([.serverAuth]))
        XCTAssertTrue(try isCritical(XCTUnwrap(leaf.extensions.basicConstraints), in: leaf))
        XCTAssertTrue(try isCritical(XCTUnwrap(leaf.extensions.keyUsage), in: leaf))
        XCTAssertTrue(authority.certificate.publicKey.isValidSignature(leaf.signature, for: leaf))
    }

    func testLeafIdentifiersChainToAuthority() throws {
        let authority = try makeAuthority(permittedDNSDomains: domains)
        let leaf = try makeLeaf(authority: authority, hosts: [captureHost]).certificate
        let issuerIdentifier = try XCTUnwrap(authority.certificate.extensions.subjectKeyIdentifier).keyIdentifier

        XCTAssertNotNil(try leaf.extensions.subjectKeyIdentifier)
        XCTAssertEqual(try leaf.extensions.authorityKeyIdentifier?.keyIdentifier, issuerIdentifier)

        let legacyLeaf = try makeLeaf(authority: makeLegacyAuthority(), hosts: [captureHost]).certificate
        XCTAssertNil(try legacyLeaf.extensions.authorityKeyIdentifier)
    }

    func testLeafNormalizesHostsAndKeepsOrder() throws {
        let hosts = [" API.lp1.av5ja.srv.nintendo.net ", "", "accounts.nintendo.com", captureHost]
        let leaf = try makeLeaf(authority: makeAuthority(permittedDNSDomains: domains), hosts: hosts).certificate

        let names = try XCTUnwrap(leaf.extensions.subjectAlternativeNames)
        XCTAssertEqual(Array(names), [.dnsName(captureHost), .dnsName("accounts.nintendo.com")])
        XCTAssertEqual(leaf.commonName, captureHost)
    }

    func testLeafCommonNameStaysWithinLengthLimit() throws {
        let host = String(repeating: "a", count: 60) + ".nintendo.net"
        let leaf = try makeLeaf(authority: makeAuthority(permittedDNSDomains: domains), hosts: [host]).certificate

        XCTAssertEqual(leaf.commonName, "Interceptor")
        XCTAssertEqual(try Array(XCTUnwrap(leaf.extensions.subjectAlternativeNames)), [.dnsName(host)])
    }

    func testLeafIsValidForThirtyDays() throws {
        let leaf = try makeLeaf(authority: makeAuthority(permittedDNSDomains: domains), hosts: [captureHost]).certificate

        XCTAssertLessThanOrEqual(leaf.notValidBefore, .now)
        let days = Calendar.current.dateComponents([.day], from: leaf.notValidBefore, to: leaf.notValidAfter).day
        XCTAssertEqual(days, 30)
    }

    func testLeafRejectsMissingHosts() throws {
        let authority = try makeAuthority(permittedDNSDomains: domains)
        for hosts in [[], ["", " "]] {
            XCTAssertThrowsError(try makeLeaf(authority: authority, hosts: hosts)) { error in
                XCTAssertEqual(error as? CertificateIssueError, .emptyHosts)
            }
        }
    }

    func testLeafRejectsMismatchedIssuerKey() throws {
        let certificate = try makeAuthority(permittedDNSDomains: domains).certificate
        let mismatched = CAIdentity(privateKey: .default, certificate: certificate)
        XCTAssertThrowsError(try makeLeaf(authority: mismatched, hosts: [captureHost])) { error in
            XCTAssertEqual(error as? CertificateIssueError, .issuerKeyMismatch)
        }
    }

    // MARK: - Root

    func testAuthorityOnlySignsLeafCertificates() throws {
        let certificate = try makeAuthority(permittedDNSDomains: domains).certificate

        XCTAssertEqual(try certificate.extensions.basicConstraints, .isCertificateAuthority(maxPathLength: 0))
        XCTAssertEqual(try certificate.extensions.keyUsage, KeyUsage(keyCertSign: true, cRLSign: true))
        XCTAssertNotNil(try certificate.extensions.subjectKeyIdentifier)
        XCTAssertTrue(try isCritical(XCTUnwrap(certificate.extensions.basicConstraints), in: certificate))
        XCTAssertTrue(try isCritical(XCTUnwrap(certificate.extensions.keyUsage), in: certificate))
    }

    func testAuthorityConstrainsPermittedDomains() throws {
        let certificate = try makeAuthority(permittedDNSDomains: [".Nintendo.net", "nintendo.com", "nintendo.net"]).certificate

        let constraints = try XCTUnwrap(certificate.extensions.nameConstraints)
        XCTAssertEqual(Array(constraints.permittedDNSDomains), domains)
        XCTAssertTrue(try isCritical(constraints, in: certificate))
        XCTAssertFalse(certificate.isLegacyCAProfile)
    }

    func testAuthorityOmitsEmptyNameConstraints() throws {
        for domains in [[], ["", "."]] {
            let certificate = try makeAuthority(permittedDNSDomains: domains).certificate
            XCTAssertNil(try certificate.extensions.nameConstraints)
            XCTAssertTrue(certificate.isLegacyCAProfile)
        }
        XCTAssertTrue(try makeLegacyAuthority().certificate.isLegacyCAProfile)
    }

    // MARK: - SecTrust

    func testSecTrustAcceptsPermittedDomain() throws {
        let authority = try makeAuthority(permittedDNSDomains: domains)
        for host in [captureHost, "accounts.nintendo.com", "nintendo.net"] {
            let leaf = try makeLeaf(authority: authority, hosts: [host]).certificate
            try assertTrust([leaf], anchor: authority.certificate, host: host, isTrusted: true)
        }
    }

    func testSecTrustRejectsNameOutsideConstraints() throws {
        let host = "evil.example.com"
        let constrained = try makeAuthority(permittedDNSDomains: domains)
        let leaf = try makeLeaf(authority: constrained, hosts: [host]).certificate
        try assertTrust([leaf], anchor: constrained.certificate, host: host, isTrusted: false)
        // 許可外のSANが一つでも混ざると、許可ドメインの検証も失敗する
        let mixed = try makeLeaf(authority: constrained, hosts: [captureHost, host]).certificate
        try assertTrust([mixed], anchor: constrained.certificate, host: captureHost, isTrusted: false)
        // 対照: NameConstraintsがなければ同じホストが受理される
        let unconstrained = try makeAuthority(permittedDNSDomains: [])
        let control = try makeLeaf(authority: unconstrained, hosts: [host]).certificate
        try assertTrust([control], anchor: unconstrained.certificate, host: host, isTrusted: true)
    }

    func testSecTrustRejectsCertificateIssuedByLeaf() throws {
        // パス長制限のない旧CAでも、リーフがCAでないことだけを理由に拒否される
        for authority in try [makeAuthority(permittedDNSDomains: domains), makeLegacyAuthority()] {
            let leaf = try makeLeaf(authority: authority, hosts: [captureHost])
            let grandchild = try makeLeaf(authority: leaf, hosts: [captureHost]).certificate
            try assertTrust([grandchild, leaf.certificate], anchor: authority.certificate, host: captureHost, isTrusted: false)
        }
        // 対照: 中間証明書がCAなら同じ構成の3段チェーンが受理される
        let root = try makeLegacyAuthority()
        let intermediate = try makeLegacyAuthority(issuer: root)
        let grandchild = try makeLeaf(authority: intermediate, hosts: [captureHost]).certificate
        try assertTrust([grandchild, intermediate.certificate], anchor: root.certificate, host: captureHost, isTrusted: true)
    }

    func testSecTrustAcceptsNewLeafFromLegacyAuthority() throws {
        let authority = try makeLegacyAuthority()
        XCTAssertNil(try authority.certificate.extensions.subjectKeyIdentifier)
        for host in [captureHost, "localhost"] {
            let leaf = try makeLeaf(authority: authority, hosts: [host]).certificate
            try assertTrust([leaf], anchor: authority.certificate, host: host, isTrusted: true)
        }
    }

    // MARK: - Fingerprint

    func testPublicKeyFingerprintCoversSubjectPublicKeyInfo() {
        let key = P256.Signing.PrivateKey()
        // CryptoKitのderRepresentationはSPKI DERなので、X509から独立した期待値になる
        let expected = SHA256.hash(data: key.publicKey.derRepresentation)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")

        let fingerprint = Certificate.PrivateKey(key).publicKey.sha256Fingerprint
        XCTAssertEqual(fingerprint, expected)
        XCTAssertEqual(fingerprint.count, 95)
    }

    // MARK: - Helpers

    private func makeAuthority(permittedDNSDomains: [String]) throws -> CAIdentity {
        let key: Certificate.PrivateKey = .default
        return try .init(privateKey: key, certificate: .init(key, permittedDNSDomains: permittedDNSDomains))
    }

    /// 更新前のバージョンが発行していたCA証明書を再現する
    private func makeLegacyAuthority(issuer: CAIdentity? = nil) throws -> CAIdentity {
        let key: Certificate.PrivateKey = .default
        let subject = try DistinguishedName {
            CommonName(issuer == nil ? "Interceptor" : "Intermediate")
            OrganizationName("QuantumLeap")
        }
        let notValidBefore = Calendar.current.startOfDay(for: .now)
        let certificate = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: key.publicKey,
            notValidBefore: notValidBefore,
            notValidAfter: notValidBefore.addingTimeInterval(2 * 365 * 24 * 60 * 60),
            issuer: issuer?.certificate.subject ?? subject,
            subject: subject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: .init {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
                Critical(KeyUsage(digitalSignature: true, keyCertSign: true))
            },
            issuerPrivateKey: issuer?.privateKey ?? key,
        )
        return .init(privateKey: key, certificate: certificate)
    }

    private func makeLeaf(authority: CAIdentity, hosts: [String]) throws -> CAIdentity {
        let key: Certificate.PrivateKey = .default
        let certificate = try Certificate(
            publicKey: key.publicKey,
            issuerPrivateKey: authority.privateKey,
            issuer: authority.certificate,
            hosts: hosts,
        )
        return .init(privateKey: key, certificate: certificate)
    }

    private func isCritical(_ value: some CertificateExtensionConvertible, in certificate: Certificate) throws -> Bool {
        let oid = try value.makeCertificateExtension().oid
        return try XCTUnwrap(certificate.extensions[oid: oid]).critical
    }

    private func assertTrust(
        _ chain: [Certificate],
        anchor: Certificate,
        host: String,
        isTrusted: Bool,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let certificates = try chain.map { try secCertificate($0) }
        var created: SecTrust?
        let status = SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, host as CFString), &created)
        XCTAssertEqual(status, errSecSuccess, file: file, line: line)
        let trust = try XCTUnwrap(created, file: file, line: line)
        XCTAssertEqual(try SecTrustSetAnchorCertificates(trust, [secCertificate(anchor)] as CFArray), errSecSuccess, file: file, line: line)
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(trust, true), errSecSuccess, file: file, line: line)
        XCTAssertEqual(SecTrustSetNetworkFetchAllowed(trust, false), errSecSuccess, file: file, line: line)

        var error: CFError?
        let result = SecTrustEvaluateWithError(trust, &error)
        let reason = error.map { String(describing: $0) } ?? "none"
        XCTAssertEqual(result, isTrusted, "\(host): \(reason)", file: file, line: line)
        if !isTrusted {
            print("SecTrust rejected \(host): \(reason)")
        }
    }

    private func secCertificate(_ certificate: Certificate) throws -> SecCertificate {
        try XCTUnwrap(SecCertificateCreateWithData(nil, certificate.derRepresentation as CFData))
    }
}
