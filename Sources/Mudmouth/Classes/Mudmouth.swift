//
//  Mudmouth.swift
//  Interceptor
//
//  Created by devonly on 2025/08/11.
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
@preconcurrency import NetworkExtension
import NIO
import NIOHTTP1
import NIOSSL
import OSLog
import SwiftUI
import SwiftyLogger
import UniformTypeIdentifiers
import X509

@MainActor
@Observable
public final class Mudmouth {
    private var manager: NETunnelProviderManager? {
        willSet {
            SwiftyLogger.debug("Interceptor: VPN Manager updated \(newValue)")
            // 現在の値ではなく、新しくセットする値がnilかどうかでチェックする
            isVPNInstalled = newValue != nil
        }
    }

    /// CA秘密鍵と証明書。Keychainを読み取れない場合はnilのまま保持し、新規生成はしない
    private var caIdentity: CAIdentity?
    /// 直近のCA読み込みエラー
    public private(set) var caLoadError: CAIdentityError?

    /// CA証明書
    var certificate: Certificate? {
        caIdentity?.certificate
    }

    /// CA秘密鍵と証明書が正しい組かどうか
    var isCAIdentityValid: Bool {
        caIdentity?.isValid ?? false
    }

    /// 新しいCA証明書のNameConstraintsで許可するドメイン
    public nonisolated static let defaultPermittedDNSDomains: [String] = [
        "nintendo.net",
        "nintendo.com",
    ]

    public static let `default`: Mudmouth = .init()
    private let caStore: CAIdentityStore
    private let port: Int = 16_836
    private let bundleIdentifier: String = "\(Bundle.main.bundleIdentifier!).packet-tunnel"
    private let generator: UINotificationFeedbackGenerator = .init()
    private var timer: Timer?
    private var status: NEVPNStatus = .invalid

    private var options: [ProxyOption] = [
        .init(host: "api.accounts.nintendo.com", paths: []),
        .init(host: "api-lp1.znc.srv.nintendo.net", paths: []),
        .init(host: "api.lp1.usagi.srv.nintendo.net", paths: []),
        .init(host: "api.lp1.av5ja.srv.nintendo.net", paths: [
            .init(path: "/api/bullet_tokens"),
        ]),
        .init(host: "api.lp1.87abc152.srv.nintendo.net", paths: []),
        .init(host: "accounts.nintendo.com", paths: []),
        .init(host: "app.splatoon2.nintendo.net", paths: [
            .init(path: "/"),
        ]),
        .init(host: "app.smashbros.nintendo.net", paths: []),
        .init(host: "web.sd.lp1.acbaa.srv.nintendo.net", paths: []),
    ]

