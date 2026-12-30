//
//  GameModels.swift
//  Naki
//
//  Created by Suoie on 2025/12/01.
//  遊戲狀態模型 - 使用 MortalSwift 強類型
//

import Foundation
import MiaiCoreML
import SwiftUI
import MortalSwift

// MARK: - Game State

/// 遊戲狀態（強類型版本）
struct GameState: Equatable {
    /// 場風內的局序 (1-4)＝莊家座位 + 1；南場也是 1-4，場風看 `bakaze`
    var kyoku: Int = 1
    /// 本場
    var honba: Int = 0
    /// 供託（立直棒數）
    var kyotaku: Int = 0
    /// 場風
    var bakaze: Wind = .east
    /// 自風
    var jikaze: Wind = .east
    /// 四家點數
    var scores: [Int] = [25000, 25000, 25000, 25000]
    /// 自己的座位 (0-3)
    var playerId: Int = 0
    /// 寶牌指示牌
    var doraMarkers: [Tile] = []
    /// 是否為三麻
    var is3P: Bool = false

    // MARK: - Computed Properties

    /// 局的顯示名稱 (e.g., "東1局")。`kyoku` 是該場風內的局序（ju + 1），場風看 `bakaze`。
    /// 繁中版給 MCP／log；畫面用 `kyokuDisplayKey`。
    var kyokuDisplayName: String {
        "\(bakazeDisplay)\(kyoku)局"
    }

    /// 場風逐一列 key：語序依語言不同（en 的場風在局數前後都有可能），不能拿 `bakazeDisplay` 內插
    var kyokuDisplayKey: LocalizedStringKey {
        switch bakaze {
        case .east: return "東\(kyoku)局"
        case .south: return "南\(kyoku)局"
        case .west: return "西\(kyoku)局"
        case .north: return "北\(kyoku)局"
        }
    }

    var jikazeDisplayKey: LocalizedStringKey { LocalizedStringKey(jikazeDisplay) }

    /// 自風顯示（繁中 key；畫面用 `jikazeDisplayKey`）
    var jikazeDisplay: String {
        switch jikaze {
        case .east: return "東家"
        case .south: return "南家"
        case .west: return "西家"
        case .north: return "北家"
        }
    }

    /// 場風顯示
    var bakazeDisplay: String {
        switch bakaze {
        case .east: return "東"
        case .south: return "南"
        case .west: return "西"
        case .north: return "北"
        }
    }

    /// 寶牌指示牌（MJAI 字串格式，保持兼容性）
    var doraIndicators: [String] {
        doraMarkers.map { $0.mjaiString }
    }

    // MARK: - Legacy Compatibility

    /// 場風（MJAI 字串格式）
    var bakazeString: String { bakaze.rawValue }
    /// 自風（MJAI 字串格式）
    var jikazeString: String { jikaze.rawValue }
}

// MARK: - Available Actions

/// 「現在能做什麼」——由伺服器推來的 `OptionalOperationList` 導出。
///
/// 權威刻意選 oplist 而不是模型 mask：mask 是 Mortal 對**自己認為的狀態**算出的合法動作，
/// oplist 是伺服器實際授權的動作。送出端（`AutoPlayGate` / `AutoPlayDecisionResolver` /
/// `LiqiActionSender`）本來就只認 oplist；UI 與 `/bot/status` 跟著同一個來源，
/// 才不會出現「徽章亮著但送不出去」或反過來的分歧。
///
/// 純值型別、不碰任何 singleton，因此可以對「這批 oplist → 這七個旗標」直接單測。
nonisolated struct BotAvailableActions: Equatable {
    var canDiscard: Bool = false
    var canRiichi: Bool = false
    var canChi: Bool = false
    var canPon: Bool = false
    var canKan: Bool = false
    var canAgari: Bool = false
    /// 拔北（三麻，oplist type 11 babei）
    var canKita: Bool = false

    /// 沒有任何授權（沒有 oplist ＝ 什麼都不能做，不是「未知」）
    static let none = BotAvailableActions()

    init() {}

    /// - Parameter snapshot: 協定層快照；nil 代表沒有伺服器授權 → 全部 false
    init(snapshot: LiqiOperationSnapshot?) {
        guard let snapshot else { return }
        canDiscard = snapshot.contains(.discard)
        canRiichi = snapshot.contains(.riichi)
        canChi = snapshot.contains(.chi)
        canPon = snapshot.contains(.pon)
        // 槓有三種（暗槓 / 加槓 / 大明槓），任一種都算「可以槓」
        canKan = snapshot.kanOperation != nil
        // 和了兩種（自摸 / 榮和）
        canAgari = snapshot.horaOperation != nil
        // 拔北（三麻）
        canKita = snapshot.contains(.babei)
    }

    /// 是否有任何可用動作
    var hasAny: Bool {
        canDiscard || canRiichi || canChi || canPon || canKan || canAgari || canKita
    }
}

