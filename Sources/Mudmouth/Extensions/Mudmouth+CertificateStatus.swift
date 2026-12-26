//
//  Mudmouth+CertificateStatus.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import Security
import SwiftyLogger
import X509

/// CA証明書の端末上での状態
struct CertificateStatus: Sendable, Equatable {
    /// インストールされているかどうか
    var isVerified = false
    /// 信頼されているかどうか
    var isTrusted = false
}

extension Mudmouth {
    /// CA証明書の状態を評価する
    /// NOTE: `SecTrustEvaluateWithError`は完了するまでスレッドを止めるので、メインスレッドで呼ばないこと
    nonisolated static func evaluateCertificateStatus(of identity: CAIdentity) -> CertificateStatus {
        .init(isVerified: isInstalled(identity.certificate), isTrusted: isTrusted(identity))
    }

    /// 証明書がインストールされているかどうかをチェックする
    private nonisolated static func isInstalled(_ certificate: Certificate) -> Bool {
        SwiftyLogger.debug("Checking if certificate is installed")
        return evaluate(certificate, policy: SecPolicyCreateBasicX509())
    }

    /// 証明書が信頼されているかどうかをチェックする
    /// NOTE: 少し時間を置かないとチェックされない
    /// NOTE: 別のトリガーを用意したほうがいい気もする
    /// NOTE: 発行してすぐの証明書は時間の関係でnotValidBeforeがtrueになってしまうのが原因
    /// NOTE: めんどくさいのでその日の00:00:00をnotValidBeforeに設定しているので、相当タイミングが悪くないと一回も失敗しないはず
    private nonisolated static func isTrusted(_ identity: CAIdentity) -> Bool {
        SwiftyLogger.debug("Checking if certificate is trusted")
        let probeHost = trustProbeHost(for: identity.certificate)
        guard let keyPair = try? siteKeyPair(hosts: [probeHost], issuer: identity) else {
            SwiftyLogger.error("Failed to issue the certificate used to check the trust")
            return false
        }
        return evaluate(keyPair.certificate, policy: SecPolicyCreateSSL(true, probeHost as NSString))
    }

    private nonisolated static func evaluate(_ certificate: Certificate, policy: SecPolicy) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, certificate.derRepresentation as CFData) else {
            SwiftyLogger.error("Failed to create certificate from DER representation")
            return false
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess, let trust else {
            return false
        }
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// サイト用の証明書を発行する
    nonisolated static func siteKeyPair(hosts: [String], issuer: CAIdentity) throws -> KeyPair {
        // サイト用の鍵
        let privateKey: Certificate.PrivateKey = .default
        let certificate: Certificate = try .init(
            publicKey: privateKey.publicKey,
            issuerPrivateKey: issuer.privateKey,
            issuer: issuer.certificate,
            hosts: hosts,
        )
        return .init(certificate: certificate, privateKey: privateKey)
    }
}
