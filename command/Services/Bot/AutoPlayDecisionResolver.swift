//
//  AutoPlayDecisionResolver.swift
//  Naki
//
//  在「AI 推薦」與「送出動作」之間插入的決策層。
//
//  分層意圖：
//      雀魂 oplist（合法動作的權威）
//              ↓
//      Mortal / Core ML（只負責對候選動作評分）
//              ↓
//      本層 Resolver（終局保護、模式閘門、oplist 合法性）
//              ↓
//      LiqiActionSender（組包送出）
//
//  為什麼需要這一層：模型只會「評分」，不會「保證不漏和」。
//  實測過一手 oplist = [discard, riichi, tsumo]，Mortal 回傳 dahai，
//  而送出端忠實照做——把和牌牌打掉了。合法性與終局價值不該由模型決定，
//  伺服器已經明確告訴我們可以自摸，那就必須自摸。
//
//  刻意做成 `nonisolated` 的純函式：不碰 UI、不碰網路，
//  才能對「同一批 oplist + 同一組推薦」寫回歸測試。
//

import Foundation

// MARK: - 決策結果

/// Resolver 對一批 oplist 的裁決
nonisolated enum AutoPlayDecision: Equatable {
    /// 送出這個動作
    case send(action: Recommendation.ActionType, tile: String)
    /// 有值得做的動作，但目前模式不允許自動送出（僅供 UI 呈現）
    case surfaceOnly(action: Recommendation.ActionType, tile: String)
    /// 什麼都不做
    case none(reason: String)
}

// MARK: - Resolver

