# Naki 現行架構

本文建立於 2026-08-01。牌局生命週期、推論與自動動作更新於 2026-12-27。

**範圍**：只描述目前 `command/` 與 Xcode project 的活路徑。Unity／Liqi／AI 的證據與限制集中在 [majsoul-unity-protocol.md](majsoul-unity-protocol.md)。

## 系統圖

```text
Majsoul Unity WebGL
  │
  ├─ WebSocket frames ───────────────┐
  │                                  ▼
  └─ WebGL draw calls          WebSocketInterceptor
          │                          │
          ▼                          ▼
  __nakiHighlight              LiqiParser
                                     │
                                     ▼
                              MajsoulBridge
                                     │ MJAI events + oplist
                    ┌────────────────┴────────────────┐
                    ▼                                 ▼
             MJAIEventStream                  LiqiOperationStore
                    │                                 │
                    ▼                                 │
          NativeBotController                        │
          MortalSwift / Core ML                      │
                    │ recommendations                 │
                    └────────────────┬────────────────┘
                                     ▼
                         AutoPlayDecisionResolver
                                     │
                                     ▼
                          LiqiActionSender → sendRaw

Swift 狀態同時提供給 SwiftUI、Debug HTTP 與 MCP。
```

## Targets 與平台分流

| Target | Deployment | Entry point | Web path |
|--------|------------|-------------|----------|
| `Naki` | macOS 26.0 | `Naki/App/NakiApp.swift` | `WebPageBackend`／WebPage |
| `Naki-M` | iOS 17.0 | `Naki-M/Naki_MApp.swift` | iOS 26+ WebPage；17–25 Legacy WKWebView |

`command/` 是 file-system-synchronized shared group，兩個 app target 共用 Swift 與 JavaScript 資源。

p3-4 之後不再有 `WebViewModelProtocol`：平台差異全部收在 `WebSessionBackend` 的兩份實作（WebPage vs WKWebView），而它們只負責「怎麼跑 JS、怎麼載入／重連、交出哪個 View」。決策層、bot、event stream、autoplay engine、MCP 與狀態兩條 path 完全共用。Legacy 仍然不自動送出（`supportsAutoPlay == false` → 模式收斂掉 `.auto`），因為 macOS deployment target 是 26，這條路在本機跑不到、沒有 live 驗證。

## 啟動順序

Scene（`NakiApp` / `Naki_MApp`）持有一份 `NakiRuntime`，並以 `.environment(\.naki, runtime.environment)` **顯式注入**（`@Entry` 的預設值只給 Preview）。`NakiRuntime` 先以屬性初始化建好 `GameStore`、`SettingsStore`、`PluginStore`、`UIState`，然後 `NakiRuntime.init()` 依序做：

1. 建立 `NakiWebCoordinator`（它擁有 `NativeBotController`、`MJAIEventStream`、`WebSocketMessageHandler`，並直接寫 `GameStore`），並注入雲端推論設定來源 `cloudConfigProvider`。
2. 建立 `WebSession`：組 `WKUserContentController`（註冊 `websocketBridge` + 注入 3 個 bundled JS modules：`naki-core.js` → `naki-websocket.js` → `naki-plugins.js`），然後由**全專案唯一的 `#available`** 挑 backend（`WebPageBackend` 或 `LegacyWebBackend`）。
3. 互相接線：`coordinator.observer = runtime`、`session.lifecycle = coordinator`、`settings.adoptAutoPlaySupport(session.supportsAutoPlay)`。
4. 掃描插件：`PluginRegistry.scan()` 只讀檔、不執行插件程式碼；`session.setPluginInjection(...)` 設定第二個 `WKUserScript`（沒有啟用插件就只有 bundled）。
5. 設定 `LiqiActionSender` 的 JS send handler（走 `WebSession.callJavaScript`）。
6. `adoptStoredAutoPlayMode()`：`AutoPlayModeStore.load()` 讀回上次選的模式（舊 key 的一次性遷移在 `load()` 內），經 `AutoPlayAvailability.commit` 收斂並寫回存檔。
7. 啟動 `AutoPlayEngine` 與 `AutoRematchEngine`（單一 Task 迴圈；兩條 path 都啟動，Legacy 由模式閘門擋住）。test host 不啟動。
8. 組 `NakiActions`（View 層可用的副作用全集）。
9. 啟動 loopback Debug／MCP server（預設 port 8765）。test host 不啟動。