// MARK: - Bot Status

/// Bot 狀態
struct BotStatus: Equatable {
    /// Bot 是否運行中
    var isActive: Bool = false
    /// 模型名稱
    var modelName: String = ""
    /// 玩家座位
    var playerId: Int = 0
    /// 是否為三麻
    var is3P: Bool = false

    /// 這批推薦由誰算出："local" 或 "cloud:<model>"（雲端 overlay 寫入）。
    /// fallback 原則——可以更弱，但必須讓人看得出來：雲端失敗退回本地時
    /// 這裡會如實變回 "local"，UI 與 `/bot/status` 都讀同一份。
    var decisionSource: String = DecisionSource.local
    var localAnalysis = LocalAnalysisState.bundled
    var matchLength: MatchLength?
    var inference: InferenceOrigin?

    var loadedModel: LoadedModel? {
        guard isActive else { return nil }
        if let downloaded = localAnalysis.downloaded { return downloaded }
        guard modelName == Self.bundledModelName && !is3P ||
                is3P && modelName.hasSuffix(Self.akagiSanmaModelName) else { return nil }
        return .builtin(is3P: is3P)
    }

    var actualTitle: String? {
        guard isActive else { return nil }
        if let inference { return inference.title }
        return loadedModel?.info.title
    }

    /// 雲端推論啟用中時的目的主機；nil＝純本地。
    /// 非 nil 代表**對局事件（含自家手牌）正在送往這個主機**——
    /// UI 必須常駐顯示（pluggable-bots-plan 安全節第 3 條）。
    var cloudHost: String? = nil

    /// 雲端已設定但目前退化中（斷路器不健康/退避）——決策在 rollback 本地
    /// （三麻由 Akagi 接手，本機引擎不可用時才會無推薦）。UI 依此把雲端行轉成紅色警示。
    var cloudDegraded: Bool = false

    /// 雲端啟用期間連續以非雲端來源結束的決策數；0＝雲端正常服務
    var cloudFallbackStreak: Int = 0

    /// 側欄「改用本機」的唯一判準：異常列與展開層都讀它。
    var isCloudFallback: Bool {
        cloudHost != nil && (cloudDegraded || cloudFallbackStreak > 0)
    }

    // MARK: - Available Actions
    //
    // 這七個欄位的唯一真實來源是協定層 oplist（見 `BotAvailableActions`）。
    // 不要從別的地方寫進來：多一個沒被呼叫到的寫入點，UI 徽章與 `/bot/status`
    // 就會恆為 false，而且不會有任何錯誤訊息。

    /// 可打牌
    var canDiscard: Bool = false
    /// 可立直
    var canRiichi: Bool = false
    /// 可吃
    var canChi: Bool = false
    /// 可碰
    var canPon: Bool = false
    /// 可槓
    var canKan: Bool = false
    /// 可和
    var canAgari: Bool = false
    /// 可拔北（三麻）
    var canKita: Bool = false

    // MARK: - Computed Properties

    /// 這批推薦是否由雲端模型算出。
    var isCloudDecision: Bool { decisionSource.hasPrefix(DecisionSource.cloudPrefix) }

    /// 這批推薦是否由支援三麻的引擎算出（雲端 3p、本機 Akagi 三麻或 Miai 三麻）。
    /// 三麻放行與 UI 警告的共同判準，規則見 `AutoPlayGate.Input.sanmaCapableDecision`。
    var isSanmaCapableDecision: Bool {
        isCloudDecision || decisionSource == DecisionSource.akagiSanma || decisionSource == DecisionSource.miaiSanma
    }