nonisolated enum AutoPlayDecisionResolver {

    /// 依 oplist、AI 推薦與目前模式決定要送什麼。
    ///
    /// - Parameters:
    ///   - snapshot: 協定層當下的可用操作；**nil 代表沒有權威資料**
    ///   - recommendations: Mortal 的評分結果（可為空）
    ///   - mode: 使用者選的模式
    ///   - seat: 自家座位，用來確認這批 oplist 確實是給我們的
    ///   - isSanma: 這局是不是三麻。true 時**預設不自動送出**（見下方 fail-closed 說明）；兩個例外：
    ///     推薦來自三麻引擎的那一手（`sanmaCapableDecision`），以及伺服器授權的和牌（不吃三麻降級）。
    ///   - recommendationsOplistSequence: 推薦是針對哪一批 oplist 算的；退次選的前提（見下方）
    static func resolve(snapshot: LiqiOperationSnapshot?,
                        recommendations: [Recommendation],
                        mode: AutoPlayMode,
                        seat: Int,
                        isSanma: Bool,
                        sanmaCapableDecision: Bool = false,
                        recommendationsOplistSequence: UInt64? = nil) -> AutoPlayDecision {

        // 三麻 fail-closed：自動模式降級成「只顯示、不送出」。
        //
        // bundled Mortal 只有四麻模型，三麻的 observation 佈局與動作空間都不同
        // （MortalSwift 上游：無三麻權重、無 775×34 encoder、無拔北槽位），
        // 其推薦在三麻是無效輸出，讓它自動送出等於用亂數打牌。
        // 三麻有自己的引擎（雲端 3p、本地 `AkagiSanmaBot`），其決策走下面的例外。
        // 這裡刻意不整條 return `.none`：伺服器授權仍然要看得見，
        // 使用者可以自己決定要不要照做。
        //
        // 例外：`sanmaCapableDecision`（三麻引擎算出的那一手）不降級，
        // 規則見 `AutoPlayGate.Input.sanmaCapableDecision`。
        let effectiveMode: AutoPlayMode =
            (isSanma && !sanmaCapableDecision && mode.sendsActions) ? .recommend : mode

        // 缺少權威資料一律 fail closed。
        // 舊行為是「沒有 snapshot 時預設當自摸送出」，那等於在沒有伺服器授權的
        // 情況下宣告和牌——寧可不做也不能猜。
        guard let snapshot else {
            return .none(reason: "no_oplist")
        }

        // oplist 不是給我們的就不動作（理論上伺服器只推給自己，但不假設）
        guard snapshot.seat == seat else {
            return .none(reason: "seat_mismatch(\(snapshot.seat)!=\(seat))")
        }

        // ── 終局保護：伺服器說可以和，就一定和 ──────────────────────
        //
        // 這條**凌駕 AI 推薦**，也不吃三麻降級（`effectiveMode`）：和牌不需要模型。Mortal 可能因為狀態編碼或役種判定的差異
        // 而沒把和牌排在第一，但「能不能和」的權威在伺服器不在模型；
        // 模型只該決定「和的價值」，不該決定「能不能和」。
        if let hora = snapshot.horaOperation {
            let tile = snapshot.contextTile ?? ""
            switch mode {
            case .auto, .fullAuto:
                return .send(action: .hora, tile: tile)
            case .recommend:
                return .surfaceOnly(action: .hora, tile: tile)
            case .off:
                return .none(reason: "mode_off_with_\(hora)")
            }
        }

        // ── 其餘動作：照 AI 的第一推薦 ────────────────────────────
        if AutoPlayGate.isStale(recommendationsOplistSequence: recommendationsOplistSequence, for: snapshot) {
            return .none(reason: "recommendations_stale")
        }

        guard let first = recommendations.first else {
            // 有副露機會但模型沒有意見 → 送「過」，否則對局會停在那裡等我們回應
            if snapshot.canDecline {
                return effectiveMode.sendsActions
                    ? .send(action: .none, tile: "")
                    : .none(reason: "no_recommendation_mode_\(mode.rawValue)\(isSanma ? "_sanma" : "")")
            }
            return .none(reason: "no_recommendation")
        }

        // 推薦的動作必須真的在 oplist 裡，否則是拿舊推薦操作新 oplist。
        // 首選沒有授權時只退到同一批推論的打牌或過：吃碰槓立直不可逆，且可能來自別的決策點。
        let fallbacks = recommendationsOplistSequence == snapshot.sequence
            ? recommendations.dropFirst().filter { $0.actionType == .discard || $0.actionType == .none }
            : []
        // 立直後只有可略過的自家提示時，摸切代表略過。首選與同批次選共用這個轉換。
        let selfPrompt = snapshot.isOptionalSelfPrompt
        guard let top = ([first] + fallbacks).first(where: {
            (selfPrompt && $0.actionType == .discard) || isSupported($0, by: snapshot)
        }) else {
            return .none(reason: "action_\(first.actionType.rawValue)_not_in_oplist\(snapshot.rawTypes)")
        }

        let decline = selfPrompt && top.actionType == .discard
        let action: Recommendation.ActionType = decline ? .none : top.actionType
        let tile = decline ? "" : top.displayTile
        switch effectiveMode {
        case .auto, .fullAuto:
            return .send(action: action, tile: tile)
        case .recommend:
            return .surfaceOnly(action: action, tile: tile)
        case .off:
            return .none(reason: "mode_off")
        }
    }

    /// 這批 oplist 是否支援該推薦
    static func isSupported(_ recommendation: Recommendation,
                            by snapshot: LiqiOperationSnapshot) -> Bool {
        switch recommendation.actionType {
        case .discard:
            return snapshot.contains(.discard)
        case .riichi:
            return snapshot.contains(.riichi)
        case .chi, .pon, .kan:
            return snapshot.meldChoice(for: recommendation) != nil
        case .hora:
            return snapshot.horaOperation != nil
        case .kita:
            // 拔北（三麻）：oplist type 11（babei）。只有三麻引擎（雲端 3p、本機 AkagiSanma 或 Miai 三麻）
            // 會產出這種推薦（四麻 action space 46 沒有拔北槽位）。
            return snapshot.contains(.babei)
        case .ryukyoku:
            // 九種九牌：oplist type 10（kyushu）。四麻 Mortal 的 action space 有這個槽位
            // （index 44），雲端與三麻引擎也會產出；這裡只認 oplist 是否真的有 kyushu。
            return snapshot.contains(.kyushu)
        case .none:
            // 只取消副露機會或可略過的自摸暗槓／拔北，不能取消必須打牌的回合。
            return snapshot.canDecline
        case .unknown:
            return false
        }
    }

    /// 送出前的最終確認：這批 oplist 還是當初做決策時的那一批嗎？
    ///
    /// 從決策到真正送出中間有延遲（`ActionDelayModel` 抽樣，最長 `ActionDelayModel.maximum`），
    /// 這段期間對局可能已經往前走。序號、座位、來源、觸發牌任一項變了，
    /// 就代表手上這個決策已經過期，不能拿它去操作新的 oplist。
    static func isStillValid(decidedOn decided: LiqiOperationSnapshot,
                             current: LiqiOperationSnapshot?) -> Bool {
        guard let current else { return false }
        return current.sequence == decided.sequence
            && current.seat == decided.seat
            && current.source == decided.source
            && current.contextTile == decided.contextTile
    }
}
