//
//  Mudmouth+TrustProbe.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import X509

extension Mudmouth {
    /// CA証明書の信頼確認に使うホストを選ぶ。評価は端末内だけで行い、通信は発生しない
    /// NOTE: NameConstraints付きのCAでは、許可ドメイン外のlocalhostは必ず検証に失敗する
    nonisolated static func trustProbeHost(for certificate: Certificate, preferredHosts: [String] = []) -> String {
        guard let permitted = try? certificate.extensions.nameConstraints?.permittedDNSDomains,
              let domain = permitted.first
        else {
            return "localhost"
        }
        return preferredHosts.first(where: { host in
            permitted.contains(where: { domainMatches(host: host, constraint: $0) })
        }) ?? "trust-check.\(domain)"
    }

    /// ホストがドメイン自身、またはそのサブドメインかどうか
    private nonisolated static func domainMatches(host: String, constraint: String) -> Bool {
        let host = host.lowercased()
        let constraint = constraint.lowercased()
        return host == constraint || host.hasSuffix(".\(constraint)")
    }
}
