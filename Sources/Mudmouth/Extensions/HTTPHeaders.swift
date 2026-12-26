//
//  HTTPHeaders.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import NIOHTTP1

extension HTTP.Parameters {
    var fields: [HeaderField] {
        values.map { HeaderField(name: $0.key, value: $0.value) }.sorted { $0.name < $1.name }
    }
}

extension [HeaderField] {
    var setCookies: [String] {
        filter { $0.name.lowercased() == "set-cookie" }.map(\.value)
    }
}

extension HTTPHeaders {
    var fieldsData: Data? {
        try? JSONEncoder().encode(map { HeaderField(name: $0.name, value: $0.value) })
    }

    var dictionary: [String: String] {
        Dictionary(map { ($0.name, $0.value) }, uniquingKeysWith: { "\($0); \($1)" })
    }

    var data: Data {
        // swiftlint:disable:next force_try
        try! JSONSerialization.data(withJSONObject: dictionary)
    }
}
