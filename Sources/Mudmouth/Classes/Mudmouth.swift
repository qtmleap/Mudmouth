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
    private(set) var manager: NETunnelProviderManager? {
        willSet {
            SwiftyLogger.debug("Interceptor: VPN Manager updated \(newValue)")
            // 現在の値ではなく、新しくセットする値がnilかどうかでチェックする
            isVPNInstalled = newValue != nil
        }
        didSet {
            // 起動直後は状態変化の通知が来ないので、読み込んだ時点の状態を反映する
            updateVPNStatus(manager?.connection.status ?? .invalid)
        }
    }

    /// CA秘密鍵と証明書。必要になるまで読み込まない
    /// NOTE: Keychainを読み取れない場合はnilのまま保持し、新規生成はしない
    var caIdentity: CAIdentity?
    /// 直近のCA読み込みエラー。まだ読み込んでいない場合はnil
    public internal(set) var caLoadError: CAIdentityError?
    /// 最後に始めたCAの読み込みか再生成。次の処理はこの完了を待つ
    @ObservationIgnored var caIdentityWork: Task<CAIdentityResult, Never>?
    /// 進行中のCAの読み込み
    @ObservationIgnored var caIdentityLoad: Task<CAIdentityResult, Never>?

    /// CA証明書
    var certificate: Certificate? {
        caIdentity?.certificate
    }

    /// CA秘密鍵と証明書が正しい組かどうか
    var isCAIdentityValid: Bool {
        caIdentity?.isValid ?? false
    }

    /// 新しいCA証明書のNameConstraintsで許可するドメイン（空配列は任意ホスト許可の汎用モード）
    public nonisolated static let defaultPermittedDNSDomains: [String] = []

    public static let `default`: Mudmouth = .init()
    let caStore: CAIdentityStore
    private let port: Int = 16_836
    private let bundleIdentifier: String = "\(Bundle.main.bundleIdentifier!).packet-tunnel"
    let generator: UINotificationFeedbackGenerator = .init()
    private var timer: Timer?
    private let loadManagers: @MainActor () async throws -> [NETunnelProviderManager]
    private let evaluateCertificateStatus: @Sendable (CAIdentity) async -> CertificateStatus
    /// 証明書の状態の確認を始めた回数。最後に始めた確認の結果だけを反映する
    @ObservationIgnored private var certificateStatusGeneration = 0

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

    /// VPNの接続状態。VPN構成がない、またはまだ読み込んでいない場合は`.invalid`
    /// NOTE: VPN構成を読み込んだときと、VPNの状態が変更されたときに更新する
    public private(set) var vpnStatus: NEVPNStatus = .invalid {
        willSet {
            SwiftyLogger.debug("Interceptor: vpnStatus changed from \(vpnStatus.rawValue) to \(newValue.rawValue)")
        }
    }

    /// VPNに接続されているかどうか
    public var isConnected: Bool {
        vpnStatus == .connected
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
        // 保存直後の接続は`.invalid`のことがあるので読み込み直す
        _ = await currentVPNStatus()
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

    /// VPNトンネルを開始する
    /// - Parameter options: キャプチャ対象。既定値はなく、必ず利用者が設定したホストを呼び出し側から渡す
    /// - Parameter shouldStart: VPN構成の読み込みと保存を待った後、開始する直前に確認する。`false`なら何も開始せず、エラーにもしない
    public func startVPNTunnel(options: [ProxyOption], shouldStart: (@MainActor () -> Bool)? = nil) async throws {
        try CaptureAuthorization.requireConsent()
        SwiftyLogger.debug("Interceptor: Starting VPN Tunnel")
        // 一応マネージャーがあるかをチェックする
        guard let manager = try await reloadManager()
        else {
            throw NSError(domain: "Mudmouth", code: 1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("ERROR_VPN_NOT_SET_UP", bundle: .module, comment: "")])
        }
        // 起動時には読み込まないので、ここで初めて読み込むことがある
        await reloadCAIdentityIfNeeded()
        // キャプチャするドメインを指定して鍵を生成する
        let keyPair: KeyPair = try generateSiteKeyPair(hosts: options.targets(keyPath: \.capture))
        #if !targetEnvironment(simulator)
        // シミュレータではCAを信頼できないので、FirstLaunchViewと同様に確認しない
        try await requireTrustedCertificate()
        #endif
        // VPN設定を有効化する
        manager.isEnabled = true
        // 何をしているのかはよくわからない
        try await manager.saveToPreferences()
        SwiftyLogger.debug("Interceptor: VPN Manager configured")

        SwiftyLogger.debug("Interceptor: \(NEVPNConnectionStartOptionPassword)")
        // サイト用の証明書をパスワードに同梱し、アプリに渡す
        // ついでにターゲット情報も渡す
        // ターゲットに合致したときにキャプチャしたパケットを渡す仕組み
        // NOTE: ここから開始するまでの間に`await`を挟まないこと
        if let shouldStart, !shouldStart() {
            return
        }
        try CaptureAuthorization.requireConsent()
        try manager.connection.startVPNTunnel(options: [
            NEVPNConnectionProxyTargets: options.data as NSObject,
            NEVPNConnectionStartOptionPassword: keyPair.data as NSObject,
        ])
        generator.notificationOccurred(.success)
    }

    /// CA証明書の信頼状態を確認し直し、信頼されていなければ開始を中止する
    /// NOTE: 信頼されていないCAで開始すると、対象ホストへの通信がすべて失敗する
    /// NOTE: 待っている間に別の確認が始まっても、自分で確認した結果で判断する
    func requireTrustedCertificate() async throws {
        let checked = try? await reloadCAIdentityIfNeeded().get().certificate
        let status = await refreshCertificateStatus().value
        // 待っている間にCAが再生成された場合、開始に使う証明書は古いCAで発行したものになる
        guard status.isTrusted, certificate == checked else {
            throw MudmouthError.certificateNotTrusted
        }
    }

    /// CA証明書の状態を確認し直す。CAをまだ読み込んでいなければ先に読み込む
    /// 読み込みと評価はメインスレッドの外で行い、終わるまでは現在の値を維持する
    /// - Returns: この確認の結果。後から始まった確認がある場合、`isVerified`と`isTrusted`には反映されない
    @discardableResult
    func refreshCertificateStatus() -> Task<CertificateStatus, Never> {
        certificateStatusGeneration += 1
        let generation = certificateStatusGeneration
        // 待っている間に再生成されても、確認を始めた時点のCAを評価する
        let current = caIdentity
        return Task { [evaluateCertificateStatus] in
            var identity = current
            if identity == nil {
                identity = try? await reloadCAIdentityIfNeeded().get()
            }
            var status = CertificateStatus()
            if let identity {
                status = await Task.detached(priority: .userInitiated) { await evaluateCertificateStatus(identity) }.value
            }
            if generation == certificateStatusGeneration {
                updateCertificateStatus(status)
            }
            return status
        }
    }

    /// 利用者の操作によらない確認。起動時や同意画面の表示中にも呼ばれるので、同意前にCAを読み込んだり生成したりしない
    /// NOTE: アプリがアクティブになった後に同意することもあるので、設定画面の表示時にも呼ぶこと
    func refreshCertificateStatusIfAuthorized() {
        if caIdentity != nil || CaptureAuthorization.isGranted {
            refreshCertificateStatus()
        }
    }

    func updateCertificateStatus(_ status: CertificateStatus) {
        // 同じ値の代入で画面を再描画させない
        if isVerified != status.isVerified {
            isVerified = status.isVerified
        }
        if isTrusted != status.isTrusted {
            isTrusted = status.isTrusted
        }
    }

    /// 指定されたNintendo Switch Appのコンテンツを開く
    /// NOTE: イカリング3とタヌポータルしか効かない
    /// - Parameter contentId: <#contentId description#>
    public func openURL(_ contentId: ContentId) {
        UIApplication.shared.open(URL(unsafeString: "com.nintendo.znca://znca/game/\(contentId.rawValue)"))
    }

    /// サイト用の証明書を発行する
    /// NOTE: 現在は指定したサイトにのみ有効な設定
    /// - Parameter hosts: 証明書のSANに含めるホスト
    func generateSiteKeyPair(hosts: [String]) throws -> KeyPair {
        guard let caIdentity else {
            throw caLoadError ?? .caUnavailable
        }
        return try Self.siteKeyPair(hosts: hosts, issuer: caIdentity)
    }

    /// NOTE: ライブラリを利用するアプリのバンドルIDで初期化
    public convenience init(permittedDNSDomains: [String] = Mudmouth.defaultPermittedDNSDomains) {
        self.init(storage: KeychainCAIdentityStorage(service: Bundle.main.bundleIdentifier!), permittedDNSDomains: permittedDNSDomains)
    }

    init(
        storage: any CAIdentityStorage,
        permittedDNSDomains: [String] = Mudmouth.defaultPermittedDNSDomains,
        observeLifecycle: Bool = true,
        evaluateCertificateStatus: @escaping @Sendable (CAIdentity) async -> CertificateStatus = { Mudmouth.evaluateCertificateStatus(of: $0) },
        loadManagers: @escaping @MainActor () async throws -> [NETunnelProviderManager] = {
            try await NETunnelProviderManager.loadAllFromPreferences()
        },
    ) {
        #if DEBUG || targetEnvironment(simulator)
        SwiftyLogger.debug("Mudmouth: Initializing in DEBUG mode")
        #else
        SwiftyLogger.debug("Mudmouth: Initializing in RELEASE mode")
        #endif
        self.loadManagers = loadManagers
        self.evaluateCertificateStatus = evaluateCertificateStatus
        caStore = .init(storage: storage, permittedDNSDomains: permittedDNSDomains)
        guard observeLifecycle else {
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(statusDidChange(_:)), name: .NEVPNStatusDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willEnterForegroundNotification), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackgroundNotification), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActiveNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// VPN接続が変化するたびに呼ばれる
    @objc
    func statusDidChange(_ notification: Notification) {
        SwiftyLogger.debug("Interceptor: VPN Status Changed")
        // 構成を読み込む前に届いた通知では、通知元の接続の状態を使う
        let connection = manager?.connection ?? notification.object as? NEVPNConnection
        updateVPNStatus(connection?.status ?? .invalid)
    }

    private func updateVPNStatus(_ status: NEVPNStatus) {
        // 同じ値の代入で画面を再描画させない
        if vpnStatus != status {
            vpnStatus = status
        }
    }

    /// VPN構成を読み込み直す。`vpnStatus`も更新される。失敗した場合は現在のマネージャを維持する
    @discardableResult
    func reloadManager() async throws -> NETunnelProviderManager? {
        manager = try await loadManagers().first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bundleIdentifier
        })
        return manager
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
        isAPPInstalled = getAppInstalled()
        refreshCertificateStatusIfAuthorized()
        Task(priority: .background, operation: {
            self.isAuthorized = try await getAuthorized()
            // VPN設定を読み込んでマネージャをロードする
            // NOTE: VPN設定が有効かどうかのチェックはwillSetで実行するのでgetVPNInstalledは不要
            try await self.reloadManager()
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

    /// 通知が許可されているかをチェックする
    /// - Returns: <#description#>
    private func getAuthorized() async throws -> Bool {
        SwiftyLogger.debug("Checking if notifications are authorized")
        let settings: UNNotificationSettings = try await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized
    }
}