頁面本身在 `WebSession.makeView()` 的 `.task` 裡才首次載入（與遷移前主路徑的 `NakiWebView.task` 同一個時機）；之後觀察頁面導覽與遊戲事件由 `WebSession.lifecycle` 回呼 coordinator。

## 接收與狀態

### WebSocket → MJAI

```text
naki-websocket.js
  → websocketBridge → WebSocketMessageHandler
  → MajsoulBridge.parse → LiqiParser → MJAI dictionary event
  → SerialEventIntake → NakiWebCoordinator
  → MJAIEventStream → NativeBotController.react
```

正常 `.lq.ActionPrototype` payload 需 XOR decode；sync restore actions 不再 decode。`docs/protocol/liqi.json` 是欄位 schema，不得以舊碼或記憶猜 field number。

`MajsoulBridge` 另外把 action 上的 `OptionalOperationList` 記錄到 `LiqiOperationStore`。這份 snapshot 是合法動作、seat、staleness 與 send channel 的資料來源。

同一頁的連線狀態與 MJAI 事件依序進入 `SerialEventIntake`。導覽開始會置換入口，撤銷舊回呼、取消歷史消費者並清除對局。跨 `await` 的推論必須通過取消、Bot 世代及操作序號檢查，才會更新畫面或叫醒自動操作。單純斷線保留歷史，重連時重建 Bot。新 Bot 建好即一次發布座位、人數、局面及推薦，等開局事件處理完才算進入牌局。重播事件即使讓本地引擎拋錯也會扣除該筆雲端抑制額度。

### UI state

`NativeBotController` 維護手牌、摸牌、局況與推薦；`NakiWebCoordinator.process` 在每個事件之後呼叫 `GameStore.apply(controller:showRecommendation:)`（牌局資料唯一的寫入點）把 snapshot 寫進 `GameStore`（`@Observable @MainActor`）。SwiftUI、`bot_status` 與 `game_state` 讀的是**同一個** `GameStore` 物件，不是向雀魂重新查詢完整局面。

p3-1 之前這裡有兩份鏡像（ViewModel 的 9 個屬性給 SwiftUI、`GameStateManager` 給 MCP），寫入內容還會分歧（`botStatus.isActive` 一邊抄 `controller.botState`、一邊硬寫 `true`；`deleteNativeBot()` 只重置其中一份的 `gameState`）。現在只剩 `GameStore` 與 `LiqiOperationStore`（oplist 權威）兩份狀態。

## Game lifecycle

```text
authGame response
  → start_game
  → event stream 開新局
  → 刪除舊 Bot
  → 建立新 Bot（`NativeBotController.createBot`）

ActionNewRound   → start_kyoku → tsumo（自家莊為實牌，否則為莊家未知牌）
ActionDealTile   → tsumo
ActionDiscardTile / ChiPengGang / ... → 對應 MJAI events
ActionHule / ActionNoTile / ActionLiuJu → end_kyoku
NotifyGameEndResult                   → end_game → 清 Bot 與 UI state
```

`authGame` 依帳號在三或四人座位表中的唯一位置綁定自家。授權失敗或已終局，停止接收該場操作。斷線時保留座位以及局首解析失敗的封鎖狀態，整頁重載時清除身分。局首和重連快照會重設前一局的捨牌者、碰牌、立直待受理、寶牌和操作表。還原有局首時採用還原動作，缺局首才讀快照。同步歷史不計入本次送牌回音。

`authGame` 回覆依連線和訊息編號找回請求。只有對局識別碼非空，且帳號、座位和人數都相符才保留同場歷史。斷線恢復時若已重啟消費者，同場認證回覆不會重播第二次。整頁重載與終局都清除識別碼。