    /// 內建引擎與純雲端的預設名稱，必須與產生端一致：四麻是 `NativeBotController.botState`
    /// 的內建 Mortal；三麻是 `AkagiSanmaBot.identity.name`（雲端包它時前綴 `cloud+`）與
    /// 沒有本地 bot 時 `CloudBot` 的名稱。`ModelNameProducerTests` 鎖住一致性。
    static let bundledModelName = "mortal"
    static let akagiSanmaModelName = "akagi-sanma-bc"
    static let cloudOnlyModelName = "cloud-only"

    /// 模型顯示名稱
    ///
    /// 三麻內建引擎是 Akagi 三麻（雲端優先、本地接手）；bundled 四麻模型不推三麻
    /// （obs 1012×34 對三麻結構性無效），所以三麻若仍落到四麻名稱要標警告。
    var modelDisplayKey: LocalizedStringKey {
        if modelName.isEmpty && !isActive { return "尚未入局" }
        if localAnalysis == .waitingForRound { return "等待下一局" }
        if isCloudDecision { return is3P ? "雲端推論 (3P)" : "雲端推論 (4P)" }
        if case .active(let loaded) = localAnalysis {
            return loaded.cpuFallback ? "\(loaded.info.displayName) · CPU" : "\(loaded.info.displayName)"
        }
        if is3P && modelName.hasSuffix(Self.akagiSanmaModelName) {
            // 雲端啟用時，雲端算的那一手標雲端 3p；其餘是本地 Akagi 三麻（強度如實標示）
            return "Akagi 三麻・default strength"
        }
        if case .unavailable = localAnalysis, !is3P && modelName == Self.cloudOnlyModelName {
            return "本機引擎無法使用"
        }
        if is3P && modelName == Self.cloudOnlyModelName {
            return "雲端推論 (3P) ⚠️ 未生效，無推論"
        }
        let warn = is3P && !isSanmaCapableDecision
        let base = modelName == Self.bundledModelName ? "Mortal (4P)" : modelName
        return warn ? "\(base) ⚠️ 三麻無專用模型" : LocalizedStringKey(base)
    }

    // MARK: - Mutators

    /// 套用一組由 oplist 導出的可用動作
    mutating func applyAvailableActions(_ actions: BotAvailableActions) {
        canDiscard = actions.canDiscard
        canRiichi = actions.canRiichi
        canChi = actions.canChi
        canPon = actions.canPon
        canKan = actions.canKan
        canAgari = actions.canAgari
        canKita = actions.canKita
    }
}

// MARK: - Recommendation

/// AI 推薦動作
struct Recommendation: Identifiable, Equatable {
    /// 穩定 ID（基於內容）
    var id: String { "\(actionType.rawValue)_\(tile?.mjaiString ?? label)" }

    /// 推薦的牌（打牌時使用）
    let tile: Tile?
    /// 動作標籤（非打牌動作時使用）
    let label: String
    /// 機率 (0.0 ~ 1.0)
    let probability: Double
    /// 動作類型
    let actionType: ActionType
    /// 顯示用補充（例：吃列的實際牌組「用 4m·5m 吃 3m」）。
    /// 有精確牌組才顯示。送出與高亮讀取下方的結構化牌組。
    let detail: String?
    /// 槓的種類（暗槓／加槓／大明槓）。
    let kanKind: LiqiOperationType?
    /// 吃的變體：0＝被吃的牌最小、1＝中間、2＝最大（Mortal 的 chi_low／mid／high）。
    /// 非吃的動作為 nil；`label` 的 `chi_N` 只剩顯示用，executor 與高亮都讀這個欄位。
    let chiVariant: Int?
    /// MJAI 原始副露資訊，保留赤五與同一張牌的數量。不能從顯示文字反推。
    let consumed: [String]?
    let meldTile: String?

