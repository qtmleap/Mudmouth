//
//  Mudmouth+VPNStatus.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

@preconcurrency import NetworkExtension
import SwiftyLogger

public extension Mudmouth {
    /// Reloads the VPN configuration and returns its current status, or `.invalid` when there is none.
    /// If the configuration cannot be read, the status of the last loaded one is returned.
    func currentVPNStatus() async -> NEVPNStatus {
        await reloadedManager()?.connection.status ?? .invalid
    }

    /// Why the tunnel was last disconnected, or `nil` when it was not caused by an error.
    func fetchLastDisconnectError() async -> Error? {
        guard let connection = await reloadedManager()?.connection else {
            return nil
        }
        do {
            try await connection.fetchLastDisconnectError()
            return nil
        } catch {
            return error
        }
    }

    private func reloadedManager() async -> NETunnelProviderManager? {
        do {
            return try await reloadManager()
        } catch {
            // A failed read does not mean the VPN is gone: reporting `.invalid` would hide a running tunnel.
            SwiftyLogger.error("Failed to load VPN configuration: \(error)")
            return manager
        }
    }
}