收到新局首或重連還原時，`MJAIEventStream` 同時截短記憶體和錄影，捨棄末尾未結束的一局。局數和本場改變也適用，已結束的各局及合法重複牌都會保留。明示終局時同樣移除殘段。`GameRecorder` 用時間戳和 UUID 命名，全部事件成功序列化才原子寫入。錄影移除操作序號及同場重連旗標，保留本機還原需要的欄位。

只有快照時，手牌和已公開副露分開還原。四麻在 `YonmaPosition` 補入副露、河牌、立直、振聽與牌山資訊，更新向聽與待牌。三麻先把消耗牌放回引擎專用的手牌副本，再依序套用副露。套件沒有提供直接寫入剩餘牌數和輪次的介面，由 `AkagiSanmaBot` 記錄並套用限制。各家河牌無法確定全桌最後一次捨牌，因此第一筆新捨牌前不把重建順序當成模型看到的最後一打。使用者手牌直接採快照實值。

快照重建時，無論有沒有副露，這一局都不向雲端提交不完整牌序。還原事件不觸發新決策。下一個完整局首才會重開雲端視窗。

## 推論

`NativeBotController.createBot` 依桌型建立本地引擎。正式路徑用 `CloudBot` 包裝，離線重播沒有雲端設定來源，會剝除錄影中的舊操作序號。

- 四麻用 `BundledCoreMLBot` 和 `YonmaInference`。後者是獨立 actor，依序套用 MortalSwift 的 `PlayerState`、`ObsEncoder`、既有 Core ML 模型與 `ActionDecoder`。吃碰後從當前局面推捨牌。自家槓等嶺上摸牌，他家加槓檢查聽牌與振聽並更新原碰。需要宣言牌時，在同一個同步區段暫設旗標並取觀測，離開前還原，再對觀測推論。多個暗槓或加槓候選用 `atKanSelect` 再選牌種。 只有國士無雙能進入搶暗槓判定，仍要核對聽牌與振聽。可吃碰時，還要確認吃碰後有合法捨牌。牌山摸盡後不再提供吃碰槓，總槓數已達四時不再提供槓。
- 三麻用 `AkagiSanmaBot` 和套件中的 AkagiSanma。舊序號事件仍進入局面，不能借用新的操作授權。即時協調器在三麻與四麻都要求當批操作序號才能發布推薦，離線重播則在獨立控制器移除錄影所帶的歷史序號。搶槓和搶北的和牌對象取觸發事件的玩家。本地三麻載入失敗時才退到純雲端。
- 雲端只在當前自家操作表確實授權的決策點詢問。混合模式還要求本地有非空、非強制的推薦。歷史重播、終局、超過 512 筆的事件視窗不送。立直宣言與選擇宣言牌算一次決策，兩段都成功才清掉連續失敗次數。第二段與重試前後重新核對設定、有效序號和世代。只有操作可取消且第一候選為 `none` 時，才將明確的 `reaction: null` 解讀成過。HTTP 422 只記事件數和最近 12 筆事件種類。通知按代碼每場去重，忽略自由文字。

Xcode 允許 MortalSwift `[0.6.0,0.7.0)`，`Package.resolved` 固定 `0.6.0` 的 `da7238c`。四麻模型仍使用 1012 × 34 觀測和 46 個動作，沒有更換權重。

## 自動打牌主路徑

```text
AutoPlayEngine（單一 Task 迴圈，@MainActor）
  → AutoPlayGate                     觸發閘門（模式／三麻／oplist／寬限期／回合）
      .forceHora / .sendPass / .proceed
  → delay（Task.sleep，ActionDelayModel 抽樣）＋去抖
  → stale snapshot check             閘門看到的那一份 snapshot 一路往下傳
  → AutoPlayDecisionResolver
      - mode gate
      - server hora override
      - action-in-oplist
      - seat check
  → AutoPlayActionExecutor
  → LiqiActionSender
  → Swift encode request
  → __nakiWebSocket.sendRaw(base64)
  → correct gateway
```