    /// 動作類型
    enum ActionType: String, CaseIterable {
        case discard = "discard"
        case riichi = "riichi"
        case chi = "chi"
        case pon = "pon"
        case kan = "kan"
        case hora = "hora"
        /// 拔北（三麻）。只有三麻引擎（雲端 3p／本機 Akagi 三麻或 Miai 三麻）會產出（四麻 action space 46 無此槽位）。
        case kita = "kita"
        /// 九種九牌（配牌時么九牌 ≥ 9 種可宣告流局）。
        ///
        /// rawValue 取 `ryukyoku` 對齊雲端 API 與 MJAI 的動作名；送到雀魂時是
        /// `ReqSelfOperation type=10`（liqi 叫 kyushu）。四麻 Mortal（MortalSwift da7238c）
        /// 的 action index 44 就是 ryukyoku，三麻引擎也會產出。
        case ryukyoku = "ryukyoku"
        case none = "none"
        case unknown = "unknown"

        var displayName: String {
            switch self {
            case .discard: return "打"
            case .riichi: return "立直"
            case .chi: return "吃"
            case .pon: return "碰"
            case .kan: return "槓"
            case .hora: return "和"
            case .kita: return "拔北"
            case .ryukyoku: return "九種九牌"
            case .none: return "過"
            case .unknown: return "?"
            }
        }

        var displayNameKey: LocalizedStringKey { LocalizedStringKey(displayName) }

        var color: Color {
            switch self {
            case .discard: return .blue
            case .riichi: return .orange
            case .chi: return .green
            case .pon: return .purple
            case .kan: return .red
            case .hora: return .yellow
            case .kita: return .teal
            case .ryukyoku: return .brown
            case .none: return .gray
            case .unknown: return .secondary
            }
        }
    }

    // MARK: - Initializers

    /// 強類型初始化（打牌）
    init(tile: Tile, probability: Double, detail: String? = nil) {
        self.tile = tile
        self.label = tile.mjaiString
        self.probability = probability
        self.actionType = .discard
        self.detail = detail
        self.kanKind = nil
        self.consumed = nil
        self.meldTile = nil
        self.chiVariant = nil
    }

    /// 強類型初始化（非打牌動作）
    init(actionType: ActionType, probability: Double, label: String = "",
         detail: String? = nil) {
        self.tile = nil
        self.label = label.isEmpty ? actionType.rawValue : label
        self.probability = probability
        self.actionType = actionType
        self.detail = detail
        self.kanKind = nil
        self.consumed = nil
        self.meldTile = nil
        self.chiVariant = Self.parsedChiVariant(label: self.label, actionType: actionType)
    }

    /// 從 MJAI 字串初始化（保持兼容性）
    init(tile tileString: String, probability: Double, actionType: ActionType,
         detail: String? = nil, kanKind: LiqiOperationType? = nil, chiVariant: Int? = nil,
         consumed: [String]? = nil, meldTile: String? = nil) {
        if actionType == .discard, let t = Tile(mjaiString: tileString) {
            self.tile = t
        } else {
            self.tile = nil
        }
        self.label = tileString
        self.probability = probability
        self.actionType = actionType
        self.detail = detail
        self.kanKind = kanKind
        self.consumed = consumed
        self.meldTile = meldTile
        self.chiVariant = chiVariant ?? Self.parsedChiVariant(label: tileString, actionType: actionType)
    }

    /// 從字典初始化（Legacy）
    init(from dict: [String: Any]) {
        let tileStr = dict["tile"] as? String ?? "?"
        let prob = dict["prob"] as? Double ?? 0.0
        let typeStr = dict["action_type"] as? String ?? "unknown"
        let type = ActionType(rawValue: typeStr) ?? .unknown

        if type == .discard, let t = Tile(mjaiString: tileStr) {
            self.tile = t
        } else {
            self.tile = nil
        }
        self.label = tileStr
        self.probability = prob
        self.actionType = type
        self.detail = dict["detail"] as? String
        self.kanKind = nil
        self.consumed = nil
        self.meldTile = nil
        self.chiVariant = Self.parsedChiVariant(label: tileStr, actionType: type)
    }

    /// 建構邊界：呼叫端沒給變體、只給 `chi_N` 標籤時（字串入口、外部 JSON）在這裡解一次。
    /// 之後所有讀取點都只看 `chiVariant` 欄位。
    private static func parsedChiVariant(label: String, actionType: ActionType) -> Int? {
        actionType == .chi && label.hasPrefix("chi_") ? Int(label.dropFirst(4)) : nil
    }

