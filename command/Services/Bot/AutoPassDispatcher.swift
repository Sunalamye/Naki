//
//  AutoPassDispatcher.swift
//  Naki
//
//  「模型判斷不做副露 → 主動送過」的送出與收工策略。
//

import Foundation

/// 主動送「過」的結果
enum AutoPassOutcome: Equatable {
    /// 送出成功；該批 oplist 已在**送出成功之後**標記為已處理
    case handled(attempts: Int)
    /// 用完重試次數仍送不出去；oplist 保留 pending，留給下一輪重試
    case failed(attempts: Int)
    /// 一次都沒送：執行被取消，或這批 oplist 已被換掉
    case superseded
}

/// 送出「過」，並且**只在送出成功之後**才消化 oplist。
///
/// 順序不可以顛倒成「先 `markHandled` 再 `await pass()`」：只要送出失敗（沒有
/// game-gateway、JS 端沒有 OPEN 的雀魂連線、`callJavaScript` 丟例外），這批機會就在
/// **沒有送出任何 request** 的情況下被消化掉，引擎再也看不到它，對局只能等伺服器
/// 逾時代打。和牌路徑是同一個語意。
///
/// 做成無依賴的獨立型別是為了**可單測**。
/// 把送出通道、oplist 儲存體、「是否仍是當前執行」全部做成參數後，
/// 「失敗保留 pending、成功才 handled」就有機械驗收依據。
enum AutoPassDispatcher {

    /// 重試參數（正式路徑與 executor 的「過」同一組：`Timing.passAttempts`／`passRetry`）
    ///
    /// 與和牌路徑同型：短間隔、次數有限。用完次數**不** markHandled——
    /// 保留 pending 才能讓 1 秒輪詢在下一輪重新嘗試（還在伺服器的操作時限內，
    /// 多等幾輪沒有代價，靜默放棄機會才有）。
    nonisolated struct RetryPolicy {
        /// 5 次與 0.2 秒的數值理由未知；只有單測直接用預設值
        var maxAttempts: Int = 5
        var delay: TimeInterval = 0.2

        static let `default` = RetryPolicy()
    }

    /// - Parameters:
    ///   - sequence: 觸發這次「過」的 oplist 序號；送出成功後才用它 `markHandled`
    ///   - store: oplist 儲存體（正式路徑是 `LiqiOperationStore.shared`）
    ///   - policy: 重試次數與間隔
    ///   - isCurrent: 這次執行是否仍有效；引擎傳 `!Task.isCancelled`
    ///   - log: 診斷輸出
    ///   - send: 實際送出；`success` 的判準由呼叫端決定（引擎傳入「同 msgId RESPONSE 且無 error」）
    @discardableResult
    static func send(
        sequence: UInt64,
        store: LiqiOperationStore,
        policy: RetryPolicy = .default,
        isCurrent: () -> Bool = { true },
        wait: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        log: (String) -> Void = { _ in },
        send: () async -> LiqiSendResult
    ) async -> AutoPassOutcome {

        var attempts = 0
        while attempts < policy.maxAttempts {
            // 執行被取消就停手。
            guard isCurrent() else { return .superseded }

            // 這批 oplist 已被換掉（對局往前走了）就不要再送——
            // 遲到的「過」會落在下一批機會上，等於替下一個決策做主。
            guard store.pending?.sequence == sequence else {
                log("⏭️ 過: oplist 已更新，捨棄這次送出 (seq=\(sequence))")
                return .superseded
            }

            guard let attempt = store.beginAttempt(sequence, automatic: true) else { return .superseded }
            attempts += 1
            let result = await send()
            // 成功回覆只消化原批。等待期間切模式不能把已被受理的過變成可再送。
            guard store.finishAttempt(attempt, accepted: result.success) else { return .superseded }
            guard result.success || isCurrent() else { return .superseded }
            log(result.logLine)

            if result.success {
                return .handled(attempts: attempts)
            }

            // 斷線重送無望；停手讓引擎走跨輪退避並立即報停滯
            guard !result.isOffline else { break }
            guard attempts < policy.maxAttempts else { break }
            log("⚠️ 過送出失敗, 重試 \(attempts + 1)/\(policy.maxAttempts)")
            if policy.delay > 0 {
                await wait(policy.delay)
            }
        }

        log("❌ 過送出失敗 \(attempts) 次, 保留 oplist 等下一輪 (seq=\(sequence))")
        return .failed(attempts: attempts)
    }
}