p3-2 之前這整條散在 `WebViewModel`（p3-4 已刪除），混用 `Timer.scheduledTimer`、`DispatchQueue.main.asyncAfter`、`Task { @MainActor }` 與深度 15 的 async 遞迴；執行位是一個裸 `UUID?`，「每條 return 都要記得歸零」只寫在註解裡（殘留＝輪詢永久停用）。現在輪詢／延遲／重試都是同一個迴圈裡的 `Task.sleep`，執行位是 enum 且只能經 `occupy(...)` 進出。

純 resolver 規則已測；整合的兩個 P0（空推薦時不進 resolver、hora send failure 被 mark handled）source 已收斂並有注入式 fixture，**live 仍未驗證**。完整判準見 canonical 文件的「自動打牌決策」。

p3-4 之後 Legacy path 走同一個引擎，只是模式永遠不是 `.auto`，所以閘門第一關就 skip。

切換模式或局次會撤銷舊動作、去抖和退避。`LiqiOperationStore` 在換批、清空或處理成功後取消該批計時器。手動觸發可替換尚未執行的等待，同批推薦刷新保留已排定的時間。新增延遲的預算會從 `timeFixed + timeAdd` 扣除自操作表抵達至今的耗時。

手動操作、自動出牌和過都經由 `beginAttempt` 取得這一批唯一的送出資格，再由 `finishAttempt` 核對批次及本次識別碼。舊回覆不能消耗新批次。逾時過每次嘗試都核對座位、模式、序號、三麻能力及是否已有當批推薦。和牌授權優先。自家摸牌只有可選暗槓或拔北時，放棄走 `inputOperation` 的取消。吃碰槓推薦、執行與插件高亮共用 `meldChoice`，核對紅五及張數，拒絕有歧義的候選。

局間確認由 `ConfirmPhase` 管理。局末建立一份待確認資料，重複局末不能重置受理時點或預算。從第一次允許自動確認起計時，至少完成一次嘗試後才檢查停滯。暫停時清掉告警時鐘，保留受理時點和已用額度。持續啟用時，受理不會重設告警時間，預設第 6 秒起可告警。初送和最多 3 批重送涵蓋未受理與受理後停滯兩種情形，每批內的嘗試上限由 `AutoConfirmDispatcher` 控制。用盡轉為 `abandoned`，沒有操作表也能告警。第一次嘗試就遇到離線會保留預算。先有失敗再斷線，該批仍計入。權威新局和終局會清除待確認資料。若新局首因資料無效被擋，`SerialEventIntake` 依事件順序取消舊確認，不產生假的局首。導覽及新對局取消待續場工作，續場讀取段位和探測大廳後會再核對設定。

配桌紀錄按排隊請求和大廳連線配對。取消配桌、改為加入或建立友人房、連線結束、同場重認證都會清除相關等待。依表推導的候選要有既有群組可對照、配桌已受理且實際開局人數相符，才會記為已確認。與已知模式人數衝突的紀錄不拿來續局。

## 送出與回應

`LiqiRequestBuilder` 建 payload，`LiqiEncoder` 建 request envelope 與 msgId，`LiqiActionSender` 選 request spec。JavaScript `sendRaw` 只負責把 bytes 送到正確 OPEN socket。

成功分三層：

1. JS／WebSocket 接受 bytes。
2. 伺服器回覆符合當次請求的 `msgId` 與方法，且沒有非零或無法解析的錯誤。
3. 伺服器廣播本人的對應動作。`SelfActionEchoTracker` 核對送出後第一個本人動作或局末的種類、可辨識牌張與組合。歷史重播不計入，換局及重設會切斷等待。

需要可靠驗收的動作不可把第 1 層當第 3 層。

## 遊戲內高亮

`WebSession.syncHighlight()` 向 `window.__nakiRecommendations` 發布推薦與手牌。關閉模式送空推薦並清除畫面。只有插件這次確實更新了渲染器目標，`GameStore.highlightedTiles` 才會記下有效目標牌，排除調暗的背景。單一目標另可讀 `highlightedTile`。切換模式、熱載入插件或新一輪發布後，舊回覆失效。