    // MARK: - Computed Properties

    /// 機率百分比字串
    var percentageString: String {
        String(format: "%.1f%%", probability * 100)
    }

    /// 顯示用的牌面字串
    nonisolated var displayTile: String {
        tile?.mjaiString ?? label
    }

    /// 顯示用的標籤（友好格式）
    var displayLabel: String {
        switch actionType {
        case .chi:
            // chi_0, chi_1, chi_2 -> 吃①, 吃②, 吃③
            if let chiVariant {
                let symbols = ["①", "②", "③"]
                return "吃\(symbols[max(0, min(chiVariant, 2))])"
            }
            return "吃"
        case .pon: return "碰"
        case .kan: return "槓"
        case .hora: return "和"
        case .riichi: return "立直"
        case .kita: return "拔北"
        case .ryukyoku: return "九種九牌"
        case .none: return "過"
        case .discard: return tile?.mjaiString ?? label
        case .unknown: return label
        }
    }

    /// `displayLabel` 的畫面版；捨牌／未知的 label 是牌面字串，查不到 key 就原樣顯示
    var displayLabelKey: LocalizedStringKey { LocalizedStringKey(displayLabel) }

    /// 決策卡與次選列的動作名。
    ///
    /// 打牌**不能用 `displayLabel`**：它是牌名（`8p`），牌面已經畫在旁邊，badge 再說一次
    /// 同一張牌，「要拿它做什麼」反而沒人講。其餘動作的 `displayLabel` 是對的（吃①／立直）。
    var actionName: String { actionType == .discard ? actionType.displayName : displayLabel }

    var actionNameKey: LocalizedStringKey { LocalizedStringKey(actionName) }
}

// MARK: - MahjongTile

/// 麻將牌表示（整合 Tile 強類型和 MJAI 字串）
struct MahjongTile: Identifiable, Equatable, Hashable {
    /// 穩定 ID
    var id: String { mjai }
    /// MJAI 格式字串
    let mjai: String
    /// 強類型 Tile（可選）
    let tile: Tile?

    init(mjai: String) {
        self.mjai = mjai
        self.tile = Tile(mjaiString: mjai)
    }

    init(tile: Tile) {
        self.tile = tile
        self.mjai = tile.mjaiString
    }

    /// 是否為紅寶牌
    var isRed: Bool {
        tile?.isRed ?? mjai.hasSuffix("r")
    }

    /// 牌的中文名稱
    var displayName: String {
        let baseTile = isRed ? String(mjai.dropLast()) : mjai
        let names: [String: String] = [
            "1m": "一萬", "2m": "二萬", "3m": "三萬", "4m": "四萬", "5m": "五萬",
            "6m": "六萬", "7m": "七萬", "8m": "八萬", "9m": "九萬",
            "1p": "一筒", "2p": "二筒", "3p": "三筒", "4p": "四筒", "5p": "五筒",
            "6p": "六筒", "7p": "七筒", "8p": "八筒", "9p": "九筒",
            "1s": "一索", "2s": "二索", "3s": "三索", "4s": "四索", "5s": "五索",
            "6s": "六索", "7s": "七索", "8s": "八索", "9s": "九索",
            "E": "東", "S": "南", "W": "西", "N": "北",
            "P": "白", "F": "發", "C": "中",
        ]
        let name = names[baseTile] ?? mjai
        return isRed ? "紅\(name)" : name
    }

    /// `displayName` 的畫面版（繁中牌名就是 key）
    var displayNameKey: LocalizedStringKey { LocalizedStringKey(displayName) }

    /// 無障礙可讀名稱（VoiceOver 用）
    /// 數牌「一萬…九萬 / 一筒…九筒 / 一索…九索」、字牌「東南西北白發中」、紅寶牌加「紅」前綴（如「紅五萬」）。
    var accessibleName: String { L10n.text(.init(displayName)) }
}

extension Array where Element == Recommendation {
    /// log 用的前 6 項摘要：`discard:5m@42.1% riichi:-@30.0% ...`
    var logSummary: String {
        prefix(6)
            .map { "\($0.actionType.rawValue):\($0.displayTile)@\($0.percentageString)" }
            .joined(separator: " ")
    }
}
