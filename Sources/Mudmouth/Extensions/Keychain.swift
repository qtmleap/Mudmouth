//
//  Keychain.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import KeychainAccess
import Security

/// CA秘密鍵と証明書の保存先
/// NOTE: 項目が存在しない場合だけnilを返し、それ以外の失敗は必ずthrowする
protocol CAIdentityStorage: Sendable {
    func readData(forKey key: String) throws -> Data?
    func writeData(_ data: Data, forKey key: String) throws
    func deleteData(forKey key: String) throws
    /// 旧バージョンがiCloudキーチェーンに保存した項目を読み出す
    func readLegacyData(forKey key: String) throws -> Data?
}

struct KeychainCAIdentityStorage: CAIdentityStorage {
    let service: String

    private var localKeychain: Keychain {
        .deviceOnly(service: service)
    }

    private var legacyKeychain: Keychain {
        Keychain(service: service).synchronizable(true)
    }

    func readData(forKey key: String) throws -> Data? {
        try localKeychain.getData(key, ignoringAttributeSynchronizable: false)
    }

    /// NOTE: KeychainAccessの更新処理は常に同期項目も対象にするため、そのまま使うと
    /// 旧項目を書き換えてしまい、両方存在する場合はerrSecDuplicateItemで失敗する
    func writeData(_ data: Data, forKey key: String) throws {
        guard try readData(forKey: key) != nil else {
            try localKeychain.set(data, key: key, ignoringAttributeSynchronizable: false)
            return
        }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecAttrSynchronizable: false,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else {
            throw Status(status: status)
        }
    }

    func deleteData(forKey key: String) throws {
        try localKeychain.remove(key, ignoringAttributeSynchronizable: false)
    }

    func readLegacyData(forKey key: String) throws -> Data? {
        try legacyKeychain.getData(key, ignoringAttributeSynchronizable: false)
    }
}

extension Keychain {
    /// この端末のみに保存するKeychain
    static func deviceOnly(service: String) -> Keychain {
        Keychain(service: service).synchronizable(false).accessibility(.afterFirstUnlockThisDeviceOnly)
    }
}
