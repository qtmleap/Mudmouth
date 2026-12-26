//
//  MITM.swift
//  Mudmouth
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import MudmouthHTTPHooks
import NetworkExtension
import NIOCore
import NIOPosix
import NIOSSL
import os
import X509

public enum MITM {
    /// - Parameter onDiagnostic: Privacy-safe outcomes of `pluginProcessor`. See `HTTPHookConfiguration.onDiagnostic`.
    public static func startTunnel(
        options: [String: NSObject]? = nil,
        pluginProcessor: (any HTTPPluginProcessing)? = nil,
        onDiagnostic: (@Sendable (HTTPHookDiagnostic) -> Void)? = nil,
    ) async throws {
        try CaptureAuthorization.requireConsent()
        let decoder = JSONDecoder()
        guard let options,
              let keyData = options[NEVPNConnectionStartOptionPassword] as? Data,
              let keyPair = try? decoder.decode(KeyPair.self, from: keyData),
              let targetData = options[NEVPNConnectionProxyTargets] as? Data,
              let targets = try? decoder.decode([ProxyOption].self, from: targetData)
        else { throw LocalProxyChannels.Failure.invalidOptions }
        var configuration = try TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(NIOSSLCertificate(bytes: keyPair.certificate.derBytes, format: .der))],
            privateKey: .privateKey(NIOSSLPrivateKey(bytes: keyPair.privateKey.derBytes, format: .der)),
        )
        configuration.minimumTLSVersion = .tlsv12
        let serverContext = try NIOSSLContext(configuration: configuration)
        // Shared by all connections of this run. Without an open store, traffic is still forwarded.
        let stores = RecordStoreProvider()
        // Added before the first connection, so a stop during the start drains it too.
        activeStores.withLock { $0.append(stores) }
        do {
            _ = try await proxy.start(
                allowedHosts: Set(targets.filter(\.capture).map { $0.host.lowercased() }),
                serverContext: serverContext,
                processor: pluginProcessor,
                observerFactory: { ProxyRecorder(options: targets, connectHost: $0.host, stores: stores) },
                hooks: HTTPHookConfiguration(onDiagnostic: onDiagnostic),
            )
        } catch {
            // Only its own: another run may be active, which is why this one could not start.
            activeStores.withLock { $0.removeAll { $0 === stores } }
            throw error
        }
    }

    /// Closes every connection, then waits up to 2 seconds until what was captured is written: the process may be
    /// suspended or end right afterwards. Exchanges that could not be saved by then are counted as dropped.
    public static func stopTunnel() async {
        await proxy.stop()
        let stopped = activeStores.withLock { active in
            defer { active = [] }
            return active
        }
        for stores in stopped {
            await stores.drain()
        }
    }

    /// The stores of the running tunnel. More than one only while a start that is going to fail is still in progress.
    private static let activeStores = OSAllocatedUnfairLock(initialState: [RecordStoreProvider]())

    private static let group: EventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private static let proxy = LocalHTTPProxy(group: group)
}
