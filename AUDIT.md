# Naki 驗證紀錄

## 2027-01-01　Miai、重連與自動操作

這輪從 `v2.22.0` 的 `438eed8` 開始。各元件的授權與狀態轉移見[轉換矩陣](docs/decision-lifecycle.md)，重現與修正依據見[開發紀錄](docs/archive/notes/decision-lifecycle-implementation-notes.md)。

- **已重現**　刪除 Bot 後舊倒數仍能送出。手動要求失敗後，同一手無法取消自動操作。臨時指定賽制時，重播還會略過當前決策的雲端推論。已受理的手動跳過可能留著舊推薦。以上用受控送出端、合成封包和本機攔截器重現。
- **賽制與錄影**　依整場直接模式或段位對照表自動辨識東風和半莊。相同身分、座位和桌型的特殊房重連可保留本場答案。損壞、矛盾或跨場的資料不可繼承。暫定規則允許複盤時重選。含重連快照的牌譜先檢查可還原的牌局，再按每手實際引擎報告來源。
- **開發驗證**　以候選 SDK 和隔離主程式做過一輪 1,390 項單元測試。測試名單、原始碼及異變選擇在開發中仍有調整。正式驗收須在固定提交重跑，依[發版指引](.claude/skills/release-manager/references/reference.md)重讀完整測試、異變證據及安裝包。舊版測試與加速實驗均不折抵。套件結果見 [MiaiCoreML 0.2.1 驗收](https://github.com/Sunalamye/MiaiCoreML/blob/main/reports/validation-0.2.1.md)。
- **未驗證**　真實伺服器在不同房型的重連封包、出牌動畫完成時刻、第三方雲端 422 的原因與 iOS 裝置執行狀況。沒有以真人對局測試。

## 2026-12-28　重連、配桌與動作確認

這一輪以 `main@33af703` 和先前尚未提交的修改為起點。最新結果見[重連、動作確認與桌面顯示](docs/archive/notes/restore-and-action-implementation-notes.md)，協定欄位與快照限制見[技術說明](docs/majsoul-unity-protocol.md)。

- **已驗證**　異常局首不再重送上一局確認。局中重連只按可還原的資料重建手牌與副露。新桌不接手舊的配桌觀察、操作或回音。已結束的牌局只結案一次。手動操作受理後同批不得重送，明確拒絕也不能被換批改判為成功。動作與回覆透過合成封包和本機攔截驗證。
- **已驗證**　Swift 1,341 項、JavaScript 391 項。兩份牌譜共 185 個決策，修正前後指紋一致。離線 WebKit 畫布已核對立直牌、赤五、失效推薦與停用後清除。
- **未驗證**　正式服回音、真實重連時序與快照編碼、雲端服務回傳 422 的原因、Unity 實際牌桌與 iOS 實機。只有本機建置與封裝，不代表已上架或發布。

下方是當時版本的分階段紀錄。2026 年 8 月的基準為 `7de0a04`，10 月補入測試、三麻與拔北實測。當時的 live 結果不代表本輪原始碼。相同項目以最近日期的驗收範圍為準。

## 2026-12-28　重連與自動操作第二輪

這輪處理了六組可重現的差距。離線測試使用合成 Liqi、隔離錄影、內建模型與攔截的送出端。重跑方法見[前一輪紀錄](docs/archive/notes/state-fixes-implementation-notes.md#重跑方式)。本機的 `.swfd/logs/agy-fixes-20261228/` 保存受測清單、變異與斷言摘要。

| 情境 | 驗收依據 |
| --- | --- |
| 加槓或大明槓的指示牌提前到，接著暗槓 | `Irc2BridgeTests` 比對兩次槓、補摸和捨牌的整段順序，包含第二張指示牌在暗槓或補摸封包抵達的情形。 |
| 新操作被舊延遲擋住 | `AutoPlayEngineTests` 攔截送出內容，分別測換批、無額外通知、換局、改模式、手動替換和重試。相同批次的一般推薦刷新仍保留延遲。 |
| 停用期間誤報局末確認停滯 | `AutoConfirmEngineTests` 控制時鐘，涵蓋暫停期間有無輪詢、第一送成功、逾時重試和額度用盡。 |
| 新 Bot 仍讀到上一場的局況 | `NakiWebCoordinatorTests` 在三麻轉四麻、尚未消費 `start_game` 的時點核對座位、局數與和牌裁決。 |
| 立直後舊四張入選暗槓、次選摸切無法取消 | `BundledCoreMLBotTests` 比對候選、待牌和紅五。`AutoPlayEngineTests` 經雲端映射、決策和封包檢查同批次選，拒絕過期、無法確認批次和混合未知操作。 |
| 純快照缺副露、重連錄影重複或遺失 | `Irc2BridgeTests` 串接協議、三四麻引擎和協調器。`MJAIEventStreamTests` 讀回錄影，核對舊局保留、同局替換、重複牌及合法連莊。 |

三麻搶北保留上一捨牌的模型欄位，和牌對象仍為拔北者。`AkagiSanmaBotTests.testRobbingNorthObservationAndTarget` 比對兩種事件名稱以及實際傳給模型的輸入。

**未驗證**　實際網路重連與操作回音、真實副露快照的代碼與排列、Mushin 422 的服務端原因。快照缺少完整先後順序，無法單憑 `index_player` 和手牌張數確定末張一定是摸牌。[快照處理與邊界](docs/majsoul-unity-protocol.md#有副露的重連快照)

## 2026-12-27 狀態機複驗

基準為 `33af703` 及本次工作樹。[工作紀錄](docs/archive/notes/state-fixes-implementation-notes.md) 列出重現條件、修正、反向測試與仍需現場確認的項目。此輪未進入任何帳號或對局，原有 live 記錄只代表測試當時的程式版本。

- 閒家首摸、槓後寶牌及大明槓補摸的 HTTP 請求次數已用合成封包、內建四麻模型和本機攔截的 HTTP 驗證。原始 Mushin 422 的服務端原因仍未驗證。
- 本地立直試算不再把合成宣言留在局面。舊頁回呼、跨操作序號的推薦、延後返回的確認，以及逾時取消與副露多選，均有隔離測試。
- 自動動作的上線驗收仍缺伺服器對多組槓 `index` 的實際解讀、立直後取消選項的回音、真實斷線時序與插件視覺表現。

## 結論

Naki 的 Unity WebSocket → Liqi → MortalSwift → Liqi sender 主鏈已存在，四麻 observation／mask fixtures 與 resolver 純邏輯也有測試。兩個可直接造成漏和的整合漏洞在 source 層已收斂，並自 2026-08-02 起有注入式 fixture 逐條驗（§15.5）；但「能自摸時必定自摸」的**端到端**驗收仍未完成——那條路要 live 對局才走得到。因此不能宣稱問題已完全修復，也不能把目前 bundled 權重稱為最新最強模型。

## 已驗證

| 項目 | 證據 | 結果 |
|------|------|------|
| 客戶端 | live Naki `/js` 唯讀 probe | Unity WebGL 4.0.45；Laya／DesktopMgr／uiscript 不存在 |
| Debug API | live `/status`、`/bot/status`、`/game/*` | loopback server 與 Swift protocol state 可用 |
| MCP registry | live `tools/list`（2026-08-01） | 2026-08-01 live 為 42 tools（含 6 個已於 2026-08-02 移除的 highlight 失敗樁）；2026-10-13 靜態計數 40（40 個工具型別的 `static let name`、`MCPToolRegistry.registerBuiltInTools` 40 處 `register(`；同日移除三個過時匹配工具，原為 43），**未 live 複查**；現行數字一律現查 `tools/list` |
| Liqi schema | live manifest fresh download + byte compare | 基準＝官方資源包重抽（`check-liqi-drift.sh`），2026-10-17 逐位元組相同；缺口：live 流量語意未驗 |
| config | live manifest fresh download + repo parser | 41 tables／263 sheets／119,289 rows |
| Mortal parity | fresh Debug／Release tests | 各 47 tests 通過；固定 fixtures obs／mask 零落差 |
| Naki unit tests | fresh NakiTests（2026-10-13 整合閘；本列的測試覆蓋清單是 2026-10-01 審查修正當時所寫） | 1003 tests、0 failures（2026-10-13 主線整合閘數字，`.swfd/logs/merge-main/test-5f78080.log`；218 為 2026-08-02 的舊數字）；含 resolver、fail-safe fixture、協定負分／NOTIFY 按欄位號、Debug server 加固、插件載入與更新預覽 |
| JS 回歸（node 合成） | `scripts/plugin-regression.cjs`、`keepalive-regression.cjs` | plugin 29/29、keepalive 11/11（2026-10-13 實跑；舊數字 23/23、11/11、7/7 的第三項 name-hider 已無獨立腳本，`__nakiHideNames` 由 plugin-regression 涵蓋）；**只驗 JS 邏輯，不是 live 頁面** |
| 建置 | macOS Release、iOS Simulator | 皆 BUILD SUCCEEDED（2026-10-01）；iOS 實機未驗 |
| runtime ron | request／response／ActionHule trace | type 9 走 `inputOperation` 成功 |
| runtime pon | request／response／ActionChiPengGang trace | type 3 走 `inputChiPengGang` 成功 |
| WebGL hook | live `__nakiHighlight.state()` | hook 與染色分支有執行 |

## 已確認差距

### P0：自摸 resolver 仍可能不被呼叫（source 已收斂，live 未驗證）

原始差距：`AutoPlayDecisionResolver` 本身會讓 server oplist 的 tsumo／ron 凌駕 AI，但當時的 `WebViewModel`（p3-4 已刪除，狀態機在 `AutoPlayEngine`）以 Mortal recommendation 是否非空作為進入自動動作的條件；空推薦時 timer 只補副露 pass。結果是 server 即使給 type 8，只要 Mortal 回空推薦就可能完全不進 resolver。

現況：輪詢改走 `AutoPlayGate`，空推薦 ＋ `snapshot.horaOperation != nil` 回 `.forceHora`，該分支不受「無推薦就不觸發」限制（p3-2 起這條路在 `AutoPlayEngine.runCycle()` 裡，延遲 0 直接進 resolver）。

機械驗收（2026-08-02）：`NakiTests/AutoPlayFailsafeFixtureTests` 的 fixture A（空推薦 ＋ oplist `[8]`）與 D（老化 3 秒的 `[3,9]`）以注入的 oplist 走完 gate → resolver → sender，斷言送出的 bytes 是 `12020808`／`12020809`。實跑 mutation：拿掉 gate 的 `forceHora` 分支 → A、B、B'、D 四個測試轉紅。
**仍未驗證**：live 對局沒有出現過這個分支（§15.4：兩次和牌模型都給 `hora@99.6%` 以上）。

### P0：hora send 失敗仍可能被標成完成（source 已收斂，live 未驗證）

原始差距：外層在呼叫 sender 後，只看 resolved action 是 `.hora` 就 `markHandled`，沒有拿到實際 `LiqiSendResult`；沒有 game-gateway、JS send 失敗或 server 拒絕時，pending opportunity 會被吃掉且不重試。

現況：送出層收斂成 `AutoPlayActionExecutor`（p2-1），它回傳 `LiqiSendResult?`，只有 `success == true` 才 `markHandled`；和牌失敗由 `AutoPlayEngine.deliver`（p3-2，`while` 迴圈取代原本的 async 遞迴）走 bounded retry（15 次 × 0.2 秒），用完仍不標記。

機械驗收（2026-08-02）：fixture B（第 1 次 `no_open_majsoul_connection`、第 2 次成功）斷言重試期間看到的 oplist 序號沒變、成功後才 `pending == nil`；fixture B'（一路失敗）斷言 3 次用完後 `pending` 仍在，且通道恢復後同一批 oplist 還能送成功。
p2-1 之後 fixture 走的是**正式的** `AutoPlayActionExecutor`（不再是 harness 自己抄的第三份 switch），所以 mutation 直接動產品程式碼即可：把 `if result.success` 拿掉（不論成敗都 `markHandled`）→ B、B' 與 `AutoPlayActionExecutorTests.testFailedSendKeepsOplistPending` 三個測試轉紅（9 個 assertion）。
**仍未驗證**：live 對局沒有出現過 send 失敗（§15.4：兩次都是第 1 次就成功）。

### 已處理（source）：Legacy iOS 的 server-authoritative 保護（無 live 驗證）

iOS 17–25 的 `LegacyWebViewModel` 曾直接使用 AI 第一推薦，沒有 resolver、oplist action 檢查、seat check、stale check 或 fail-closed。p3-4 之後兩條路徑共用 `AutoPlayEngine`／`AutoPlayDecisionResolver`，Legacy 且不自動送出（`AutoPlayAvailability`）；macOS 跑不到 Legacy，未 live 驗證。

手動 MCP／HTTP `game_action(action=hora)` 的缺口（沒有 oplist snapshot 時猜 tsumo）**已修（2026-09-30）**：無快照或沒有自摸／榮和授權一律回 `notAvailable`（`GameTools.swift`），有授權才送。單測覆蓋，live 未驗證。

### 已處理：off mode 的顯示語意（2026-08-02）

`.off` 現在同時關掉顯示：`DecisionSidebar` 讀 `autoPlayMode.showRecommendation`，關閉時顯示 `RecommendationsDisabledView`（「推薦顯示已關閉」）；`WebSession.syncHighlight` 在 `.off` 時推空推薦並送 `__nakiHighlight.clear()`（`GameHighlightScript` 只剩 `clear`；推薦發布腳本由 `WebSession.recommendationScript` 組），切回 `.recommend`／`.auto` 恢復推薦通道。內建染色已於 `c0b7564` 移交插件。`setAutoPlayMode` 會立刻重推一次，不必等下一個 Bot 回應。AI 仍在背景計算（刻意：否則切回來是空白）。

發布腳本由 `WebSessionHighlightPublishTests` 測試。**畫面上真的清空／恢復未 live 驗證**——WebGL hook 沒有 screenshot regression。

### 已處理：其他 failure path 不再過早消化 snapshot

`WebPage` 路徑（p3-4 之後是 `WebSession` + `AutoPlayEngine`）三條路徑已改成「沒送出去就不消化 oplist」：

- 空推薦的副露 pass 改由 `AutoPassDispatcher` 送出，只有 `LiqiSendResult.success == true` 才 `markHandled`；失敗保留 pending、bounded retry（預設最多 5 次，間隔 0.5 秒），用完次數仍不標記，留給輪詢的下一輪。送出期間佔住 `AutoPlayEngine` 的執行位（p3-2 起是 `occupy(...)` 作用域＋`defer`，先前是裸 `currentExecutionId`），避免同一批 oplist 被送兩次過。
- 打牌字串轉換失敗、立直找不到宣言牌：只 log，不 `markHandled`。

機械驗收：`NakiTests/AutoPassDispatcherTests`（7 tests，含「先 mark 再送」的 mutation 會讓 4 個測試轉紅）。
**仍未驗證**：live 對局的副露 pass 行為、以及送出失敗時實際的重試節奏。

### P1：模型版本宣稱過度

- 已釘住 MortalSwift 0.6.0／`da7238c`：requirement `[0.6.0,0.7.0)`（`upToNextMinorVersion`，`project.pbxproj` 的 MortalSwift package reference）+ 已提交的 `Package.resolved`。版本可重現這一半已解決。
- 但 0.5.x 修的是 encoder／計算與 parity；bundled model blobs 沒換。
- 沒有大規模實戰 benchmark。

正確說法是「目前使用 MortalSwift 0.6.0（含 encoder/parity 修正與三麻 AkagiSanma 引擎）」；不能說「已換最新最強權重」。

### P1：三麻沒有專用模型（2026-10-09 已由本地 Akagi 三麻取代，本節以下為歷史記錄）

**現況（2026-10-09，D23）**：三麻改用 MortalSwift 0.6.0 的 `AkagiSanma`（Akagi v3 三麻行為克隆模型，
37×27 obs、60 動作；**default strength，模仿天鳳人類，不是 Mortal 等級**），bundled 四麻模型仍不碰三麻。
自動送出的三層 fail-closed 判準由「雲端決策」擴成「三麻引擎決策」（`sanmaCapableDecision`），
本地四麻 source 仍擋。

**三麻 live（2026-10-09，三局人機，日誌在 `.swfd/logs/s3-live-4/5/6/`）**：

| 局 | 房號 | 結果 |
|---|---|---|
| s3-live-4 | 30887 | 本地引擎建構、立直 1、和牌 1（`ActionHule`）、打牌 9；拔北 `080b` 不受理（剛摸到北），重送 75 次後被摸切 |
| s3-live-5 | 13364 | 第 2 位 41800；`decisionSource` 107/108 為 `local-akagi3p`；榮和 2、立直 1、拔北 3 成功；暗槓後嶺上摸北的拔北不受理，60 秒逾時 |
| s3-live-6 | 99869 | 第 1 名 59600；拔北 11/11 收到 `ActionBaBei`（剛摸到 5、在手 6，含嶺上與立直後），0 重送；和牌 5、立直 5 |

拔北修法（剛摸到北帶 `moqie=true`，送 `080b2801`）live 成立；三麻友人房須帶三麻細則（赤寶 2、起點 35000、
返點 40000），四麻細則會回 error 1112。依據：`docs/archive/notes/sanma-implementation-notes.md` S3-5／S3-6、`docs/archive/notes/kita-retry-implementation-notes.md`。

**仍未驗證**：被擠下線後的退避與停滯顯示（live 沒遇到）、親家局第一打偶發「受理卻無權威回音、700ms 後重送」
（三次，原因未明）、三麻雲端 3p 模型路徑、九種九牌（kyushu）、碰／槓 consumed 與赤五 copy 的逐組合對應、
iOS 實機。

以下為 2026-08-02 的舊記錄（當時推論仍建立四麻 model）：

`is3P` 只改 Naki 狀態與標籤；推論仍建立同一個 Mortal v4 四麻 model。三麻不應宣稱支援。

2026-08-02 起（MortalSwift p3-1「不做」路線的驗收項）：

- **自動送出在三麻停用**（伺服器授權的和牌例外，見下），三層 fail-closed：`AutoPlayGate`（輪詢路徑，含**繞過 resolver 的
  `.sendPass`** 那條路）、`AutoPlayDecisionResolver`（`.auto` 降級成 `.recommend`）、
  `AutoPlayEngine.runManualCycle`（手動／MCP `bot_trigger` 入口，不經閘門所以自己擋）。
- **UI 明示**（2026-08-02 當時；`BotStatusView` 與 `SanmaUnsupportedNotice` 已不存在，歷史記錄）：`SanmaUnsupportedNotice` 顯示
  「三麻不支援：內建只有四麻模型，推薦結果無效；自動打牌已停用。」
  模型標籤仍是 `Mortal (4P) ⚠️ 三麻無專用模型`。

**和牌例外（2026-09-30）**：和牌由伺服器授權、不需模型，三層都放行（`AutoPlayGate.evaluate` 的 `.forceHora`、`AutoPlayDecisionResolver.resolve` 的終局保護、`AutoPlayEngine.runManualCycle`）；其餘動作仍擋。

單元測試覆蓋三層 fail-closed 與和牌例外。**沒有 live 三麻對局驗證**（含三麻雲端事件過濾，見「未驗證」）。

### 已處理：可用動作六欄不再恆 false（2026-08-02）

`canDiscard/canRiichi/canChi/canPon/canKan/canAgari` 的唯一寫入點曾是零呼叫的
`NativeBotController.updateAvailableActions()`（`updateInternalState` 尾巴只留了
「移到 react() 後處理」的註解），所以舊的 `BotStatusView`（已刪；徽章現在由 `DecisionSidebar` 顯示）的六個徽章與 `/bot/status` 六個欄位永遠 false。

現在改為協定層 oplist 的投影（`BotAvailableActions(snapshot:)` 讀 `LiqiOperationStore.pending`）：
權威與送出端（`AutoPlayGate` / resolver / sender）一致，不會出現「徽章亮著但送不出去」。
`updateAvailableActions()` 與同樣無人讀的 `lastCandidates` 一併移除。

單元測試 10 條（`BotAvailableActionsTests`，含 controller 與 `GameStore` 兩層）。
**沒有 live `/bot/status` 複查**——需要對局中的 oplist。

### 已處理：MCP 6 個 highlight 失敗樁已移除（2026-08-02）

`highlight_tile` / `reset_tile_color` / `highlight_status` / `highlight_settings` /
`show_recommendations` / `hide_highlight` 直接移除（呼叫回 `Unknown tool`）。
它們的參數契約源自 Laya 牌物件、從未接到 `__nakiHighlight`，且有明確替代面
（`bot_status` / `game_hand` 讀推薦；內建高亮當時由 `syncGameHighlight()` 驅動，現已移交插件、該函式不存在）。
靜態註冊數 44 → 38（2026-08-02 當時；現為 40，見「已驗證」表）。**live `tools/list` 未複查**。

### 已處理：無效 UI 控制已移除

位置校準、推薦溫度、旋轉 Laya 高亮與隱藏玩家名稱四組控制都已從 UI 移除。
這些控制依賴的 `uiscript` 層（live 已確認不存在）已於 `341f1a6` 刪除，所以不可重新掛回 UI；若要恢復功能，必須另做真正的 Unity 實作。

### P1：遊戲內高亮只有活性證據

現行 `__nakiHighlight` 會攔 WebGL draw 並執行 tint，但尚未用 screenshot／視覺測試證明每次命中正確牌或按鈕。同名牌全染與 popup heuristic 是已知風險。目前工作樹另有字牌 UV 索引修正與「其餘手牌帶 alpha 調淡」變更，兩者都仍屬未提交、未做視覺回歸的 candidate。

### 已處理：2026-09-30 審查修正（單測＋build，**live 未驗證**）

| 差距 | 現況 | 位置 |
|------|------|------|
| 對局中 lobby socket 開啟觸發 `MajsoulBridge.reset()`（舊 P0） | 只在雀魂連線數由 0 變非 0 才報 connected | `WebSocketInterceptor.handleWebSocketConnected` |
| 負分 int32 解不出來 | 有號 varint 只用在 int32 欄位（scores）；超出 Int32 或型別錯 → 本局不餵 bot | `LiqiWire.decodeSignedVarint`、`MajsoulBridge.roundBlocked` |
| NOTIFY／REQUEST 按位置取 block（MajsoulMax 省略欄位即失明，issue #2） | 三種 envelope 都按欄位號取，payload 缺席視為空 | `LiqiEnvelope.swift` |
| 自動送出對三麻和牌也擋 | 伺服器授權的和牌三層放行，其餘動作仍擋 | `AutoPlayGate.evaluate` 等 |
| 副露搶先送「過」、首選未授權時亂退次選 | 寬限期 8 秒（不足 timeFixed 時夾小）；退次選只退到同批 oplist 的 discard／none | `AutoPlayEngine.swift`、`AutoPlayDecisionResolver.swift` |
| 手動 `game_action(hora)` 無 snapshot 猜 tsumo | fail-closed | `GameTools.swift` |
| `LiqiResponseStore` 一律讀 field 1 當 error | 依 method 查 error 欄位號（21 個 method） | `LiqiResponseStore.swift` |
| 用號段（≥ 60000）判斷 Naki 自送 | (連線, msgId) 登記制（D22）；JS 不含插件號段，Swift 的 match_sid 學習仍排除插件號段；已知殘留：同線 REQUEST 在途碰撞、本地結案不算已答、同線 RESPONSE 持續誤認、注入錯認領、Swift 綁定前窗口（見 `docs/archive/plan/d22-naki-identity.md` §8） | `LiqiMsgIdAllocator.isIssued`、`LiqiParser.isNakiSent`、`naki-websocket.js` 的 `isNakiSent` |
| Bot 推論失敗仍合成推薦／失敗無提示 | 不合成推薦；`GameStore.botFailure` 顯示橫幅 | `BundledCoreMLBot.swift`、`GameStore.swift` |
| Retry-After、`/js` 非 JSON 型別、MCP 參數轉型、⌘N 等崩潰點 | 已加守衛 | 見 `docs/archive/notes/code-audit-implementation-notes.md` |
| Debug server 無 Host 檢查、chunked 無界、連線可無限掛著 | Host 403、411、30 秒收齊期限 | `DebugServer.swift` |
| 測試清掉正式 App 偏好／輪替刪掉執行中 session 與錄影 | 測試用獨立 suite；test host 不輪替；有錄影的舊 session 只留 `games/` | `LogManager.pruneOldSessions` |
| 全自動續局失敗只寫 log | 經 `onFailure` 寫進 `statusMessage` | `NakiRuntime.swift` |

仍**不處理**的已知項目（附理由）見 `docs/archive/notes/code-audit-implementation-notes.md`（槓種、回音逾時重送、Debug server 認證等）。

## 正確修正順序

1. 以 oplist arrival 驅動 resolver，先處理 hora，不依賴 recommendation。
2. 讓 action execution 回傳結果；hora 只有在 send 成功，最好收到同 msgId RESPONSE／權威 action 後才 handled。
3. 對失敗保留 pending、bounded retry、sequence guard 與明確錯誤 log。
4. Legacy 共用同一 resolver／sender，或在完成前禁用 Legacy 自動模式。
5. 建立端到端 fixture：AI discard + server tsumo、空推薦 + tsumo、send failure、server reject、stale snapshot、recommend/off。
6. 固定 MortalSwift dependency，再做千局級牌力評估；不要用 package 版本代替模型強度證據。

## 未驗證

- 最新 source 在「AI 想 discard、server 有 tsumo」情境能否穩定 override 並收到 `ActionHule`（決策層已有 fixture C，live 仍缺）。
- 空 recommendation + tsumo 的 live 重現（fixture A 已覆蓋決策層）。
- server reject（送出成功但伺服器不接受）／中斷 cleanup；send failure 只有 fixture B／B' 的注入版本。
- Legacy iOS 17–25 實機完整對局。
- chi variants、赤五 combination、ankan／minkan／kakan。
- WebGL 高亮與 action popup 的視覺正確性（含 `.off` 是否真的在畫面上清空、切回是否恢復）。
- 三麻對局的 fail-closed 行為與和牌例外：2026-10-09 三局 live 已走過本地引擎、和牌與拔北送出（見 P1 三麻一節）；被擠下線的退避與停滯顯示仍無 live 樣本。
- 三麻雲端事件過濾：`CloudBot` 把 `start_kyoku`／`reach` 等非決策事件排除在 seq 之外，伺服器實際行為未驗證（無真實三麻 log）。
- **時限單位**：`timeFixed`／`timeAdd` 按毫秒處理（`AutoPlayEngine.swift`），依同訊息推定，**無 live 樣本**；寬限期與擬人延遲上限都依賴它。
- 立直宣言牌：從 riichi operation 的 `combination`（以 `|` 拆、假設單張雀魂牌字串）取可宣言牌；格式未經 live 驗證，對不上時退回舊行為（取最高機率 discard）。
- W 立直：`isLiqi || isWliqi` 皆視為立直（`MajsoulBridge.swift` parseDiscardTile），W 立直旗標與普通立直是否互斥無 live 樣本。
- 背景保活（`__nakiKeepAlive`＋`WebSession` tick 迴圈）：live 效果未驗證；短時間對照開關無差別，長時間對照結果未定。
- Debug server 新回應碼（403 Host／411／30 秒逾時）與 `execute_js` `timeout`：沒有對 live server 測。
- 導覽失敗重訂閱迴圈、插件更新確認 UI、全自動確認表單、⌘N 移除：無自動化測試，未目視。
- 移除 6 個 highlight 工具後的 live `tools/list` 數量。
- `/bot/status` 六個 canXxx 在 live 對局中的真值。
- 持紅五（mask 34–36）時能否正常打出。
- AI 相對其他模型的實戰強度。

### 全自動（`.fullAuto`）／統一匹配（2026-08-09 新增）

**已驗證（live）**：

| 項目 | 證據 |
|------|------|
| `matchGame` 已失效 | match_mode 1／2／3 各送一次，全回 error 1306（2026-10-13 再次實測；`lobby_start_match` 等三個工具已於同日移除） |
| `startUnifiedMatch` 可用 | `lobby_start_unified_match` 不帶參數 → `serverAccepted: true`，隨後 `NotifyMatchGameStart` |
| `match_sid` 攔截 | 玩家點入口 → 攔到 `"1:2"` ＋ `"WebGL_2022-0.16.257"` |
| 自送不污染 | 送 `self-pollution-probe` 後觀察表仍為 0 筆 |
| 人數回填 | `start_game(is3P=false)` → log `sid=1:2 確認為四麻` |
| 自動續局 | 11:30:27 `end_game` → 11:31:14 `✅ 已排入四麻 match_sid=1:2` → 11:31:18 `NotifyMatchGameStart` |
| 跨啟動保留 | 正常關閉等 flush 後重啟，啟動即讀到 `1:2`（`is3P: false`） |
| 大廳立刻排隊 | 按「開始」→ `[自動續局] 立刻排一場` → payload `0a03"1:2"` ＋ `1213"WebGL_2022-0.16.257"` |

**未驗證**：

- 三麻續局（全自動／統一匹配）：2026-10-09 起三麻本地引擎可用，雲端不再是前提，但三局 live 都是友人房人機，沒走過統一匹配續局。
- 連續 3 場以上的穩定性（目前最多連續 2 場）。
- 「偏好最高房」推導出來的 sid（例如銀之間 `1:5`）是否真的被伺服器接受——
  只有 `1:2` 被實際接受過，其餘 id 都是 `MatchModeTable` 推導的候選（`verified: false`）。
- 真正在**大廳**（非對局中）按「開始」成功排進去：實測那次帳號已在對局中，
  伺服器拒絕是預期行為，但「大廳成功」這條沒單獨走過。
- 段位掉出房間門檻後的行為（例如掉回初心，`MatchModeTable.pick` 回不同房間）。
- `AutoRematchEngine` 的失敗結局已經 `onFailure` 上 `statusMessage`（2026-09-30），但該訊息會被下一個連線／Bot 事件覆蓋，且**沒有 live 驗證**；`start_game` 沒來時沒有逾時機制（未做）。

## 驗證環境與副作用

- Fresh app-hosted tests 曾初始化共用 temp `LogManager`，使當時正在執行的 Naki 日誌發生一次 rotation；最舊的一份歷史 rotation 可能因此被擠掉。
- 最後以 live `/status` 加 process file descriptor 重查：目前 Naki PID 寫入的檔案已與 `/status` 回傳的 `akagi_websocket.log` 相同，active-log mismatch 已解除。
- 最後 build 使用獨立 `/tmp/naki-doc-build.*` DerivedData，結束後已清除；沒有啟動或停止 Naki。

## 完成判準

只有在下列條件同時成立後，才可對外寫「漏自摸已修復」：

- source 層兩個 P0 integration gap 已消失。（2026-08-02：source 已收斂，見上面兩節）
- resolver／integration tests 覆蓋上述正常與 failure paths。（2026-08-02：決策層已覆蓋 §15.5；重試框架本體在 p3-2 搬進 `AutoPlayEngine` 後已可單測）
- 測試帳號 live 對局重現原始 `[discard, riichi, tsumo] + AI discard` 情境。（仍未做）
- log 顯示 resolver 選 hora、送到 game-gateway、同 msgId 成功 RESPONSE，並收到 `ActionHule`。
- 測試後沒有 stale pending、重複 request、殘留 process 或非預期帳號操作。

---

## 14. 高亮、日誌與副露後推薦（2026-08-01 live 對局實測）

本節的每一條都由**執行中的 Naki** 驗出，不是讀 code 推論。

### 14.1 字牌高亮會染錯牌

`naki-core.js` 的 `tileFromST` 在字牌分支寫的是 `Math.round(u * 10) - 1`。

live 對局取樣（手牌 `E W W P C`，`count===6` 的 `_MainTex_ST`）：

| `u` | 次數 | 應為 | 原本算成 |
|-----|-----:|------|---------|
| 0 | 37 | E | null |
| 0.2 | **74** | W（兩張） | S |
| 0.4 | 37 | P | N |
| 0.6 | 37 | C | F |

數牌（`v` = 0.5/0.25/0.75）全部正確，3m 出現 74 次正好對應手上兩張。
**問題不是解不出來，是解成別張。** 推薦打 `E` 時會去染 `S`。已移除那個 `-1`。

> 探測時踩過的坑：`hlslcc_mtx4x4unity_ObjectToWorld[0]` 只回矩陣第一欄，
> 位移在 `[3]`。用 `[0]` 取位置會拿到一組看起來合理但無意義的數字。

### 14.2 牌的 shader 還有沒用到的參數

`count===606`（牌的 3D 本體，與高亮用的 `count===6` 是不同 program）：

```
_MainTex_ST  _TileTex_ST  _SplitThreshold
_ColorLight  _ColorUnlight  _Tint  _WorldSpaceLightPos0
hlslcc_mtx4x4unity_ObjectToWorld / WorldToObject / MatrixVP
```

`_ColorLight` / `_ColorUnlight` / `_SplitThreshold` 代表牌的受光面與背光面是分開的，
可做比整張染色更細緻的效果。**尚未使用。**

（先前推測 `_AlphaScale` / `_AlbedoIntensity` 也在牌上——**推測錯誤**，
那兩個屬於別的 shader program。）

### 14.3 副露彈出面板的判準換掉了

原本：「出現頻率 < 25% 的 draw 就當成按鈕」。
實測結果是**整個畫面被染色**——動畫、特效、過場 UI 全都是低頻的。

改為**基準線比對**：沒有副露機會時持續收集 draw 簽章當基準，
有機會時只染基準線裡沒出現過的。按鈕是「機會出現才有」的東西，
這個判準比頻率精確得多。實測基準線約 54 個簽章即穩定。

### 14.4 日誌分級與分檔

先前所有東西寫進同一個檔，而 LiqiParser 每解一個 protobuf 欄位就寫一行。
實測比例：

| 檔案 | 大小 |
|------|-----:|
| `naki-events.log`（對局時間軸） | 1.4 KB |
| `akagi_websocket.log`（合併，已排除 trace） | 43 KB |
| `naki-liqi.log`（解析細節） | **191 KB** |

要回答「剛剛有沒有出現過和牌機會」得靠 grep 才找得到。現在 `tail naki-events.log`
就看得完。分級為 `trace` / `info` / `event`，各類別另有完整檔案。

同時修掉一個重複：`DebugServer.log` 自己加時間戳後又透過 `onLog` 送進 `bridgeLog`
再加一次，檔案裡變成 `[ts] [Bridge] [ts] 訊息`，且同一件事出現兩行。

**2026-08-02 後續**：檔案那份修好了，但 `/logs` 那份沒有——`DebugServer` 仍保留自己的
`logBuffer`，`get_logs` 把它與 `LogManager.entries` 合併再用**字典序** `.sorted()`，
所以每條 DebugServer 訊息在 `/logs` 出現兩次。現已刪掉 `logBuffer`：`DebugServer.log()`
只寫 LogManager，`onLog` 改名 `onStatusMessage` 並只更新 UI；`/logs` 走
`LogManager.recentLogLines()`，依 `timestamp`（毫秒）排序。`liqiSender.logHandler`
兩處原本 `addLog` 與 `bridgeLog` 都寫，也收斂成一條。
單測涵蓋排序與單行；**「live `/logs` 同一事件只出現一次」未 live 複查**。

### 14.5 副露後的推薦是假的

**這是「有時候不會丟最推薦的牌」的真正原因。**

```
bot.react returned nil (no action needed)
自己碰/吃後，需要選擇打牌
updateRecommendationsFromCurrentMask: mask has 9 valid actions
Using uniform probabilities for 9 actions      ← 均勻分布
Generated 8 recommendations after meld
→ 自動檢查: discard-4m
```

MJAI 協定在自己吃／碰／槓之後不會再送事件要你打牌，`bot.react` 回 nil。
為了不讓對局卡住，程式改從 action mask 生推薦——但那是**均勻機率**，
等於「拿 mask 裡第一個合法的牌」，完全沒有經過模型。

| 情境 | 推薦來源 |
|------|---------|
| 摸牌後打牌 | Mortal 真的推論（機率有差異） |
| **吃／碰／槓之後** | **均勻分布，等於沒推論** |

**影響比 §12 的兩個 P0 更大**：P0 要撞到和牌機會才觸發，這個每次副露都會發生。
而且側欄顯示得與真推薦一模一樣，使用者看不出差別——正是 §13 要防的那類問題。

修法與驗收見 task #6。**在修好之前，副露後的推薦不應被當成 AI 判斷。**

## 15. 本輪修正（2026-08-01）

### 15.1 §14.5 副露後假推薦 — 已修

`MortalSwift 0.5.1` 加了 `inferCurrentState()`：直接用當前 state 編 observation
與 mask 跑一次推論，不需要有 MJAI 事件觸發。`NativeBotController` 的
`updateRecommendationsFromCurrentMask` 改呼叫它。

均勻分布的路徑沒有刪掉，但降級成**只有推論真的失敗才走**，而且會留下明確警告——
以前它是正常路徑且靜默，那才是問題所在。

**驗收**：event log 出現 `[Bot] 副露後推論:` 而不是 `退回均勻分布`。
需要一次真實的吃／碰。**未 live 驗證。**

### 15.2 Legacy path 接上 resolver — 已修

`LegacyWebViewModel.triggerAutoPlayNow`（p3-4 之後兩條 path 共用 `AutoPlayEngine`）以前直接送 `recommendations.first`：
沒有 oplist 合法性檢查、沒有座位檢查、沒有過期檢查、沒有 fail-closed。
也就是說「伺服器說可以自摸但 AI 想打牌」時，它會忠實把和牌牌打掉——
那正是主路徑用 resolver 擋住的情況。

現在兩條路共用 `AutoPlayDecisionResolver` + 送出前的 stale 檢查，
並補上「oplist 有和牌但模型無推薦 → 仍交給 resolver」的閘門。

剩下的差異是**重試**：主路徑 hora send 失敗會重試，Legacy 送一次就結束。
這是刻意保留的——Legacy 是舊 WKWebView，不想在沒有 live 驗證的路徑上加重試迴圈。

**未 live 驗證**：macOS deployment target 是 26，本機跑不到 Legacy。

### 15.3 隱藏玩家名稱 — 用協定層重做

舊實作靠 `uiscript.UI_DesktopInfo`，Unity 客戶端沒有這東西（§13）。
新實作在 `naki-websocket.js`：`message` listener 在 WebSocket 建構當下註冊，
一定排在遊戲自己的 handler 前面，而 `event.data` 的 ArrayBuffer 是同一份記憶體，
就地改 bytes 遊戲就會讀到改過的內容。

**等長覆寫是硬性條件。** protobuf string 前面有 varint 長度前綴，改長度就得
連動外層每一層 nested message 的長度，一路錯到底。等長則完全不碰結構，
最壞情況只是名字變成怪字串，不會讓遊戲解析爆掉。

範圍刻意收窄到 `.lq.FastTest.authGame` 的 RESPONSE（`ResAuthGame.players` /
`.robots` 的 `PlayerGameView.nickname`），因為名牌是在那裡設定的。解析中途
遇到看不懂的東西一律 return、維持原狀——fail-open 成「名字照常顯示」，
而不是 fail 成壞封包。

**已驗證（node 合成 frame）**：長度不變、關閉時 bytes 完全不動、非 authGame
的 RESPONSE 不動、垃圾 bytes 不丟例外、短名字降級成 `P1` 而非截斷成 `Pl`。

**已知限制（不是 bug，是範圍）**：
- 斷線重連走 `syncGame`／`ResEnterGame`，不在範圍內。
- 終局結算走 `NotifyGameEndResult`，不在範圍內。
- 對局中途才打開不會生效——名牌在 authGame 當下就畫好了。

**未 live 驗證**：沒有實際對局確認名牌真的變成 Player 1–4。

### 15.4 live 驗證結果（2026-08-01 17:46–17:57，人機場）

`naki-events.log` 的實際紀錄，不是推論：

| 項目 | 證據 | 結論 |
|------|------|------|
| 副露後真推論 | `17:48:58` 8 動作 → 43.1/40.4/12.4/0.1/0.0/0.0；`17:56:50` 7 動作 → 91.8/8.0/0.1/0/0/0 | ✅ 均勻分布會是 12.5%／14.3%，實測明顯非均勻 |
| 副露後送出閉環 | `17:56:50` ActionChiPengGang → 推論 → `17:56:51` `ops=[1] → discard` | ✅ |
| 自摸 | `17:53:16` `types=[8]` → hora@99.7% → `✅ 已宣告和牌` → `end_kyoku` | ✅ 三層成功都到齊（送出／宣告／權威 action） |
| 榮和 | `17:57:28` `types=[3,9]` → hora@99.6% → `✅ 已宣告和牌` | ✅ |
| 立直 | `17:52:18` `types=[1,7]` → riichi@37.2% → 送出 | ✅ |
| 暱稱改寫觸發 | `getStatus()` 回 `maskedFields: 4` | ✅ 改寫有執行；**畫面顯示未確認** |

**兩個 P0 的分支都沒有被執行。** 這不是失敗，是它們的本質——它們是 fail-safe：

- P0-1 需要「推薦為空 + oplist 有和牌」。實測兩次和牌，模型都給了 `hora@99.6%` 以上，推薦不是空的。
- P0-2 需要 hora send 失敗。兩次都是第 1 次嘗試就成功。

**所以「漏自摸已修復」仍然只能說到「正常路徑已驗證」。** CLAUDE.md 要求的那個
fixture（server `[1,7,8]` + **AI 想 discard** → resolver 覆蓋成 hora）沒有出現，
因為模型自己就選了和牌，從頭到尾沒有分歧。防守程式碼要靠正常對局驗證，本來就是
矛盾的——真要驗只能注入假 oplist，那是另一件事。

### 15.5 兩個 P0 分支的注入式驗收（2026-08-02）

上一段講的「另一件事」已經做了：`NakiTests/AutoPlayFailsafeFixtureTests`（10 tests）
用注入的 oplist ／推薦，讓兩個分支第一次真的被執行。

| fixture | 前提 | 斷言 |
|---------|------|------|
| A | 空推薦 ＋ oplist `[8]` | gate `.forceHora` → resolver hora → 送出 bytes 結尾 `12020808`、成功後才 `markHandled` |
| B | hora send 第 1 次失敗、第 2 次成功 | 重試期間 oplist 序號不變、成功後才消化、失敗原因進 log |
| B' | hora send 一路失敗 | 用完 3 次仍 `pending`，通道恢復後同一批還能送成功 |
| C | server `[1,7,8]` ＋ AI `discard@87%` | resolver 覆蓋成 hora，送出的是自摸不是打牌，log 有「決策覆蓋」 |
| D / D' | 老化 3 秒的 `[3,9]` ／ `[3]` | 有和牌就和（`12020809`）、沒有才送過（`12021801`） |
| E | 推薦由 `NativeBotController` 注入 | 模型輸出 → 決策層這一段接得起來 |

注入入口（`LiqiOperationStore.injectForTesting`、`NativeBotController.injectRecommendationsForTesting`）
都在 `#if DEBUG` 內；Release binary 用 `nm` 查為 0 個符號，Debug dylib 有 4 個。

**NakiTests 沒有 Release 版**：`ENABLE_TESTABILITY = YES` 只設在 Debug config，
`xcodebuild test -configuration Release` 會停在 `Unable to find module dependency: 'Naki'`
（`@testable import` 需要 testability）。這是既有專案設定，不是本次改動造成的；
Release 能驗的是 `xcodebuild build -configuration Release` 成功（已跑）＋ 上面的符號檢查。

**p3-2 起這些跑的是產品狀態機 `AutoPlayEngine`**：`AutoPlayFailsafePipeline` 只剩擺參數
（時間常數歸零、注入上下文），`run()` 直接呼叫 `AutoPlayEngine.runCycle()`。
先前它自己抄了一份順序，所以「延遲、去抖、執行位互斥」三件事一句都測不到；
現在去抖與執行位歸零有專項測試（`AutoPlayEngineTests`，mutation 已驗），
唯一仍不在單測範圍內的是**真實時序**（1 秒節奏、擬人延遲分布）。
CLAUDE.md 要求的 live fixture（RESPONSE → `ActionHule`）**仍未驗證**。

仍未驗證：P0-1／P0-2 的 live 重現、Legacy 路徑（macOS 跑不到）、暱稱在畫面上的實際顯示、
非推薦牌透明度的視覺結果。

## 16. Soak test 與截圖（2026-08-01）

### 16.1 `/screenshot`：為什麼是 `cacheDisplay`

`GET /screenshot` 回整個視窗的 PNG（Naki 側欄 + 遊戲畫面）。

試過三條路，兩條淘汰：

| 做法 | 淘汰原因 |
|------|---------|
| OS `screencapture` | 要「螢幕錄製」權限（實測直接 `could not create image from display`），而且視窗被遮住／在其他 Space／最小化就拍不到 |
| `cacheDisplay` + `WebPage.exported(as:.image())` 合成 | 多餘。而且 web 影像的 frame 與底圖對不齊，畫面底部出現重複的功能列；`exported` 在 macOS 回的是 **TIFF** 不是 PNG |
| **`contentView.cacheDisplay`** | ✅ macOS 26 上就抓得到 WKWebView 內容 |

合成那條是為了防「WKWebView 跨 process 渲染、`cacheDisplay` 抓不到」。那個顧慮在 macOS 26 不成立——`?mode=view` 拍到的載入畫面可證。**先驗證前提再決定架構，不要為想像中的問題預先加層。**

### 16.2 兩支測試腳本

- `scripts/soak-test.sh` — 連續跑 N 局、自動開局、逐局收集異常
- `scripts/action-shots.sh` — 輪到自己 / 出現錯誤時自動截圖

`action-shots` 截「推薦產生的當下」而不是送出之後：自動打牌會等 1.0–1.9 秒才送，那段時間正是高亮與半透明在畫面上的樣子，送出後牌已經打掉了。同時 tail events 與 bridge 兩個 log——`❌`、`時發生錯誤` 只在 bridge，`均勻分布`、`決策覆蓋` 只在 events，只看一個會漏一半。存 JPEG 而非 PNG：全解析度 PNG 一張 4 MB，一局 80 手 × 10 局 = 3 GB。

`soak-test` 用 log marker（`[消費者] start_game` / `end_game`）判斷局的邊界，不用 `/game/state` 的 `inGame`——後者對局結束後不會歸位（§16.4），拿它判斷會永遠卡在 true。

### 16.3 sendRaw 選錯 socket（已修）

```javascript
const conn = pick.length > 0 ? pick[pick.length - 1] : conns[0];
```

雀魂會同時開兩條 `/gateway`，但 `oauth2Login` 只在其中一條做過。`pick.length - 1` 照**建立順序**取最後一條，剛好選中沒登入的那條，伺服器回 error 1004。

影響範圍不只匹配——**所有 lobby 請求都會中獎**，連唯讀的 `fetchAccountInfo` 也失敗，機率取決於哪條 socket 後建立。而且它靜默：JS 回報 `success: true`（bytes 確實送出去了），要挖到 RESPONSE 的 `field1` base64 解出 1004 才看得到。

改成選「**最近收到過伺服器訊息**」的那條——伺服器只會在活著的 session 上推訊息，這是有事實根據的訊號，不是猜建立順序。平手才退回原順序。

### 16.4 `match_mode` 對照表整組是錯的

`lobby_match_modes`（已於 2026-10-13 移除，live 1306 證據）的數值來自 Laya 時代的觀察，從未以真實封包驗證。實際攔到遊戲自己送的 `.lq.Lobby.fetchCurrentMatchInfo`，銅之間畫面輪詢的是 `[2, 3, 17, 18]`：

| 入口 | 真實值 | 舊表 |
|------|-------|------|
| 銅之間 四人東 | **2** | 1 ❌ |
| 銅之間 四人南 | **3** | 2 ❌ |
| 銅之間 三人東 | 17 | 缺 |
| 銅之間 三人南 | 18 | 缺 |

整組偏移一格。送舊表的值伺服器回 1306。

已把 warning 改成明講這張表是錯的，並**移除 mode 白名單**——白名單本身就是錯的，會擋掉正確值，比不擋更糟；合法性交給伺服器判斷。其他房間的正確值尚未攔到，標明不要照用。

**一個被推翻的推論**：先前判斷「銅之間是初心專用房、雀士1 進不去」是錯的。畫面上銅之間四個入口都在且顯示線上人數。1306 是 mode 值不存在，與段位無關。

錯誤碼語意（實測歸納，非官方文件）：1004 = 送到未登入 socket，或已在對局中還想匹配；1306 = match_mode 不存在。

### 16.5 `room_quick_test` 少了最後一步（已修）

`room_quick_test`（createRoom → 3× addRoomRobot → startRoom）四步全部 `serverAccepted: true`，但 `/game/state` 顯示 `inGame: false`，看起來像失敗。

實際上 `startRoom` 讓**伺服器**真的開了局——`fetchGamingInfo` 查得到 `connect_token` 與 `game_uuid`。問題是 WebView 客戶端沒收到 `NotifyRoomGameStart`，停在大廳。

補 `bot_sync`（強制重連）後伺服器把進行中的對局推回來，客戶端才進場。已實測 `inGame: true` / 東1局 / seat 1 / 手牌 13。

**這是「三層成功」的又一個案例**：request 被接受 ≠ 遊戲真的前進。四個 `serverAccepted: true` 完全沒有保證客戶端進場。

### 16.6 掃 log 找到但**尚未修**的四個問題

1. **立直後空轉 5 秒印 ❌**（17:52 出現兩次）。立直後客戶端自己摸切，伺服器不再送 oplist，Naki 卻進重試迴圈等 50×0.1s。行為安全（fail-closed，沒亂送），但白等且 log 看起來像出事。
2. **`end_game` 時 `botNotInitialized`**。`end_kyoku` 已清掉 Bot，`end_game` 才到。無害但每局結束都走錯誤路徑。
3. **`naki-mjai.log` / `naki-system.log` 是 0 bytes**。`mjaiLog()` / `systemLog()` 各有 0 個呼叫點——建了分類卻沒遷移，`/status` 仍列出它們，等於謊報。
4. **對局結束後 `inGame` 不歸位**。`/game/state` 停在 `inGame: true` / 東0局 / seat 0。

刻意留著讓 10 局 soak 在「未修狀態」下跑，測出來的東西才乾淨。

## 17. Liqi 錯誤碼與 socket 選線（2026-08-01）

### 17.1 錯誤碼對照表（實測歸納，非官方文件）

`sendRaw` 回 `success: true` 只代表 bytes 送出去了。真正的結果藏在 RESPONSE 的
`field1` base64 裡，要解 varint 才看得到。這張表是這輪 soak test 撞出來的：

| 碼 | 意義 | 觸發情境 |
|----|------|---------|
| 1004 | 該 socket 未完成登入 | 送到沒做過 `oauth2Login` 的那條 `/gateway` |
| 1023 | 對局進行中 | 局中送 `createRoom` / `leaveRoom` |
| 1105 | 已在友人房中 | 上一局的房沒離開就再 `createRoom` |
| 1306 | `match_mode` 不存在 | 送舊對照表的值（見 §16.4） |

**這四個碼原本在 Naki 的文件裡完全沒有。** 每一個都是「請求被接受、事情沒發生」
的靜默失敗，只有解 base64 才查得出來。

### 17.2 sendRaw 選線：三次迭代才對

雀魂同時開 2–3 條 `/gateway`，只有一條完成 `oauth2Login`。送到別條一律 1004。

| 版本 | 判準 | 為什麼失敗 |
|------|------|-----------|
| 原始 | `pick[pick.length - 1]`（建立順序最後一條） | 純粹碰運氣 |
| v2 | 最近收到過伺服器訊息 | 兩條都收心跳，時間戳常常**完全相同**，平手退回順序＝沒判 |
| v3 | 遊戲自己送過 lobby 請求的那條 | `.lq.Lobby.heatbeat` 也算 lobby，兩條都中 |
| v4 | 登入 > 一般 RPC | **優先序反了**：客戶端會在多條線嘗試登入，選到已放棄的那條 |
| **v5** | **一般 lobby RPC > 登入，心跳不算** | ✅ 實測 accepted=True |

**教訓：證據強度和直覺相反。** 登入看起來是最強證據，實際上最弱——嘗試登入不代表
登入成功。持續跑 `fetchCurrentMatchInfo` 這類 RPC 才證明 session 活在那條線上。

排除 Naki 自己送的也是必要的，否則會把自己送錯的那次記成正確答案，
錯誤自我強化。（2026-09-30 起以 msgId 登記制判斷，不再看 ≥ 60000 號段。）

### 17.3 harness 自己的四個 bug（都已修）

寫測試工具時踩的坑，比被測程式還多：

1. **grep 抓錯結束標記**。`end_game` 只有 `[協調器]` 版本；`[消費者]` 那條在 handler
   拋錯時格式會變成「處理 end_game 時發生錯誤」，而 `botNotInitialized` 每局都發生
   （§16.6.2）。計數永遠 0，腳本安靜卡死 10 分鐘。
   **§16.6.2 原本被我歸類成「無害」——它直接讓測試工具失效。**

2. **跳脫 JSON 比對**。MCP 回應是「JSON 包在 JSON 字串裡」，引號變成 `\"`。
   `grep '"serverAccepted":false'` 和 `grep '"success"'` 都對不上（後者因為
   `success` 後面是反斜線不是引號）。**連踩三次**才改成「先 `tr -d '\\'` 去掉
   反斜線再比對」——逐個 pattern 處理跳脫是治標，這才是根除。

3. **腳本自己踩自己**。無條件 `bot_sync` 會拆掉剛建好的連線，下一輪 `createRoom`
   就打在沒登入的 socket 上。改成「先給客戶端 16 秒自己進場，真的沒進去才重連」。

4. **用 `tehaiCount` 判斷在不在局中**。對局剛開始時手牌是 0，會誤判成閒置去建房
   → error 1023。改用 `fetchGamingInfo` 有沒有 `connect_token`。

### 17.4 截圖時機不足以驗證高亮

`action-shots.sh` 在推薦產生時觸發，但自動打牌 1.0–1.9 秒後就送出，而 `/screenshot`
回傳 4 MB 全解析度 PNG，編碼加傳輸要 1–2 秒。**常常拍到牌已經打掉之後的畫面。**

因此先前「非推薦牌暗化沒有生效」的結論**證據不足，已收回**。可能高亮與暗化都正常，
只是拍太晚。目前只有一張（18:41:47）清楚拍到綠色高亮。

修法是給 `/screenshot` 加 `scale` 參數縮圖加速，但那要重建重啟、會中斷正在跑的 soak，
所以排在 soak 之後。

### 17.5 已確認在畫面上生效

- **綠色高亮**：九萬綠色，側欄 `#1 打 九萬 59.9%`，對得上。
- **隱藏玩家名稱**：自家名牌顯示 `Player 1`。協定層等長改寫第一次拿到視覺證據
  （先前只知道 bytes 被改了）。人機的「電腦（簡單）」沒被遮，那是客戶端本地字串
  不是伺服器 nickname，不在範圍內。

## 18. 副露自動送「過」蓋掉模型建議（2026-08-01，已修）

### 18.1 現象與根因

使用者回報「碰／過都不會自動」。實際情況比「沒反應」嚴重：**Naki 主動送出了「過」，
把模型的建議蓋掉。**

`checkAndRetriggerAutoPlay`（當時的 1 秒輪詢；p3-2 起是 `AutoPlayEngine` 的 Task 迴圈）
與推論是非同步的：

```
oplist 到達 → (~50–100ms) 推論完成 → updateUIAfterBotResponse 同步到 view model
                ↑
          輪詢跑在這中間，看到的是「上一巡清空後的空清單」
```

它把 `recommendations.isEmpty` 解讀成「Mortal 判斷不做」，於是主動送 cancel。

live 實測兩次：

| 時間 | 序列 |
|------|------|
| 20:57:10 | oplist `.704` → **`.707` 送出過** → `.791` 推論才完成 |
| 20:57:47 | oplist `.183` → `.238` 推薦 `pon@85.9%` → **`.638` 仍送出過** |

第二次直接把 85.9% 的碰蓋成過。

### 18.2 修法與取捨

加 2 秒寬限期：快照 `capturedAt` 未滿 2 秒不送「過」。

**為什麼是等待而不是「檢查推薦是否對應這批 oplist」**：後者要在推薦上帶 sequence
並貫穿 controller → view model，改動面大；而這裡的不對稱極端——伺服器思考時間
實測 300 秒，**多等 2 秒零代價，搶在推論完成前送出則不可逆**。實測延遲在 100ms
量級，2 秒有 20 倍餘裕。

自動送過這條路本身要保留：Mortal 判斷不值得吃碰時 `react` 回 nil，沒人送 cancel
的話對局會停到伺服器逾時代打。

### 18.3 同一類錯誤：沒有 oplist 也照樣重試

`triggerAutoPlayNow` 以前不管有沒有 oplist 都排進 `executeAutoPlayActionWithRetry`
（兩個符號都在 p3-2 併進 `AutoPlayEngine`），在「伺服器根本還沒授權」時空轉 50×0.1s
然後印 `❌ 放棄`（§16.6.1）。

修法：觸發前先確認 `LiqiOperationStore.shared.pending` 存在；重試上限從 50 降到 15。
觸發點已確認過 oplist，重試只需涵蓋「延遲期間 oplist 剛好換批」的短暫空窗——
等 5 秒不會讓它更可能成功，只會讓訊息晚 3.5 秒出現。訊息也從 `❌ 放棄` 改成
`⏭️ 這次不送（等下一批）`，因為那是安全機制生效，不是故障。

`forcedAction`（伺服器有和牌但模型無推薦）不受此限：那條路的前提就是 oplist 裡有和牌。

### 18.4 貫穿本輪的思路缺陷

§16、§17、§18 的多個 bug 是同一種錯誤：**把瞬時狀態當成穩定狀態**。

- 「此刻推薦是空的」→ 當成「模型決定不做」
- 「此刻 fetchGamingInfo 沒有對局」→ 當成「可以建房」（客戶端正在進場）
- 「此刻建房被拒」→ 當成「系統性失敗，該退出」（其實是競態）
- 「此刻有對局」→ 當成「該等待」（其實是客戶端沒進場，該重連）

判準應該是「這個狀態穩定了嗎」而不是「這個狀態現在成立嗎」。停滯 watchdog 是唯一
一開始就設計成「有上限的自救」而非二元判斷的機制，那個方向才對。

## 19. 參考 Akagi 後的實作（2026-08-01）

設計對照見 `docs/archive/plan/design-review-vs-akagi.md`。這一節記實作的取捨。

### 19.1 錯誤碼自動解碼

`LiqiResponseRecord` 自己解 `Error.code` 的 varint，並附已知語意表。

**取捨：未收錄的碼必須明說「未收錄，語意未知，不要猜」。** 表只有四個碼，全部由
2026-08-01 實測歸納。誘惑是照數字範圍編一個描述，但那會製造出比「不解碼」更糟的
東西——一個看起來權威的錯誤答案。測試裡明確斷言未知碼要含「未收錄」。

**為什麼值得做**：那輪為了找出這四個碼，人工 base64 → hex → varint 解了四次，
而每一次的表象都是 `sendRaw` 回 `success: true`。

### 19.2 per-session log 目錄

改成 `~/Library/Logs/Naki/<timestamp>/`，保留 8 次。（2026-09-30 起：超出的舊 session 有 `games/` 錄影就只留錄影；test host 不輪替。）

**解決的不只是整潔**：`xcodebuild test` 是 app-hosted，test host 會用同一組固定
檔名，所以「跑測試」與「App 正在跑」互斥——那輪必須先停 soak 才能跑單元測試。
另外輪替可能在對局中途發生，log 從中間斷掉；分析工具也要從共用檔案裡切範圍，
soak 的異常統計因此變成累計而非單次。

### 19.3 對局錄製：只存完整對局

`GameRecorder` 掛在 `MJAIEventStream`，`end_game` 時才寫檔。

**取捨：中途斷線的半截緩衝直接丟棄，不寫「部分錄影」。** 半局的 replay 結果無法
解讀——你不知道決策的差異是程式改動造成的還是錄影本身就斷了。留著只會讓人以為
有資料可用。

**錄的是 MJAI 事件不是原始 WS frame**：replay 的目的是重跑決策，而決策的輸入就是
這一層。原始 frame 另有 liqi log 可查，兩者用途不同。

**replay 用獨立的 Bot**，不重用正在對局的 controller——replay 會把狀態機從頭走
一遍，混進 live 對局會直接毀掉當前那局。

### 19.4 replay-check：能驗什麼要寫在檔頭

`scripts/replay-check.sh` 重跑所有錄影，用「事件序 + 動作」的 sha256 當決策指紋，
與 baseline diff。

**必須寫清楚界線**：能驗 observation encoder、resolver 規則、副露後推論、決策順序；
**不能**驗送出通道、oplist 時序、WebGL 高亮、UI——那些不在事件流裡。不寫清楚的話，
下次會有人拿 replay 綠燈當成「全部驗過了」，那正是這個工具最危險的失敗模式。

指紋不同時腳本明說：「這不一定是壞事——修 bug 本來就會改變決策，但你必須能解釋
每一個變化。無法解釋的差異就是回歸。」

### 19.5 soak 進場延遲：早送的重連是無效的

原本 `startRoom` 後 3 秒送第一次 `bot_sync`，實測**永遠無效**（連續兩局），要等
90 秒逾時後第二次才成功，每局固定浪費約 2 分鐘。

改成先給 8 秒讓伺服器把局準備好再重連，沒進去就每 20 秒再試，最多 3 輪。

**教訓**：重試的間隔要對應「被等待的事情需要多久」，不是「我想多快知道結果」。
3 秒那次不是運氣不好，是機制上不可能成功。

### 19.6 專案結構的坑

`Naki.xcodeproj` 的 `membershipExceptions` 在這個專案是**包含清單**，不是排除清單。
新增的 Swift 檔不手動加進去就不會被編譯，而錯誤訊息是 `cannot find 'X' in scope`,
看起來像 import 問題。`GameRecorder.swift` 與 `ReplayTools.swift` 都踩到。

MCP 工具要 `import MCPKit`（型別在獨立 module，不在 Naki target）。

## 20. 雲端推論 overlay（2026-08-04）

Akagi `/v3/react` 雲端推論接入完成。設計與偏差說明見
`docs/archive/plan/cloud-inference-plan.md`（實作狀態表）與 `docs/archive/plan/cloud-inference-decisions.md`
（D1–D10 保守決策）。本節只記**驗證差距與完成判準**。

### 20.0 2026-08-05 修訂：protocol 版取代 overlay 版

使用者決策推翻 D1：抽出 `MahjongBot` protocol（`BundledCoreMLBot`／
`CloudBot`／`MortalActionMapper`），雲端重建在抽象上；並修掉 overlay 版的
重連重放缺陷（歷史決策不再重打 API）。詳見 decisions D11／D12。

### 20.1 已驗證

- macOS Debug／Release build 通過；NakiTests 全迴歸 470 tests 通過
  （含 28 元件測試＋10 CloudBot 整合測試＋指紋回歸）。
- **replay 決策指紋與改動前舊 Release binary 完全一致**：
  `ReplayFingerprintTests` 重放 `20260803-020304` 實錄（230 事件、32 決策），
  指紋 `6d31018603457caf` 與 baseline 吻合——protocol 抽象沒有改變任何決策。
  另一局 fixture（58 決策）已被 log 輪替清掉、無法重放（D12；跑一次測試＝
  一次啟動，會吃保留 8 次的額度）。
- CloudBot 的閘門／覆蓋／fallback／斷路器／立直兩段／重放抑制全路徑有
  mock HTTP 整合測試。
- **真 server live 驗證通過（2026-08-05 晚間，真 key＋官方伺服器）**：
  live 對局中連續多手「☁️ 雲端決策生效（cloud:4p-akg-v8）」、
  `/bot/status` 的 `decisionSource`/`cloudHost` 如實回報；副露窗口的 pass
  以真實列呈現（none 59.1% vs chi_0 40.9%，#190 語意正確）；重連重放抑制
  實際觸發（379／538 個歷史事件未重問伺服器）；log 中 key 只出現後四碼。
  判準 (a)(b) 達成；(c) 拔網 fallback 未主動測（斷路器已有整合測試覆蓋）。

### 20.2 未驗證

1. **立直兩段式 live 時序**：雲端回裸 reach → 第二段解出捨牌 → executor 以
   該捨牌宣言（`ReqSelfOperation type=7` 帶正確 tile）。2s×2 是否擠進雀魂
   回合計時器無實測數據。
2. ~~**iOS target 編譯**：本機無 iOS 26 SDK~~ **2026-08-07 推翻**：`xcodebuild -showsdks`
   有 iOS SDK 26.0 + Simulator SDK 26.0，`Naki-M` Debug/Release 都 `BUILD SUCCEEDED`。
   `Naki-M.xcscheme` 已補進 `xcshareddata`（先前只靠 Xcode autocreate，clean clone
   不一定有），`release.sh` 也加了 iOS 編譯步驟。
3. **三麻雲端**：`model_3p` 路徑只有單測（補位到 4 家），無 live 對局（2026-10-09 的三局 live 走本地引擎，雲端未啟用）。

### 20.3 live 事故記錄（2026-08-05 深夜，兩起，皆已修待驗）

1. **三麻幻覺窗口＋丟單**：本地 4p 模型在三麻幻覺吃窗口→null reaction ×3；
   一次拔北在脫節時序下被伺服器靜默丟單（22 秒逾時代打、watchdog 自救）。
   對策＝D15 三麻雲端-only 重構（本地不啟動、oplist 驅動決策點）；2026-10-09 D23 改為本地 Akagi 三麻。
   拔北自動打另有 5 次 live 成功（鏈路本身已驗）；剛摸到北的拔北缺 `moqie` 這個根因已在 2026-10-09 修並 live 驗證（房 99869，11/11）。
2. **重連 seat 歸零 → 全局 422**：`MajsoulBridge.reset()` 歸零 seat 且無法
   恢復（syncGame 無 seatList）→ parseNewRound 手牌放錯座位 → 雲端 422
   拒收、本地退化成摸切。**先於雲端接入的既有 bug**，雲端 422 使其可見。
   對策＝D16 reset 保留 seat/is3P。

兩起皆由 cloud-watch／Monitor 自動偵測（非使用者回報）。修正已寫入、
**尚未 build**（使用者對局中）；下次啟動後需 422 不再現＋三麻一局
（含拔北）復驗。

雲端推論（四麻）已可宣稱可用；立直兩段式在 live 遇到前不得宣稱該路徑已驗。
