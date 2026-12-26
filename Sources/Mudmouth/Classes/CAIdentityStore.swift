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

/// CA秘密鍵と証明書を一つのKeychain項目として保存する形式
struct CAIdentityBundle: Codable {
    let certificateDER: Data
    let privateKeyDER: Data
}

/// CAの読み込み・移行・生成・保存を行う
/// NOTE: 新規生成するのは、ローカルと旧領域の両方に項目が存在しないと確認できた場合だけ
struct CAIdentityStore: Sendable {
    /// 秘密鍵と証明書をまとめた項目。一度の操作で書き込むので、途中で強制終了しても片方だけが新しくなることはない
    static let identityKey = "caIdentity"
    /// 以前のバージョンが別々に保存した項目。読み出しと削除だけを行う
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
        if let identity = try loadStored() {
            return identity
        }
        if let identity = try loadSeparateItems(using: storage.readLegacyData(forKey:)) {
            SwiftyLogger.info("Migrating CA identity to the device-only keychain")
            try save(identity)
            return identity
        }
        SwiftyLogger.info("No CA identity found, generating a new one")
        return try regenerate()
    }

    /// この端末に保存済みのCAを読み込む。項目が一つも存在しない場合だけnilを返す
    /// NOTE: まとめた項目があれば必ずそれを使う。別々の項目は削除しきれなかった古いCAのことがあるので、破損していても使わない
    func loadStored() throws(CAIdentityError) -> CAIdentity? {
        guard let data = try read(Self.identityKey, using: storage.readData(forKey:)) else {
            return try loadSeparateItems(using: storage.readData(forKey:))
        }
        let bundle: CAIdentityBundle
        do {
            bundle = try PropertyListDecoder().decode(CAIdentityBundle.self, from: data)
        } catch {
            throw .corruptedIdentity(reason: String(describing: error))
        }
        return try makeIdentity(privateKeyDER: bundle.privateKeyDER, certificateDER: bundle.certificateDER)
    }

    /// 新しいCAを生成して保存する。保存に失敗した場合は以前の項目がそのまま残る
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
        // NOTE: 端末ロック中などで以前の値を読み取れない場合は書き込まない
        _ = try read(Self.identityKey, using: storage.readData(forKey:))
        do {
            let bundle = CAIdentityBundle(
                certificateDER: identity.certificate.derRepresentation, privateKeyDER: identity.privateKey.derRepresentation,
            )
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try storage.writeData(encoder.encode(bundle), forKey: Self.identityKey)
        } catch {
            throw .storageWriteFailed(underlyingDescription: error.localizedDescription)
        }
        // NOTE: 必ずまとめた項目を書き込んだ後に行う。先に削除すると、途中で強制終了したときにCAを失う
        deleteSeparateItems()
    }

    /// 残っていても読み込みには使われないので、失敗しても保存は成功として扱う。次に保存するときにもう一度削除する
    private func deleteSeparateItems() {
        for key in [Self.privateKeyKey, Self.certificateKey] {
            do {
                try storage.deleteData(forKey: key)
            } catch {
                SwiftyLogger.error("Failed to delete the replaced CA item \(key): \(error.localizedDescription)")
            }
        }
    }

    /// 以前のバージョンの項目を読み込む。両方の項目が存在しない場合だけnilを返す
    private func loadSeparateItems(using reader: (String) throws -> Data?) throws(CAIdentityError) -> CAIdentity? {
        let keyData = try read(Self.privateKeyKey, using: reader)
        let certificateData = try read(Self.certificateKey, using: reader)
        if keyData == nil, certificateData == nil {
            return nil
        }
        guard let keyData, let certificateData else {
            throw .keyCertificateMismatch
        }
        return try makeIdentity(privateKeyDER: keyData, certificateDER: certificateData)
    }

    private func makeIdentity(privateKeyDER: Data, certificateDER: Data) throws(CAIdentityError) -> CAIdentity {
        let identity: CAIdentity
        do {
            identity = try .init(privateKey: .init(derBytes: privateKeyDER.bytes), certificate: .init(derEncoded: certificateDER.bytes))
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