`naki-core.js` 從 WebGL 的 `_MainTex_ST` UV 辨識牌，在單次繪製前暫改 `_Tint` 或 `_Color`，繪製後還原。

這條路徑不依賴 Laya 或螢幕座標。它目前只有 hook 活性證據，沒有視覺正確性測試；同名牌全染與 popup heuristic 是已知限制。

## Debug HTTP／MCP

`DebugServer` 以 Network.framework 只綁 loopback。HTTP 與 MCP 預設共用 8765，埠已占用時會依序重試，最多嘗試十個且不超過 65535。停止時先撤銷舊 listener 的資格，再取消監聽。舊回呼不能覆寫新狀態或另開 listener。

唯讀診斷優先順序：

1. `/status`
2. `/bot/status`
3. `/game/state`、`/game/hand`、`/game/ops`
4. `/logs`
5. 必要時才用 `/js` 做 read-only Unity／WebSocket／WebGL probe

`/js` 的 code 是 function body，要取得值必須顯式 `return`。遊戲動作、強制重連、建房、匹配與外觀變更都不是唯讀操作，只能在測試帳號與明確授權下執行。

MCP registry 的靜態註冊是 40 個工具（2026-10-13 計數，當日移除三個過時匹配工具前為 43；2026-08-01 live 為 42，2026-08-02 移除 6 個高亮失敗樁後曾為 38）。live 數字請以 `tools/list` 或 `get_status.tools_count` 為準；工具表見 [mcp-server-guide.md](mcp-server-guide.md)。

## 測試分層

| 層 | 可證明 | 不能證明 |
|----|--------|----------|
| MortalSwift parity tests | 固定 fixtures 的 observation／mask 與 libriichi 一致 | 全狀態正確、牌力更強 |
| Naki unit tests | resolver、encoder、request builder 等純邏輯 | WebSession wiring、browser、server 接受 |
| live Debug／log | 實際 WS、request／response、權威 action | 未出現過的 failure path |
| screenshot／人工對局 | 視覺命中與完整體驗 | 大樣本牌力 |

本次測試基準、命令與結果見 [2026-12-27 工作紀錄](archive/notes/state-fixes-implementation-notes.md)。仍需 live 補測自摸 override、send failure、Legacy、chi variants、槓與高亮視覺正確性。

## 主要程式位置

| 責任 | 檔案 |
|------|------|
| App 組裝點 | `command/App/NakiRuntime.swift` |
| View 環境 | `command/App/NakiEnvironment.swift`、`command/App/SettingsStore.swift` |
| 頁面 service | `command/Services/Web/WebSession.swift` |
| 平台分歧（唯一） | `command/Services/Web/WebSessionBackends.swift` |
| 牌局狀態單一來源 | `command/ViewModels/GameStore.swift` |
| Web coordinator | `command/Services/Bridge/NakiWebCoordinator.swift` |
| WS injection | `command/Services/Bridge/WebSocketInterceptor.swift` |
| Liqi parsing | `command/Services/Bridge/LiqiParser.swift` |
| Liqi → MJAI | `command/Services/Bridge/MajsoulBridge.swift` |
| oplist | `command/Services/Bridge/LiqiOperationStore.swift` |
| sender | `command/Services/Bridge/LiqiActionSender.swift` |
| decision | `command/Services/Bot/AutoPlayDecisionResolver.swift` |
| 自動打牌狀態機 | `command/Services/Bot/AutoPlayEngine.swift` |
| AI controller | `command/Services/Bot/NativeBotController.swift` |
| 四麻局面與推論 | `command/Services/Bot/YonmaInference.swift`、`command/Services/Bot/BundledCoreMLBot.swift` |
| Unity highlighter | `command/Resources/JavaScript/naki-core.js` |
| WS sendRaw | `command/Resources/JavaScript/naki-websocket.js` |
| Debug／MCP | `command/Services/Debug/`、`command/Services/MCP/` |
