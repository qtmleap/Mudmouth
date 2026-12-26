//
//  Mudmouth+CAIdentity.swift
//  Mudmouth
//
//  Copyright © 2025 QuantumLeap, Corporation. All rights reserved.
//

import Foundation
import SwiftyLogger

/// CAの読み込みと再生成
/// NOTE: Keychainの読み書きとCAの生成はメインスレッドの外で行い、結果だけをメインアクターで反映する
extension Mudmouth {
    typealias CAIdentityResult = Result<CAIdentity, CAIdentityError>

    /// CA証明書を読み込む。保存項目が一つも存在しない場合だけ新規生成する
    /// NOTE: 読み込み中に呼ばれた場合は、進行中の読み込みを共有する
    @discardableResult
    func reloadCAIdentity() -> Task<CAIdentityResult, Never> {
        if let caIdentityLoad {
            return caIdentityLoad
        }
        let load = enqueueCAIdentityWork { store throws(CAIdentityError) in
            try store.loadOrCreate()
        } publish: { result in
            self.caIdentityLoad = nil
            switch result {
                case let .success(identity):
                    self.updateCAIdentity(identity)
                case let .failure(error):
                    SwiftyLogger.error("Failed to load CA identity: \(error)")
                    self.caIdentity = nil
                    self.caLoadError = error
            }
        }
        caIdentityLoad = load
        return load
    }

    /// まだ読み込んでいない場合や、端末ロック中などで読み込めていなかった場合だけ読み込む
    /// NOTE: 読み込み済みなら中断せずに返る
    @discardableResult
    func reloadCAIdentityIfNeeded() async -> CAIdentityResult {
        if let caIdentity {
            return .success(caIdentity)
        }
        return await reloadCAIdentity().value
    }

    /// CA証明書を再生成する。失敗した場合は現在のCAを維持する
    func regenerateCAKeyPair() async throws {
        let result = await enqueueCAIdentityWork { store throws(CAIdentityError) in
            try store.regenerate()
        } publish: { result in
            guard case let .success(identity) = result else {
                return
            }
            self.updateCAIdentity(identity)
            // 以前のCAの状態を新しいCAのものとして見せない
            self.updateCertificateStatus(.init())
            self.refreshCertificateStatus()
        }.value
        _ = try result.get()
    }

    private func updateCAIdentity(_ identity: CAIdentity) {
        caIdentity = identity
        caLoadError = nil
    }

    /// 前の処理の結果が反映された後に実行する
    /// NOTE: 読み込みと再生成が重なると、別々のCAの秘密鍵と証明書が保存されたり、古い結果で上書きされたりする
    private func enqueueCAIdentityWork(
        _ work: @escaping @Sendable (CAIdentityStore) throws(CAIdentityError) -> CAIdentity,
        publish: @escaping @MainActor (CAIdentityResult) -> Void,
    ) -> Task<CAIdentityResult, Never> {
        let previous = caIdentityWork
        let task = Task(priority: .userInitiated) { [caStore] in
            _ = await previous?.value
            let result = await caStore.perform(work)
            publish(result)
            return result
        }
        caIdentityWork = task
        return task
    }
}
