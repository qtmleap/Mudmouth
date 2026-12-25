//
//  VPNStatusTests.swift
//  MudmouthTests
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

@testable import Mudmouth
@preconcurrency import NetworkExtension
import XCTest

private final class FakeConnection: NEVPNConnection, @unchecked Sendable {
    var fakeStatus: NEVPNStatus

    init(_ status: NEVPNStatus) {
        fakeStatus = status
        super.init()
    }

    override var status: NEVPNStatus { fakeStatus }
}

/// Never saved, so the VPN preferences of the device are not touched.
private final class FakeManager: NETunnelProviderManager, @unchecked Sendable {
    private let fakeConnection: FakeConnection

    init(_ connection: FakeConnection, provider: String = "\(Bundle.main.bundleIdentifier ?? "").packet-tunnel") {
        fakeConnection = connection
        super.init()
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = provider
        protocolConfiguration = configuration
    }

    override var connection: NEVPNConnection { fakeConnection }
}

private struct EmptyStorage: CAIdentityStorage {
    func readData(forKey _: String) throws -> Data? { nil }
    func writeData(_: Data, forKey _: String) throws {}
    func deleteData(forKey _: String) throws {}
    func readLegacyData(forKey _: String) throws -> Data? { nil }
}

@MainActor
public final class VPNStatusTests: XCTestCase {
    private enum Failure: Error { case expected }

    @MainActor
    private final class Loader {
        var result: Result<[NETunnelProviderManager], Failure>

        init(result: Result<[NETunnelProviderManager], Failure>) {
            self.result = result
        }
    }

    func testStatusOfARunningTunnelIsKnownAfterLoadingWithoutANotification() async throws {
        let connection = FakeConnection(.connected)
        let mudmouth = makeMudmouth { [FakeManager(connection)] }
        XCTAssertEqual(mudmouth.vpnStatus, .invalid)
        XCTAssertFalse(mudmouth.isConnected)

        try await mudmouth.reloadManager()
        XCTAssertEqual(mudmouth.vpnStatus, .connected)
        XCTAssertTrue(mudmouth.isConnected)
    }

    func testStatusFollowsNotifications() async throws {
        let connection = FakeConnection(.connecting)
        let mudmouth = makeMudmouth { [FakeManager(connection)] }
        // Before the configuration is loaded, the connection that changed is used.
        mudmouth.statusDidChange(Notification(name: .NEVPNStatusDidChange, object: connection))
        XCTAssertEqual(mudmouth.vpnStatus, .connecting)

        try await mudmouth.reloadManager()
        for status in [NEVPNStatus.connected, .reasserting, .disconnecting, .disconnected] {
            connection.fakeStatus = status
            mudmouth.statusDidChange(Notification(name: .NEVPNStatusDidChange, object: connection))
            XCTAssertEqual(mudmouth.vpnStatus, status)
            XCTAssertEqual(mudmouth.isConnected, status == .connected)
        }
    }

    func testCurrentStatusIsReadAgain() async {
        let connection = FakeConnection(.connected)
        let loader = Loader(result: .success([FakeManager(connection)]))
        let mudmouth = makeMudmouth { try loader.result.get() }
        var status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .connected)

        // Changed without a notification.
        connection.fakeStatus = .disconnected
        status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .disconnected)
        XCTAssertEqual(mudmouth.vpnStatus, .disconnected)

        // A failed read must not make a running tunnel look removed.
        connection.fakeStatus = .connected
        loader.result = .failure(.expected)
        status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .connected)

        loader.result = .success([])
        status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .invalid)
        XCTAssertEqual(mudmouth.vpnStatus, .invalid)
        let error = await mudmouth.fetchLastDisconnectError()
        XCTAssertNil(error)
    }

    func testQueryNeverGuessesWhenTheConfigurationCannotBeRead() async {
        let connection = FakeConnection(.connected)
        let loader = Loader(result: .failure(.expected))
        let mudmouth = makeMudmouth { try loader.result.get() }
        var result = await mudmouth.queryVPNStatus()
        XCTAssertEqual(result, .unavailable)

        loader.result = .success([FakeManager(connection)])
        result = await mudmouth.queryVPNStatus()
        XCTAssertEqual(result, .status(.connected))

        // Not even the last loaded configuration is trusted.
        connection.fakeStatus = .disconnected
        loader.result = .failure(.expected)
        result = await mudmouth.queryVPNStatus()
        XCTAssertEqual(result, .unavailable)

        // Read successfully, and there is none.
        loader.result = .success([])
        result = await mudmouth.queryVPNStatus()
        XCTAssertEqual(result, .status(.invalid))
    }

    func testConfigurationsOfOtherProvidersAreIgnored() async {
        let mudmouth = makeMudmouth { [FakeManager(FakeConnection(.connected), provider: "com.example.other")] }
        let status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .invalid)
    }

    private func makeMudmouth(loadManagers: @escaping @MainActor () async throws -> [NETunnelProviderManager]) -> Mudmouth {
        .init(storage: EmptyStorage(), observeLifecycle: false, loadManagers: loadManagers)
    }
}
