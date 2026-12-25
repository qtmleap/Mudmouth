//
//  Certificate.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import CryptoKit
import Foundation
import X509

public enum CertificateIssueError: Error, LocalizedError, Sendable {
    /// 有効なホストが指定されていない
    case emptyHosts
    /// CA証明書と署名に使う秘密鍵が一致しない
    case issuerKeyMismatch
    /// 有効期間を計算できない
    case invalidValidityPeriod

    public var errorDescription: String? {
        switch self {
            case .emptyHosts:
                NSLocalizedString("ERROR_CERTIFICATE_EMPTY_HOSTS", bundle: .module, comment: "")
            case .issuerKeyMismatch:
                NSLocalizedString("ERROR_CA_KEY_CERTIFICATE_MISMATCH", bundle: .module, comment: "")
            case .invalidValidityPeriod:
                NSLocalizedString("ERROR_CERTIFICATE_INVALID_VALIDITY", bundle: .module, comment: "")
        }
    }
}

public extension Certificate {
    var derRepresentation: Data {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes.data
    }

    var pemRepresentation: String {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().pemString
    }

    var derBytes: [UInt8] {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes
    }

    var orgnization: String {
        issuer.first(where: { name in
            name.description.starts(with: "O=")
        })!.description.replacingOccurrences(of: "O=", with: "")
    }

    var commonName: String {
        subject.first(where: { name in
            name.description.starts(with: "CN=")
        })!.description.replacingOccurrences(of: "CN=", with: "")
    }

    var sha256Hash: String {
        let hash = SHA256.hash(data: derRepresentation)
        return hash.map { String(format: "%02X", $0) }.joined()
    }

    func isValid(privateKey key: Certificate.PrivateKey) -> Bool {
        key.publicKey == publicKey
    }

    func isValid(publicKey key: Certificate.PublicKey) -> Bool {
        key == publicKey
    }

    /// 旧仕様(パス長制限またはNameConstraintsなし)のCA証明書かどうか
    var isLegacyCAProfile: Bool {
        guard let basicConstraints = try? extensions.basicConstraints,
              basicConstraints == .isCertificateAuthority(maxPathLength: 0),
              let nameConstraints = try? extensions.nameConstraints
        else {
            return true
        }
        return nameConstraints.permittedDNSDomains.isEmpty
    }

    /// 自己署名ルートCA証明書を発行する
    /// - Parameters:
    ///   - privateKey: CA秘密鍵
    ///   - permittedDNSDomains: NameConstraintsで許可するDNSドメイン。空の場合は拡張自体を付与しない
    init(_ privateKey: Certificate.PrivateKey, permittedDNSDomains: [String] = []) throws {
        let name: DistinguishedName = try .init(builder: {
            CountryName("JP")
            CommonName("Interceptor")
            LocalityName("TOKYO")
            OrganizationName("QuantumLeap")
            OrganizationalUnitName("NEVER KNOWS BEST")
        })
        let domains = Self.normalizedNames(permittedDNSDomains, trimming: .whitespacesAndNewlines.union(.init(charactersIn: ".")))
        let extensions = try Certificate.Extensions(builder: {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
            Critical(KeyUsage(keyCertSign: true, cRLSign: true))
            SubjectKeyIdentifier(hash: privateKey.publicKey)
            // NOTE: 空のNameConstraintsはデコードできない不正な拡張になる
            if !domains.isEmpty {
                Critical(NameConstraints(permittedDNSDomains: domains))
            }
        })
        let validity = try Self.validityPeriod(days: 2 * 365)
        try self.init(
            version: .v3,
            serialNumber: .default,
            publicKey: privateKey.publicKey,
            notValidBefore: validity.lowerBound,
            notValidAfter: validity.upperBound,
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: privateKey,
        )
    }

