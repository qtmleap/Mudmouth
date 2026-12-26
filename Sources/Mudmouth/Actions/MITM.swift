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
import X509

public enum MITM {
    /// - Parameter onDiagnostic: Privacy-safe outcomes of `pluginProcessor`. See `HTTPHookConfiguration.onDiagnostic`.
    public static func startTunnel(
        options: [String: NSObject]? = nil,
        pluginProcessor: (any HTTPPluginProcessing)? = nil,
        onDiagnostic: (@Sendable (HTTPHookDiagnostic) -> Void)? = nil,
    ) async throws {
        try await startTunnel(options: options, pluginProcessor: pluginProcessor, runHandle: makeRunHandle(), onDiagnostic: onDiagnostic)
    }

    /// Takes down the run it is passed to, from before that run begins. Create one per start, and register it wherever a stop
    /// may come from before awaiting the start.
    public static func makeRunHandle() -> MITMRunHandle {
        MITMRunHandle()
    }

    /// Same as above, but `runHandle` can end this run at any time, even while it is still starting.
    /// Throws `CancellationError` when it did before the start finished; the port is free again then.
    /// - Parameter runHandle: From `makeRunHandle()`. It cannot be used for a second start.
    public static func startTunnel(
        options: [String: NSObject]? = nil,
        pluginProcessor: (any HTTPPluginProcessing)? = nil,
        runHandle: MITMRunHandle,
        onDiagnostic: (@Sendable (HTTPHookDiagnostic) -> Void)? = nil,
    ) async throws {
        try CaptureAuthorization.requireConsent()
        try runHandle.checkCancellation()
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
        // Owns the stores from the first connection on, so a stop during the start drains them too.
        _ = try await proxy.start(
            allowedHosts: Set(targets.filter(\.capture).map { $0.host.lowercased() }),
            serverContext: serverContext,
            processor: pluginProcessor,
            stores: stores,
            observerFactory: { ProxyRecorder(options: targets, connectHost: $0.host, stores: stores) },
            hooks: HTTPHookConfiguration(onDiagnostic: onDiagnostic),
            runHandle: runHandle,
        )
    }

    /// Closes every connection and waits for that up to 2 seconds. Then waits up to 2 more seconds until what was captured is
    /// written: the process may be suspended or end right afterwards. Exchanges that could not be saved by then are counted
    /// as dropped.
    /// Only ends the run that is active when this is called. One that is started meanwhile keeps running and recording.
    /// A run that has yet to begin is not active; only its `MITMRunHandle` can stop that one.
    public static func stopTunnel() async {
        await proxy.stop()
    }

    private static let group: EventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private static let proxy = LocalHTTPProxy(group: group)
}
