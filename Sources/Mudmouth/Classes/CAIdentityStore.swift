//
//  CAIdentityStore.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import KeychainAccess
import SwiftyLogger
import X509

public enum CAIdentityError: Error, LocalizedError, Sendable {
    /// 端末ロック中などKeychainを読み取れない。既存の項目は変更しない
    case keychainUnavailable(status: OSStatus?, underlyingDescription: String)
    /// 保存データが破損していて復元できない
    case corruptedIdentity(reason: String)
    /// 秘密鍵と証明書の片方が欠落しているか、公開鍵が一致しない
    case keyCertificateMismatch
    /// 証明書の発行に失敗した
    case certificateGenerationFailed(underlyingDescription: String)
    /// Keychainへの保存に失敗した
    case storageWriteFailed(underlyingDescription: String)
    /// CA証明書が読み込まれていない
    case caUnavailable

    public var errorDescription: String? {
        switch self {
            case let .keychainUnavailable(_, description):
                "\(NSLocalizedString("ERROR_CA_KEYCHAIN_UNAVAILABLE", bundle: .module, comment: "")) (\(description))"
            case .corruptedIdentity:
                NSLocalizedString("ERROR_CA_CORRUPTED", bundle: .module, comment: "")
            case .keyCertificateMismatch:
                NSLocalizedString("ERROR_CA_KEY_CERTIFICATE_MISMATCH", bundle: .module, comment: "")
            case let .certificateGenerationFailed(description):
                "\(NSLocalizedString("ERROR_CA_GENERATION_FAILED", bundle: .module, comment: "")) (\(description))"
            case let .storageWriteFailed(description):
                "\(NSLocalizedString("ERROR_CA_WRITE_FAILED", bundle: .module, comment: "")) (\(description))"
            case .caUnavailable:
                NSLocalizedString("ERROR_CA_UNAVAILABLE", bundle: .module, comment: "")
        }
    }
}

/// CA秘密鍵と、その鍵で発行した証明書の組
struct CAIdentity: Sendable {
    let privateKey: Certificate.PrivateKey
    let certificate: Certificate

    var isValid: Bool {
        certificate.isValid(privateKey: privateKey)
    }
}

/// CAの読み込み・移行・生成・保存を行う
/// NOTE: 新規生成するのは、ローカルと旧領域の両方に項目が存在しないと確認できた場合だけ
struct CAIdentityStore: Sendable {
    static let privateKeyKey = "privateKey"
    static let certificateKey = "certificate"

    /// NOTE: 複数の`Mudmouth`が同じKeychainを使うので、同時に生成しないように全体で一つにする
    private static let queue = DispatchQueue(label: "jp.qleap.mudmouth.ca-identity", qos: .userInitiated)

    let storage: any CAIdentityStorage
    let permittedDNSDomains: [String]

    /// Keychainの応答を待つ間も呼び出し元のスレッドを止めずに実行する
    func perform(
        _ work: @escaping @Sendable (Self) throws(CAIdentityError) -> CAIdentity,
    ) async -> Result<CAIdentity, CAIdentityError> {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                continuation.resume(returning: Result { () throws(CAIdentityError) in try work(self) })
            }
        }
    }

    func loadOrCreate() throws(CAIdentityError) -> CAIdentity {
        if let identity = try load(using: storage.readData(forKey:)) {
            return identity
        }
        if let identity = try load(using: storage.readLegacyData(forKey:)) {
            SwiftyLogger.info("Migrating CA identity to the device-only keychain")
            try save(identity)
            return identity
        }
        SwiftyLogger.info("No CA identity found, generating a new one")
        return try regenerate()
    }

    /// 新しいCAを生成して保存する。保存に失敗した場合は以前の項目へ戻す
    func regenerate() throws(CAIdentityError) -> CAIdentity {
        let privateKey: Certificate.PrivateKey = .default
        let identity: CAIdentity
        do {
            identity = try .init(privateKey: privateKey, certificate: .init(privateKey, permittedDNSDomains: permittedDNSDomains))
        } catch {
            throw .certificateGenerationFailed(underlyingDescription: error.localizedDescription)
        }
        try save(identity)
        return identity
    }

    func save(_ identity: CAIdentity) throws(CAIdentityError) {
        guard identity.isValid else {
            throw .keyCertificateMismatch
        }
        // NOTE: 以前の値を読み取れない場合はロールバックできないので書き込まない
        let previousKey = try read(Self.privateKeyKey, using: storage.readData(forKey:))
        do {
            try storage.writeData(identity.privateKey.derRepresentation, forKey: Self.privateKeyKey)
        } catch {
            throw .storageWriteFailed(underlyingDescription: error.localizedDescription)
        }
        do {
            try storage.writeData(identity.certificate.derRepresentation, forKey: Self.certificateKey)
        } catch {
            restorePrivateKey(previousKey)
            throw .storageWriteFailed(underlyingDescription: error.localizedDescription)
        }
    }

    private func restorePrivateKey(_ previousKey: Data?) {
        do {
            if let previousKey {
                try storage.writeData(previousKey, forKey: Self.privateKeyKey)
            } else {
                try storage.deleteData(forKey: Self.privateKeyKey)
            }
        } catch {
            // 次回の読み込みで不整合として検出される
            SwiftyLogger.error("Failed to roll back the CA private key: \(error.localizedDescription)")
        }
    }

    /// 両方の項目が存在しない場合だけnilを返す
    private func load(using reader: (String) throws -> Data?) throws(CAIdentityError) -> CAIdentity? {
        let keyData = try read(Self.privateKeyKey, using: reader)
        let certificateData = try read(Self.certificateKey, using: reader)
        if keyData == nil, certificateData == nil {
            return nil
        }
        guard let keyData, let certificateData else {
            throw .keyCertificateMismatch
        }
        let identity: CAIdentity
        do {
            identity = try .init(privateKey: .init(derBytes: keyData.bytes), certificate: .init(derEncoded: certificateData.bytes))
        } catch {
            throw .corruptedIdentity(reason: String(describing: error))
        }
        guard identity.isValid else {
            throw .keyCertificateMismatch
        }
        return identity
    }

    private func read(_ key: String, using reader: (String) throws -> Data?) throws(CAIdentityError) -> Data? {
        do {
            return try reader(key)
        } catch {
            throw .keychainUnavailable(status: (error as? Status)?.rawValue, underlyingDescription: error.localizedDescription)
        }
    }
}