    /// サイト証明書を発行する
    /// - Parameters:
    ///   - publicKey: Site PublicKey
    ///   - issuerPrivateKey: CA PrivateKey
    ///   - issuer: CA Certificate
    ///   - host: target host
    init(publicKey: Certificate.PublicKey, issuerPrivateKey: Certificate.PrivateKey, issuer: Certificate, host: String) throws {
        try self.init(publicKey: publicKey, issuerPrivateKey: issuerPrivateKey, issuer: issuer, hosts: [host])
    }

    init(publicKey: Certificate.PublicKey, issuerPrivateKey: Certificate.PrivateKey, issuer: Certificate, hosts: [String]) throws {
        let hosts = Self.normalizedNames(hosts, trimming: .whitespacesAndNewlines)
        guard let primaryHost = hosts.first else {
            throw CertificateIssueError.emptyHosts
        }
        guard issuer.isValid(privateKey: issuerPrivateKey) else {
            throw CertificateIssueError.issuerKeyMismatch
        }
        let siteSubject: DistinguishedName = try .init(builder: {
            // NOTE: X.520のCommonNameは64文字まで。検証にはSANが使われる
            CommonName(primaryHost.count <= 64 ? primaryHost : "Interceptor")
            OrganizationName("NEVER KNOWS BEST")
        })
        let issuerKeyIdentifier = try issuer.extensions.subjectKeyIdentifier?.keyIdentifier
        let extensions = try Certificate.Extensions(builder: {
            Critical(BasicConstraints.notCertificateAuthority)
            Critical(KeyUsage(digitalSignature: true))
            try ExtendedKeyUsage([.serverAuth])
            SubjectKeyIdentifier(hash: publicKey)
            // NOTE: 旧仕様のCA証明書はSKIを持たないため、その場合はAKIを付与しない
            if let issuerKeyIdentifier {
                AuthorityKeyIdentifier(keyIdentifier: issuerKeyIdentifier)
            }
            SubjectAlternativeNames(hosts.map { .dnsName($0) })
        })
        let validity = try Self.validityPeriod(days: 30)
        try self.init(
            version: .v3,
            serialNumber: .default,
            publicKey: publicKey,
            notValidBefore: validity.lowerBound,
            notValidAfter: validity.upperBound,
            issuer: issuer.subject,
            subject: siteSubject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: issuerPrivateKey,
        )
    }

    /// 前後の不要な文字を除去して小文字化し、順序を維持したまま空文字と重複を除く
    private static func normalizedNames(_ names: [String], trimming characters: CharacterSet) -> [String] {
        var seen: Set<String> = []
        return names
            .map { $0.trimmingCharacters(in: characters).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 当日の00:00:00から始まる有効期間
    private static func validityPeriod(days: Int) throws -> ClosedRange<Date> {
        let calendar = Calendar.current
        let notValidBefore = calendar.startOfDay(for: .now)
        guard let notValidAfter = calendar.date(byAdding: .day, value: days, to: notValidBefore), notValidAfter > notValidBefore else {
            throw CertificateIssueError.invalidValidityPeriod
        }
        return notValidBefore ... notValidAfter
    }
}

public extension Certificate.PrivateKey {
    var pemRepresentation: String {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().pemString
    }

    var derBytes: [UInt8] {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes
    }

    var derRepresentation: Data {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes.data
    }

    /// 毎回ランダムに鍵を生成する
    static var `default`: Certificate.PrivateKey {
        .init(P256.Signing.PrivateKey())
    }

    init(pemRepresentation: String) throws {
        try self.init(P256.Signing.PrivateKey(pemRepresentation: pemRepresentation))
    }
}

public extension Certificate.PublicKey {
    var pemRepresentation: String {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().pemString
    }

    var derBytes: [UInt8] {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes
    }

    var derRepresentation: Data {
        // swiftlint:disable:next force_try
        try! serializeAsPEM().derBytes.data
    }

    /// SubjectPublicKeyInfo(SPKI) DERのSHA-256フィンガープリント(コロン区切り大文字16進)
    /// NOTE: X509の`subjectPublicKeyInfoBytes`は鍵のビット列のみでSPKI全体ではないため使わない
    var sha256Fingerprint: String {
        SHA256.hash(data: derRepresentation)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
    }
}