    /// Nintendo Switch Appがインストールされているかどうか
    /// NOTE: 一度アプリがバックグラウンドになるので、フォアグラウンドになったときにチェックすれば良い
    private(set) var isAPPInstalled: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isAPPInstalled changed from \(isAPPInstalled) to \(newValue)")
        }
    }

    /// VPNがインストールされているかどうか
    /// NOTE: アプリがフォアグラウンドになったときか、VPNをインストール直後にチェックすれば良い
    private(set) var isVPNInstalled: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isVPNInstalled changed from \(isVPNInstalled) to \(newValue)")
        }
    }

    /// VPNに接続されているかどうか
    /// NOTE: VPNの状態が変更されたときにチェックすれば良い
    public private(set) var isConnected: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isConnected changed from \(isConnected) to \(newValue)")
        }
    }

    /// 証明書がインストールされているかどうか
    /// NOTE: アプリがフォアグラウンドになったときにチェックすれば良い
    private(set) var isVerified: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isVerified changed from \(isVerified) to \(newValue)")
        }
    }

    /// 証明書が信頼されているかどうか
    /// NOTE: アプリがフォアグラウンドになったときにチェックすれば良い
    private(set) var isTrusted: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isTrusted changed from \(isTrusted) to \(newValue)")
        }
    }

    /// 通知設定が許可されているかどうか
    /// NOTE: アプリがフォアグラウンドになったときと、通知許可リクエストの直後にチェックすれば良い
    private(set) var isAuthorized: Bool = false {
        willSet {
            SwiftyLogger.debug("Interceptor: isAuthorized changed from \(isAuthorized) to \(newValue)")
        }
    }

    /// VPN構成のインストールを実行する
    /// NOTE: パスコード等の認証が必要になる
    /// NOTE: isVPNInstalledを更新する
    /// NOTE: マネージャがそもそもなければどうなるんだ感はあるが、新しく作られまくる心配がない
    func installVPN() async throws {
        try CaptureAuthorization.requireConsent()
        // 既に作成されていたら何もしない
        if manager != nil {
            return
        }
        let manager: NETunnelProviderManager = .init()
        manager.localizedDescription = "Interceptor"
        let configuration: NETunnelProviderProtocol = .init()
        configuration.providerBundleIdentifier = bundleIdentifier
        configuration.serverAddress = "Interceptor"
        manager.protocolConfiguration = configuration
        SwiftyLogger.debug(configuration)
        try await manager.saveToPreferences()
        self.manager = manager
    }

    /// ユーザーに通知の許可をリクエストする
    /// 拒否されている場合には設定を開く
    public func requestAuthorization(options: [UNNotificationPresentationOptions] = []) async throws {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if settings.authorizationStatus == .authorized {
            return
        }
        if settings.authorizationStatus == .notDetermined {
            try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            return
        }
        await UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
    }

    /// デフォルト設定でVPNトンネルを開始する
    func startVPNTunnel() async throws {
        try await startVPNTunnel(options: options)
    }

    /// VPNトンネルを開始する
    public func startVPNTunnel(options: [ProxyOption]) async throws {
        try CaptureAuthorization.requireConsent()
        SwiftyLogger.debug("Interceptor: Starting VPN Tunnel")
        // 一応マネージャーがあるかをチェックする
        guard let manager = try await NETunnelProviderManager.loadAllFromPreferences().first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.bundleIdentifier })
        else {
            throw NSError(domain: "Mudmouth", code: 1, userInfo: [NSLocalizedDescriptionKey: "Set up the Interceptor VPN before starting capture."])
        }
        // キャプチャするドメインを指定して鍵を生成する
        let keyPair: KeyPair = try generateSiteKeyPair(hosts: options.targets(keyPath: \.capture))
        // VPN設定を有効化する
        manager.isEnabled = true
        // 何をしているのかはよくわからない
        try await manager.saveToPreferences()
        SwiftyLogger.debug("Interceptor: VPN Manager configured")

        SwiftyLogger.debug("Interceptor: \(NEVPNConnectionStartOptionPassword)")
        // サイト用の証明書をパスワードに同梱し、アプリに渡す
        // ついでにターゲット情報も渡す
        // ターゲットに合致したときにキャプチャしたパケットを渡す仕組み
        try CaptureAuthorization.requireConsent()
        try manager.connection.startVPNTunnel(options: [
            NEVPNConnectionProxyTargets: options.data as NSObject,
            NEVPNConnectionStartOptionPassword: keyPair.data as NSObject,
        ])
        generator.notificationOccurred(.success)
    }

    /// VPNトンネルを停止する
    /// アプリが復帰したときにVPNを無効化する
    @objc
    public func stopVPNTunnel() {
        SwiftyLogger.debug("Interceptor: Stopping VPN Tunnel")
        // 非同期関数はobjcで定義できないのでTaskでラップする
        Task(priority: .background, operation: {
            if let manager = try await NETunnelProviderManager.loadAllFromPreferences().first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.bundleIdentifier }) {
                manager.connection.stopVPNTunnel()
                generator.notificationOccurred(.success)
            }
        })
    }

    /// 指定されたNintendo Switch Appのコンテンツを開く
    /// NOTE: イカリング3とタヌポータルしか効かない
    /// - Parameter contentId: <#contentId description#>
    public func openURL(_ contentId: ContentId) {
        UIApplication.shared.open(URL(unsafeString: "com.nintendo.znca://znca/game/\(contentId.rawValue)"))
    }

    /// CA証明書を再生成する。失敗した場合は現在のCAを維持する
    func regenerateCAKeyPair() throws {
        try updateCAIdentity(caStore.regenerate())
        isVerified = getVerified()
        isTrusted = getTrusted()
    }

    /// CA証明書を読み込む。保存項目が一つも存在しない場合だけ新規生成する
    func reloadCAIdentity() {
        do {
            try updateCAIdentity(caStore.loadOrCreate())
        } catch {
            SwiftyLogger.error("Failed to load CA identity: \(error)")
            caIdentity = nil
            caLoadError = error
        }
    }

    /// 端末ロック中などで読み込めていなかった場合だけ再読み込みする
    func reloadCAIdentityIfNeeded() {
        if caIdentity == nil {
            reloadCAIdentity()
        }
    }

    private func updateCAIdentity(_ identity: CAIdentity) {
        caIdentity = identity
        caLoadError = nil
    }

    /// サイト用の証明書を発行する
    /// NOTE: 現在は指定したサイトにのみ有効な設定
    /// - Parameter hosts: 証明書のSANに含めるホスト
    func generateSiteKeyPair(hosts: [String]) throws -> KeyPair {
        guard let caIdentity else {
            throw caLoadError ?? .caUnavailable
        }
        // サイト用の鍵
        let privateKey: Certificate.PrivateKey = .default
        let certificate: Certificate = try .init(
            publicKey: privateKey.publicKey,
            issuerPrivateKey: caIdentity.privateKey,
            issuer: caIdentity.certificate,
            hosts: hosts,
        )
        return .init(certificate: certificate, privateKey: privateKey)
    }

    /// NOTE: ライブラリを利用するアプリのバンドルIDで初期化
    public convenience init(permittedDNSDomains: [String] = Mudmouth.defaultPermittedDNSDomains) {
        self.init(storage: KeychainCAIdentityStorage(service: Bundle.main.bundleIdentifier!), permittedDNSDomains: permittedDNSDomains)
    }

    init(storage: any CAIdentityStorage, permittedDNSDomains: [String] = Mudmouth.defaultPermittedDNSDomains, observeLifecycle: Bool = true) {
        #if DEBUG || targetEnvironment(simulator)
        SwiftyLogger.debug("Mudmouth: Initializing in DEBUG mode")
        #else
        SwiftyLogger.debug("Mudmouth: Initializing in RELEASE mode")
        #endif
        caStore = .init(storage: storage, permittedDNSDomains: permittedDNSDomains)
        reloadCAIdentity()
        guard observeLifecycle else {
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(statusDidChange), name: .NEVPNStatusDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willEnterForegroundNotification), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackgroundNotification), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActiveNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// VPN接続が変化するたびに呼ばれる
    @objc
    private func statusDidChange() {
        SwiftyLogger.debug("Interceptor: VPN Status Changed")
        isConnected = getConnected()
    }

    /// アプリがフォアグラウンドになったときに呼ばれる
    /// NOTE: 起動時には呼ばれない
    @objc
    private func willEnterForegroundNotification() {
        SwiftyLogger.debug("Interceptor: WillEnterForegroundNotification")
    }

    /// アプリがバックグラウンドになったときに呼ばれる
    @objc
    private func didEnterBackgroundNotification() {
        SwiftyLogger.debug("Interceptor: DidEnterBackgroundNotification")
    }

    /// 起動時にも呼ばれる
    /// アプリがアクティブになるたびに毎回呼ばれる
    @objc
    private func didBecomeActiveNotification() {
        SwiftyLogger.debug("Interceptor: DidBecomeActiveNotification")
        reloadCAIdentityIfNeeded()
        isAPPInstalled = getAppInstalled()
        isVerified = getVerified()
        isTrusted = getTrusted()
        Task(priority: .background, operation: {
            self.isAuthorized = try await getAuthorized()
            // VPN設定を読み込んでマネージャをロードする
            // NOTE: VPN設定が有効かどうかのチェックはwillSetで実行するのでgetVPNInstalledは不要
            self.manager = try await NETunnelProviderManager.loadAllFromPreferences().first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.bundleIdentifier })
        })
    }
}

