//
//  HTTPRequestHead.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/13.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import NIOHTTP1

extension HTTPRequestHead {
    /// The canonical form of the `Host` header, which the client may choose freely.
    var host: String? {
        headers.first(name: "Host")?.canonicalHost
    }
}

extension String {
    /// Lowercased and without the default port of HTTPS, like the hosts selected for capture. Any other port is kept.
    var canonicalHost: String {
        let host = lowercased()
        return host.hasSuffix(":443") ? String(host.dropLast(4)) : host
    }
}
