//
//  Mudmouth+VPNStatus.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

@preconcurrency import NetworkExtension
import SwiftyLogger

public enum VPNStatusQueryResult: Sendable, Equatable {
    /// Read from the current configuration. `.invalid` means that there is none.
    case status(NEVPNStatus)
    /// The configuration could not be read, so the tunnel may be running.
    case unavailable
}

public extension Mudmouth {
    /// Reloads the VPN configuration and returns its status only if that succeeded. Use this instead of
    /// `currentVPNStatus()` before anything that must not happen while the tunnel may be running.
    func queryVPNStatus() async -> VPNStatusQueryResult {
        do {
            let reloaded = try await reloadManager()
            return .status(reloaded?.connection.status ?? .invalid)
        } catch {
            SwiftyLogger.error("Failed to load VPN configuration: \(error)")
            return .unavailable
        }
    }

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
