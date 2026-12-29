//
//  SelfActionEchoTracker.swift
//  Naki
//
//  送出驗證的第 3 層：伺服器**執行**了我們的動作嗎？
//
//  前兩層都會騙人——2026-08-06 東家開局第一打，`sendRaw` 成功、RESPONSE 也無 error，
//  伺服器卻整整 16 秒沒動作（同局其他 59 次送出的回音都在 1 秒內）。唯一可信的事實是
//  伺服器把我方動作廣播回來。依送出前的位置核對本次動作與牌，等多久、沒等到怎麼辦
//  在 `AutoPlayActionExecutor`。
//

import Foundation

/// 同一手動作必須對得上種類、已知牌張和副露組合，包含赤五。
struct SelfActionEcho {
    let kind: LiqiOperationType
    let tile: String?
    let consumed: [String]

    init(_ kind: LiqiOperationType, tile: String? = nil, consumed: [String] = []) {
        self.kind = kind
        self.tile = tile
        self.consumed = consumed.sorted()
    }

    func matches(_ actual: SelfActionEcho) -> Bool {
        guard kind == actual.kind, tile == nil || tile == actual.tile else { return false }
        if kind == .ankan, consumed.count == 1 {
            let base = consumed[0].replacingOccurrences(of: "r", with: "")
            return actual.consumed.count == 4 && actual.consumed.allSatisfy {
                $0.replacingOccurrences(of: "r", with: "") == base
            }
        }
        return consumed.isEmpty || consumed == actual.consumed
    }
}

@MainActor
protocol SelfActionEchoObserving {
    var count: UInt64 { get }
    func waitForEcho(_ expected: SelfActionEcho, after baseline: UInt64, timeoutMs: Int) async -> Bool
}

@MainActor
final class SelfActionEchoTracker: SelfActionEchoObserving {
    static let shared = SelfActionEchoTracker()
    private(set) var count: UInt64 = 0
    // RESPONSE 之前可能已有數筆廣播。只認送出後第一個自家動作，不能跨巡認下一手。
    private var recent: [SelfActionEcho] = []

    nonisolated deinit {}

    func invalidate() {
        count &+= 1
        recent.removeAll()
    }

    func record(_ event: [String: Any], action: String, data: [String: Any], seat: Int) {
        guard let type = event["type"] as? String, Self.isEcho(type: type, actor: event["actor"] as? Int, seat: seat)
        else { return }
        let tile = event["pai"] as? String
        let consumed = event["consumed"] as? [String] ?? []
        let echo: SelfActionEcho
        switch type {
        case "reach":
            // 宣告與打牌是同一個 ActionDiscardTile，以同包的 dahai 核對宣言牌。
            return
        case "dahai":
            let reach = data["isLiqi"] as? Bool == true || data["isWliqi"] as? Bool == true
            echo = SelfActionEcho(reach ? .riichi : .discard, tile: tile)
        case "chi": echo = SelfActionEcho(.chi, tile: tile, consumed: consumed)
        case "pon": echo = SelfActionEcho(.pon, tile: tile, consumed: consumed)
        case "ankan": echo = SelfActionEcho(.ankan, consumed: consumed)
        case "kakan": echo = SelfActionEcho(.kakan, tile: tile, consumed: consumed)
        case "daiminkan": echo = SelfActionEcho(.minkan, tile: tile, consumed: consumed)
        case "nukidora", "kita": echo = SelfActionEcho(.babei)
        case "end_kyoku":
            let winners = data["hules"] as? [[String: Any]] ?? []
            if action == "ActionHule", let win = winners.first(where: { $0["seat"] as? Int == seat }) {
                echo = SelfActionEcho(win["zimo"] as? Bool == true ? .tsumo : .ron)
            } else if action == "ActionLiuJu", data["seat"] as? Int == seat {
                echo = SelfActionEcho(.kyushu)
            } else {
                // 別家和牌、荒牌或未提供可確認的和牌者不能當成本人的成功回音。
                echo = SelfActionEcho(.none)
            }
        default: return
        }
        count &+= 1
        recent.append(echo)
        if recent.count > 16 { recent.removeFirst() }
    }

    func waitForEcho(_ expected: SelfActionEcho, after baseline: UInt64, timeoutMs: Int) async -> Bool {
        guard timeoutMs > 0 else { return true }
        let clock = ContinuousClock()
        let until = clock.now.advanced(by: .milliseconds(timeoutMs))
        while count == baseline, clock.now < until {
            do { try await clock.sleep(until: min(until, clock.now.advanced(by: .milliseconds(40)))) }
            catch { return false }
        }
        let distance = count &- baseline
        guard !Task.isCancelled, distance > 0, distance <= UInt64(recent.count) else { return false }
        return expected.matches(recent[recent.count - Int(distance)])
    }

    static func isEcho(type: String, actor: Int?, seat: Int) -> Bool {
        type == "end_kyoku" || (selfActionTypes.contains(type) && actor == seat)
    }

    private static let selfActionTypes: Set<String> = [
        "dahai", "reach", "chi", "pon", "daiminkan", "ankan", "kakan",
        "nukidora", "kita",
    ]
}