extension Mudmouth {
    /// Nintendo Switch Appがインストールされているかどうかをチェックする
    /// NOTE: いきなり呼んでも大丈夫でした
    /// NOTE: URLスキームが動作するかどうかでチェックしています
    /// - Returns: <#description#>
    private func getAppInstalled() -> Bool {
        SwiftyLogger.debug("Checking if Nintendo Switch Online App is installed")
        return UIApplication.shared.canOpenURL(URL(string: "com.nintendo.znca://")!)
    }

    /// 証明書がインストールされているかどうかをチェックする
    /// NOTE: いつ呼んでも大丈夫でした
    /// - Returns: <#description#>
    private func getVerified() -> Bool {
        SwiftyLogger.debug("Checking if certificate is installed")
        guard let der = certificate?.derRepresentation else {
            return false
        }
        let secCertificate = SecCertificateCreateWithData(nil, der as CFData)!
        let policy = SecPolicyCreateBasicX509()
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(secCertificate, policy, &trust)
        guard status == errSecSuccess, let trust else {
            return false
        }
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// 証明書が信頼されているかどうかをチェックする
    /// NOTE: 少し時間を置かないとチェックされない
    /// NOTE: 別のトリガーを用意したほうがいい気もする
    /// NOTE: 発行してすぐの証明書は時間の関係でnotValidBeforeがtrueになってしまうのが原因
    /// NOTE: めんどくさいのでその日の00:00:00をnotValidBeforeに設定しているので、相当タイミングが悪くないと一回も失敗しないはず
    /// - Returns: <#description#>
    private func getTrusted() -> Bool {
        SwiftyLogger.debug("Checking if certificate is trusted")
        guard let caCertificate = certificate else {
            return false
        }
        let probeHost = Self.trustProbeHost(for: caCertificate, preferredHosts: options.map(\.host))
        guard let keyPair = try? generateSiteKeyPair(hosts: [probeHost]),
              let certificate = SecCertificateCreateWithData(nil, keyPair.certificate.derRepresentation as CFData)
        else {
            SwiftyLogger.error("Failed to create certificate from DER representation")
            return false
        }
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, probeHost as NSString)
        let status = SecTrustCreateWithCertificates(certificate, policy, &trust)
        guard status == errSecSuccess, let trust else {
            return false
        }
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// 通知が許可されているかをチェックする
    /// - Returns: <#description#>
    private func getAuthorized() async throws -> Bool {
        SwiftyLogger.debug("Checking if notifications are authorized")
        let settings: UNNotificationSettings = try await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized
    }

    private func getConnected() -> Bool {
        manager?.connection.status == .connected
    }
}
