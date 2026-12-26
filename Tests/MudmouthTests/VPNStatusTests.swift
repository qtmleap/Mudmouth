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
    private(set) var startCount = 0
    private(set) var stopCount = 0

    init(_ status: NEVPNStatus) {
        fakeStatus = status
        super.init()
    }

    override var status: NEVPNStatus { fakeStatus }

    override func startVPNTunnel(options _: [String: NSObject]? = nil) throws {
        startCount += 1
    }

    override func stopVPNTunnel() {
        stopCount += 1
    }
}

/// Never saved, so the VPN preferences of the device are not touched.
private final class FakeManager: NETunnelProviderManager, @unchecked Sendable {
    private let fakeConnection: FakeConnection
    /// Runs while the caller is suspended until the configuration is saved.
    var onSave: @MainActor () -> Void = {}

    init(_ connection: FakeConnection, provider: String = "\(Bundle.main.bundleIdentifier ?? "").packet-tunnel") {
        fakeConnection = connection
        super.init()
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = provider
        protocolConfiguration = configuration
    }

    override var connection: NEVPNConnection { fakeConnection }

    override func saveToPreferences() async throws {
        await onSave()
    }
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

    // MARK: - Starting

    func testAnAutomaticStartInvalidatedWhileTheConfigurationIsSavedIsAbandoned() async throws {
        try await withConsent {
            for isInvalidated in [true, false] {
                let connection = FakeConnection(.disconnected)
                let manager = FakeManager(connection)
                let mudmouth = makeMudmouth { [manager] }
                var (isWanted, saves, checks) = (true, 0, 0)
                manager.onSave = {
                    saves += 1
                    isWanted = !isInvalidated
                }
                try await mudmouth.startVPNTunnel(options: [.init(host: "example.com", paths: [])]) {
                    checks += 1
                    XCTAssertEqual(saves, 1, "Only the last moment counts")
                    return isWanted
                }
                XCTAssertEqual(checks, 1)
                XCTAssertEqual(connection.startCount, isInvalidated ? 0 : 1)
            }
        }
    }

    func testAnInvalidatedStartDoesNotReportTheWithdrawnConsent() async throws {
        try await withConsent {
            let connection = FakeConnection(.disconnected)
            let manager = FakeManager(connection)
            manager.onSave = { CaptureAuthorization.revoke() }
            let mudmouth = makeMudmouth { [manager] }
            try await mudmouth.startVPNTunnel(options: [.init(host: "example.com", paths: [])]) { CaptureAuthorization.isGranted }
            XCTAssertEqual(connection.startCount, 0)

            // A start that is still wanted does.
            CaptureAuthorization.grant()
            do {
                try await mudmouth.startVPNTunnel(options: [.init(host: "example.com", paths: [])]) { true }
                XCTFail("Missing consent must reject the start")
            } catch {
                XCTAssertTrue(error is CaptureAuthorization.Failure)
            }
            XCTAssertEqual(connection.startCount, 0)
        }
    }

    func testAStartWithoutAConditionStillStarts() async throws {
        try await withConsent {
            let connection = FakeConnection(.disconnected)
            try await makeMudmouth { [FakeManager(connection)] }.startVPNTunnel(options: [.init(host: "example.com", paths: [])])
            XCTAssertEqual(connection.startCount, 1)
        }
    }

    // MARK: - Stopping

    func testStopUsesTheReloadedConfiguration() async throws {
        let connection = FakeConnection(.connected)
        try await makeMudmouth { [FakeManager(connection)] }.stopVPNTunnelThrowing()
        XCTAssertEqual(connection.stopCount, 1)
        // Nothing is configured, so nothing can be running.
        try await makeMudmouth { [] }.stopVPNTunnelThrowing()
    }

    func testStopFallsBackToTheLastLoadedConfiguration() async throws {
        let connection = FakeConnection(.connected)
        let loader = Loader(result: .success([FakeManager(connection)]))
        let mudmouth = makeMudmouth { try loader.result.get() }
        try await mudmouth.reloadManager()
        loader.result = .failure(.expected)
        try await mudmouth.stopVPNTunnelThrowing()
        XCTAssertEqual(connection.stopCount, 1)
    }

    func testStopThrowsWhenNoConfigurationWasEverLoaded() async {
        let mudmouth = makeMudmouth { throw Failure.expected }
        do {
            try await mudmouth.stopVPNTunnelThrowing()
            XCTFail("The tunnel may still be running")
        } catch {
            XCTAssertTrue(error is Failure)
        }
    }

    func testStopIsNotSkippedWhenTheCallerIsCancelled() async {
        let connection = FakeConnection(.connected)
        let mudmouth = makeMudmouth {
            try Task.checkCancellation()
            return [FakeManager(connection)]
        }
        let caller = Task { try await mudmouth.stopVPNTunnelThrowing() }
        caller.cancel()
        _ = await caller.result
        XCTAssertEqual(connection.stopCount, 1)
    }

    // MARK: - Certificate trust

    func testUntrustedCertificateIsRejected() async {
        do {
            try await makeMudmouth { [] }.requireTrustedCertificate()
            XCTFail("Nothing trusts the certificate")
        } catch {
            XCTAssertEqual(error as? MudmouthError, .certificateNotTrusted)
            XCTAssertNotEqual(error.localizedDescription, "ERROR_CERTIFICATE_NOT_TRUSTED")
        }
    }

    func testConfigurationsOfOtherProvidersAreIgnored() async {
        let mudmouth = makeMudmouth { [FakeManager(FakeConnection(.connected), provider: "com.example.other")] }
        let status = await mudmouth.currentVPNStatus()
        XCTAssertEqual(status, .invalid)
    }

    /// Restores the consent of the test process afterwards.
    private func withConsent(_ body: () async throws -> Void) async throws {
        let previous = CaptureAuthorization.defaults.integer(forKey: CaptureAuthorization.key)
        defer { CaptureAuthorization.defaults.set(previous, forKey: CaptureAuthorization.key) }
        CaptureAuthorization.grant()
        try await body()
    }

    private func makeMudmouth(loadManagers: @escaping @MainActor () async throws -> [NETunnelProviderManager]) -> Mudmouth {
        .init(storage: EmptyStorage(), observeLifecycle: false, loadManagers: loadManagers)
    }
}
