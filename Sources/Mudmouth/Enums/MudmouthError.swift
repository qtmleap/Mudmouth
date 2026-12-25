//
//  MudmouthError.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation

public enum MudmouthError: LocalizedError, Equatable, Sendable {
    /// The CA certificate is not installed, or full trust was not enabled for it in Settings.
    case certificateNotTrusted

    public var errorDescription: String? {
        switch self {
            case .certificateNotTrusted:
                NSLocalizedString("ERROR_CERTIFICATE_NOT_TRUSTED", bundle: .module, comment: "")
        }
    }
}
