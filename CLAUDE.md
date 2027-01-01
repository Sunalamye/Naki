# CLAUDE.md

Naki（鳴き）是原生 macOS／iOS 雀魂 AI 助手。Swift 解析 Liqi、MortalSwift 與 MiaiCoreML 在本機推論，SwiftUI 顯示推薦；自動模式會在使用者自己的測試帳號送出遊戲動作。

## 不可違反的邊界

- 只操作使用者自己的測試帳號；不可使用主帳號。
- 不得提交 session token、credential、account id 或完整敏感 log。
- 修改 WebSocket bridge、自動打牌或任何會送 Liqi request 的行為前先確認。
- 動作、匹配、建房、強制重連與帳號外觀變更都不是唯讀查詢。
- destructive operation 要先做 preflight、備份／rollback、非零失敗與 cleanup。

## 查詢 Naki 的規則

所有「目前 Naki 是什麼狀態」的回答，先以正在執行的 Naki loopback API 查證，再用 source／test 解釋；不能拿舊文件自證。

唯讀順序：

```bash
curl http://127.0.0.1:8765/status
curl http://127.0.0.1:8765/bot/status
curl http://127.0.0.1:8765/game/state
curl http://127.0.0.1:8765/game/hand
curl http://127.0.0.1:8765/game/ops
```

需要頁面能力 probe 才用 `/js`，且 code 是 function body，必須寫 `return`：

```bash
curl -X POST http://127.0.0.1:8765/js \
  -d 'return JSON.stringify({canvas:!!document.getElementById("unity-canvas"),laya:typeof window.Laya})'
```

`/game/*`／`/bot/*` 回傳的是 Naki 從 WebSocket 累積的 Swift state，不是 server 即時完整 snapshot。沒有 live App 或沒有對局時要明確標「未做 runtime 驗證」。

<IMPORTANT>
所有 Naki MCP 操作使用 `.claude/skills/naki-mcp-proxy/SKILL.md`；工具數一律先 `tools/list` 或 `get_status.toolsCount` 現查（程式端唯一來源是 `MCPToolRegistry.registerBuiltInTools()`，回報欄位直接數 registry，文件不再寫死數字），不要依記憶呼叫舊 Laya 工具。Debug HTTP endpoint 清單查 `GET /`（由路由表產生）。
</IMPORTANT>

## 專案基準

| Property | Current value |
|----------|---------------|
| App version | 2.22.1（`MARKETING_VERSION`；MCP `serverInfo.version`／`get_status.appVersion`／Debug 首頁都讀 `NakiAppVersion` 這一份） |
| macOS target | 26.0 |
| iOS target | 17.0 |
| Swift | 5.0 project setting |
| Web client | Unity WebGL `chs_t-WebGL-release-4.0.45(45)`（2026-08-01 live） |
| 內建 AI package | MortalSwift 0.6.0／`da7238c…`（含 AkagiSanma 三麻引擎；由已提交的 `Package.resolved` 釘住） |
| 按需下載 AI package | MiaiCoreML 0.2.1／`c79a9b8…`。三麻 3p，四麻 4p、4p-H，各一份 FP32。清單與權重由獨立專案分發 |
| 預設模式 | **新安裝預設 `.auto`（自動送出）**（`AutoPlayModeStore.defaultMode`；2026-10-12 用戶裁決 U3 維持現狀）。Legacy path 不支援自動送出，會收斂成 `.recommend` |
| Debug／MCP | loopback port 8765，same process／same port |
| 設定介面 | macOS 是 `Settings` scene 的獨立設定視窗（主視窗工具列的齒輪 `SettingsLink`），四個分頁：一般／連線／AI／開發者；iOS 是單頁捲動的四段，「開發者」預設折疊。分頁歸屬只在 `AdvancedSettingsSheet` 的 `SettingsTab`／`page(_:)` 定義；`/debug/ui` 的 `showAdvancedSettings` 在 macOS 回報設定視窗實際可見，`/screenshot?window=settings` 截設定視窗（背景透明、深色模式文字為白色，檢視時疊深色底） |
| MCP 協定 | 雙版本並存：帶 `_meta.io.modelcontextprotocol/protocolVersion` 走 2026-07-28（stateless、`server/discover`、`resultType`），`initialize` handshake 服務 2025-03-26～2025-11-25 |

Xcode dependency requirement 是 MortalSwift `[0.6.0,0.7.0)`（`upToNextMinorVersion`、`minimumVersion = 0.6.0`，`project.pbxproj` 的 `XCRemoteSwiftPackageReference "MortalSwift"` 段）。三麻使用 `AkagiSanma`，四麻由 `YonmaInference` 使用同版公開的局面、編碼器與解碼器。範圍下界只是保護，真正決定 revision 的是 `Package.resolved`（`Naki.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`）：它已從 `.gitignore` 移出並提交，clean clone 會拿到同一個 `da7238c`。**改 requirement 或跑 `-resolvePackageDependencies` 之後，要把重寫的 `Package.resolved` 一起 commit**，否則 lockfile 又會跟 requirement 漂開。

## Build／test

```bash
open Naki.xcodeproj
xcodebuild build -project Naki.xcodeproj -scheme Naki
xcodebuild test -project Naki.xcodeproj -scheme Naki -only-testing:NakiTests
```

開始前先看 `git status`、Xcode／package resolution 與現有 Naki process。

log 每次啟動寫進 `~/Library/Logs/Naki/<timestamp>/`（`all.log`、`events.log`、六個分類）。只保留最近 8 次的完整目錄；更舊的 session 若有 `games/` 錄影就只留 `games/`，否則整個刪除；test host（有 `XCTestConfigurationFilePath`）不輪替（`LogManager.init` 的 `XCTestConfigurationFilePath` 判斷、`LogManager.pruneOldSessions`）。仍建議不要在 live 對局期間跑 tests——test host 會另外啟一個 App instance。

記憶體 log 只有 `LogManager` 一份：`DebugServer.log()` 寫進去，`GET /logs`／`get_logs` 從 `LogManager.recentLogLines()` 讀（依 `timestamp` 排序）。`DebugServer.onStatusMessage` 只更新 UI 狀態列，不是第二條 log 通道——在那裡再呼叫一次 `bridgeLog` 就會恢復成每條訊息出現兩次。

## 現行架構

```text
Majsoul Unity WebGL
  → naki-websocket.js
  → websocketBridge
  → LiqiParser
  → MajsoulBridge
  → MJAIEventStream
  → NativeBotController / MortalSwift / MiaiCoreML / Core ML
  → recommendations

OptionalOperationList
  → LiqiOperationStore
  → AutoPlayDecisionResolver
  → LiqiActionSender
  → __nakiWebSocket.sendRaw
```

主要檔案：

| 責任 | 檔案 |
|------|------|
| App 組裝點 | `command/App/NakiRuntime.swift`（唯一一份接線；Scene 顯式注入） |
| View 環境 | `command/App/NakiEnvironment.swift`（`@Entry var naki`：store／settings／actions／pluginStore／ui，加三個 service 狀態的唯讀 ref（log、JS 注入、封包解析失敗）；預設值僅供 Preview） |
| 使用者設定 | `command/App/SettingsStore.swift` |
| 頁面 service | `command/Services/Web/WebSession.swift`（載入／JS／導覽／高亮；`callJavaScript` 一律函式體語意） |
| 平台分歧 | `command/Services/Web/WebSessionBackends.swift`（WebPage vs WKWebView，唯一 `#available` 在 `WebSession.init`） |
| 雀魂連線 | `command/Services/Web/MajsoulRequestBuilder.swift`（自訂 UA／額外 header；header 只作用於主文件請求，UA 才含 WebSocket 握手；保留名稱被擋）＋ `Views/MajsoulConnectionSettingsBox.swift` |
| 牌局狀態單一來源 | `command/ViewModels/GameStore.swift`（SwiftUI 與 MCP 讀同一份；除牌局外也放更新提示、Debug server 狀態、載頁失敗） |
| coordinator | `command/Services/Bridge/NakiWebCoordinator.swift`（兩條 path 共用；持有 bot、直接寫 GameStore） |
| WS injection | `command/Services/Bridge/WebSocketInterceptor.swift` |
| parser／bridge | `command/Services/Bridge/LiqiParser.swift`、`MajsoulBridge.swift` |
| oplist／sender | `command/Services/Bridge/LiqiOperationStore.swift`、`LiqiActionSender.swift` |
| decision | `command/Services/Bot/AutoPlayDecisionResolver.swift` |
| 自動打牌狀態機 | `command/Services/Bot/AutoPlayEngine.swift`（單一 Task 迴圈：輪詢＋延遲＋重試都用 `Task.sleep`；執行狀態是 enum，進出只有 `occupy(...)` 一個作用域） |
| 對局結束後自動排下一場 | `command/Services/Bot/AutoRematchEngine.swift`（只有 `.fullAuto` 會動；`end_game` 或大廳按「開始」觸發） |
| match_sid 觀察／持久化 | `command/Services/Bridge/ObservedMatchSids.swift`（只學**遊戲自己送的**：(連線, msgId) 不在 `LiqiMsgIdAllocator` 登記、也不在插件號段 64000–65500，見 `LiqiParser.isNakiSent`） |
| 段位場房間門檻表 | `command/Services/Bridge/MatchModeTable.swift`（`lqc.lqbin` 解出；只用來挑候選，權威仍在伺服器） |
| action 送出 | `command/Services/Bot/AutoPlayActionExecutor.swift`（兩條 WebView path 共用的唯一動作 switch，9 種動作 + unknown；成功才 markHandled） |
| AI | `command/Services/Bot/NativeBotController.swift` |
| 自動打牌停滯回報 | `AutoPlayEngine.onStallChanged` → `GameStore.autoPlayStall` → `DecisionSidebar.swift` 的 `DecisionAlerts`（「該動而沒動」唯一上得了畫面的路；其餘失敗只走 log，且 log 對同一原因只印一行） |
| 牌面圖像 | `command/Views/TileImage.swift`（MJAI → Asset Catalog；赤五是獨立資產 `5mr`，不再用 Unicode glyph 染紅。牌面圖案要疊 `Utility/front` 牌身，資產本身背景透明） |
| WebGL highlighter | `command/Resources/JavaScript/naki-core.js` |
| sendRaw | `command/Resources/JavaScript/naki-websocket.js` |

## Unity 與 Liqi 必知事實

- `Laya`、`GameMgr`、`uiscript`、`view.DesktopMgr`、`cfg`、`app.NetAgent` 不存在。
- `unityInstance`／`Module`／`SendMessage` 也不存在（instance 存在 script scope）。但攔 `WebAssembly.instantiate*`（頁面覆蓋不掉的入口）就能拿到 **wasm heap**；`naki-core.js` 已這樣做，唯讀存進 `window.__nakiHeap()`。暱稱在 heap 裡是標準 IL2CPP `System.String`，可讀可改——但**改了畫面不會變**（TextMeshPro 已烘成 mesh），所以隱藏名字不能走這條。
- 狀態與動作一律走 Liqi；不可用 DOM tile、Laya sprite 或座標點擊。
- JS 仍可做 WebSocket、WebGL、resource 與頁面 probe；不是整層 JS 都失效。
- request envelope：`[type][msgId LE][protobuf{field1=method,field2=payload}]`。
- normal ActionPrototype 需 XOR；sync restore payload 不再 XOR。
- FastTest 對局 request 走 `/game-gateway`，lobby request 走 `/gateway`。
- `sendRaw` 成功只代表 WebSocket 接受 bytes；真正成功要看同 msgId RESPONSE／權威 action。
- field number 只查 `docs/protocol/liqi.json`。它由 `scripts/extract-liqi.py` 從官方 Unity
  資源包的 `Protol/*_pb.lua`＋`proto_config.bytes` 抽出（2026-10-17，productVersion 4.0.47，
  入口 `https://game.maj-soul.com/1/`；443 個 RPC，與 Akagi v3 `liqi.proto` 逐欄相同）。
  CDN 的 `res/proto/liqi.json` 是 Laya 時代的遺留檔，不再更新，不可當基準。
  `scripts/check-liqi-drift.sh` 用同一條管線重抽再比對（需要能 import UnityPy 的 python，
  以 `LIQI_PYTHON` 指定）。
- MJAI 字牌 `E/S/W/N/P/F/C`；雀魂字牌 `1z`–`7z`。
- **段位場入口已換人**（2026-08-09 實測）：`.lq.Lobby.matchGame` 對 match_mode
  1／2／3 一律回 **error 1306**；現行入口是 `.lq.Lobby.startUnifiedMatch`
  （`ReqStartUnifiedMatch`：`match_sid` 是 **string**，不是舊的 uint32 match_mode）。
  `lobby_start_match`、`lobby_cancel_match`、`lobby_match_modes` 已於 2026-10-13 移除（live 1306 證據），改用 `lobby_start_unified_match`。
- **`match_sid` 猜不出來**：形狀是 `"{match_group}:{mode_id}"`（實測 `"1:2"` ＝銅之間
  四人東），但 `liqi.json` 裡**沒有任何訊息會產生它**，`lqc.lqbin` 的 41 表 263 sheets
  也沒有 sid 欄位。唯一來源是攔玩家自己點入口時送出的那一筆
  （`ObservedMatchSids`，已持久化）。`ObservedMatchSids` 的待回填人數在頁面導覽開始時（`NakiWebCoordinator.webNavigationDidStart`），以及遊戲自送的 `startUnifiedMatch` 回應 `errorCode` 非 0 時（`LiqiParser`）作廢（BR-01）。搭配的 `client_version_string` 是
  `"WebGL_2022-0.16.257"`——**不是** `version.json` 的 `0.11.252.w`。
  ⚠️ 記錄時必須濾掉 Naki 自送的，否則猜錯的嘗試值會被記成「觀察到的真值」再變成預設，
  錯誤自我餵養（2026-08-09 踩過）。判斷是 **msgId 登記制**而非號段：遊戲自己的 msgId
  跑久了也會進 60000+，而且計數器跨連線遞增（D22）。配發器登記帶連線：`next()` 先登記為未綁定，
  `sendRaw` 回報連線後由 `LiqiActionSender.send` 呼叫 `LiqiMsgIdAllocator.bind`；已綁定的只認同一連線，
  未綁定的任一連線都認（綁定前窗口，見 `docs/archive/plan/d22-naki-identity.md` §8）。
  Naki 側＝`LiqiMsgIdAllocator.isIssued(msgId, socketId:)` 或插件號段（Swift 沒有插件登記，整段排除，
  只影響 `ObservedMatchSids`）；`LiqiResponseStore` 只收登記過的回應（`LiqiResponseStore.capture`
  以解析結果的 `socketId` 呼叫 `allocator.claim`，沒有插件號段判斷）。
  回應到達時 `LiqiParser.parseResponse` 先以不消耗的 `isIssued` 判斷，之後 `capture` 才認領。
  JS 側的 `ctx.isNaki` 規則不同（不含插件號段），以 `docs/plugin-api-v1.md` 為準。
- **送出失敗的 msgId 登記**（BR-08）：`LiqiActionSender.send` 只對送出前即確定失敗撤銷登記
  （沒有 `sendHandler`，或 detail 開頭為 `no_open_majsoul_connection`、`no_game_gateway_connection`、
  `invalid_base64`、`decode_failed`、`empty_payload`、`send_failed`）。`js_error`、
  `unparsable_js_result`、`runtime_deallocated` 時 JS 可能已送出，保留登記，讓遲到的回應仍被認領，
  不被當成遊戲自送。單測與整合時的臨時跨包測試已驗（`.swfd/logs/irc2-integrate/cross-test.log`），**未 live 驗證**。
- **`ReqAuthGame` 只取 `game_uuid`**（BR-04）：不再解析 `account_id` 與 token；座位只認登入回應的
  accountId，token 不留在 `MajsoulBridge.lastParsed`。
- **對局錄影的 `start_game` 用佔位名**（BR-09）：`GameRecorder` 把 `names` 換成雲端上傳同一套
  （`KyokuStreamAccumulator.apiEvent`，`Player0`…），錄影不留他人暱稱；座位與三麻旗標照舊。
  錄影只保留重建局面所需的快照資料，移除即時操作序號與同場重連旗標。還原時會撤回未結束的一局，包含跨本場、跨局的情形。`syncGame` 和 `enterGame` 明示成功終局時只發一次 `end_game`。

## 平台差距

`WebSession.init` 的 `#available`：OS 26+ 用 `WebPageBackend`（WebPage），iOS 17–25 用 `LegacyWebBackend`（WKWebView）。macOS deployment target 是 26，所以 macOS 不走 Legacy。p3-4 之後**兩條 path 只差三件事**：怎麼執行 JS（WebPage 原生函式體 vs WKWebView 的 IIFE 包裝）、怎麼重連（關 WebSocket vs 整頁重載）、交出哪個 View。其餘（bot、event stream、autoplay engine、MCP、狀態）全部共用一份。

兩條 path 都走 `AutoPlayDecisionResolver`（oplist 合法性、seat、stale、fail-closed、server hora override）、同一個 `AutoPlayActionExecutor`（動作 switch、chi 組合對照、成功才 markHandled、診斷輸出）、同一個 `AutoPlayEngine`（輪詢閘門、擬人延遲、去抖、每輪 bounded retry 15 次；同一批 oplist 跨輪退避 2→30 秒，`no_open_majsoul_connection` 時非和牌動作立刻停手並立即報停滯，換批才恢復；「過」送出失敗也走同一套跨輪退避，且失敗不再把停滯清零，BT-01、BT-02）；`sendRaw` 的腳本字串與回傳值解析只剩 `NakiWebSocketScript` 一份。**Legacy 不自動送出**這件事現在只由一個值表達：`LegacyWebBackend.supportsAutoPlay == false` → `AutoPlayAvailability.commit` 把模式收斂掉 `.auto` → `AutoPlayGate` 第一關 `.skip(.notAutoMode)`，而且 MCP 的動作類能力一律 `.unavailable("legacy_path_action_send_disabled")`。Legacy 路徑沒有 live 驗證（macOS deployment target 是 26，跑不到這條）。

「過」的送出（`AutoPlayEngine.sendPass`）：每輪上限 `Timing.passAttempts`（5 次，間隔 `passRetry` 0.5 秒）。斷線時本輪只送 1 次即停（`AutoPassDispatcher` 遇 `isOffline` 跳出），交由 `deferRetry(offline: true)` 跨輪退避並立即報停滯（BT-02）。成功判準與其他動作相同：改走 `AutoPlayActionExecutor.sendAndVerify`，同 msgId RESPONSE 到達且無 error 才算成功（等 `actionAwaitResponseMs` 800ms，「過」不等回音）；伺服器拒絕或等不到 RESPONSE 都不消化 oplist，交給上述 bounded retry 與跨輪退避（BT-06）。

待確認期間不跑一般出牌。只在允許自動送出的模式計時，停用保留額度，重複局末與舊回覆都不能重置預算。`ConfirmPhase` 在初送後至多再派 3 批，整批只遇到離線時保留額度。受理不重設停滯時鐘，預設 6 秒可報 `confirmStalled`。新局即使無法建模也須依事件順序撤銷前局確認。

手動 MCP 操作、自動出牌和過共用 `LiqiOperationStore.beginAttempt` 與 `finishAttempt`。回覆需符合當次等待者及方法。自動出牌的回音還要核對動作、座位與已知牌張，歷史重播不能滿足這項檢查。

以上三條只有單測（`AutoPassDispatcherTests`、`AutoPlayEngineTests`、`AutoConfirmEngineTests`），**未 live 驗證**。

## 自摸問題的 current truth

resolver 純邏輯會讓 server tsumo／ron 凌駕 AI；下面兩個 integration P0 在 source 層都已收斂（有單測與注入式 fixture），**仍缺 live 對局驗證**：

1. ~~主動作仍要求 recommendations 非空~~ **2026-08-07 修**：擋住伺服器授權和牌的其實有
   **三道**關卡，各自開了例外——`AutoPlayGate` 的 `notMyDiscardTurn`（榮和視窗的 oplist
   沒有 discard，而 stale 推薦是 discard）、`AutoPlayEngine` 輪詢路徑的 stale guard
   （自摸視窗）、手動路徑的 stale guard（MCP `bot_trigger`）。fixture F 三條 + 一條反向鎖
   （沒有和牌機會時 stale 推薦仍然擋下），三次獨立 mutation 各自驗過。手動路徑在推薦為空時，
   只要 oplist 有和牌也會交給 resolver（`AutoPlayEngine.runManualCycle`、`BotTriggerTool.execute`）。
   **仍缺 live fixture。**
2. ~~hora sender 沒把 `LiqiSendResult` 回給外層~~ 已收斂到 `AutoPlayActionExecutor`
   （回傳 `LiqiSendResult?`，只有 `success == true` 才 `markHandled`）。仍缺 live 驗證。

其他 failure path 已收斂成同一語意（`AutoPassDispatcher` + 轉換失敗不標記）：沒有送出成功就不消化 oplist。這只有單測，沒有 live 驗證。

`.off` 現在同時關掉顯示：`DecisionSidebar` 與 `WebSession.syncHighlight` 都讀 `showRecommendation`。關閉時側欄顯示 `RecommendationsDisabledView`（「推薦顯示已關閉」），遊戲內推空推薦並送 `__nakiHighlight.clear()`；`GameHighlightScript` 只剩 `clear`（`make()` 已於 IRC 第二輪刪除，發布內容由 `WebSession.recommendationScript` 產生並有單測）。AI 仍在背景計算（否則切回來會一片空白），`/bot/status` 的 recommendations 也照舊為真。腳本內容有單測，**畫面實際效果未 live 驗證**。狀態列的推薦數徽章也只在推薦顯示開啟時出現（`GameStore.showsRecommendationBadge`，UI-01）。

正確修法：由 oplist arrival 驅動、先處理 hora；sender 回傳結果，收到成功 send／最好同 msgId RESPONSE 或 `ActionHule` 後才 handled；失敗保留 pending、bounded retry；Legacy 收斂到同一 resolver。

在完成 live fixture「server `[1,7,8]` + AI discard → resolver hora → RESPONSE → ActionHule」前，不得宣稱漏自摸已修復。

## MiaiCoreML／本機模型

- 四麻預設 Mortal、三麻預設 AkagiSanma。`SettingsStore.localModels` 只保存三麻和四麻各自的模型 ID。SDK 管理運算裝置偏好。讀寫錯誤須在裝置選單旁提示，確認備份成功後才能重設損壞的偏好。`LocalModelConfiguration.live` 每個完整局首讀設定，複盤固定開始當下的選擇。
- 賽制屬於本場。由 `ResAuthGame.game_config` 讀直接模式（四麻 1／2，三麻 11／12）和段位入口 `meta.mode_id`，後者查 `MatchModeTable`。兩者的數值意義不同。不要按場風推測。只有同一 UUID、帳號、座位和桌型的重連能沿用。遺漏欄位或相同的特殊場模式可沿用暫定值。規則損壞、互相矛盾、特殊模式改變或換場必須清除。伺服器明示的賽制優先。
- `__nakiTemporaryLength` 只標記本場臨時選擇。錄影不得將它升格為已知規則，使用 Miai 複盤要重新詢問。重算時廢止舊倒數，歷史事件只重建狀態。只有末筆仍對應當前授權才可要求雲端推論。
- 管理頁先顯示本機資料，背景檢查 GitHub 的簽署清單。只有使用者點下載、更新或修復才傳輸權重。不要把清單、下載檔、模型收據或金鑰加進 Naki。啟動、重新連線及讀取偏好都不觸發下載。
- `MiaiBot` 逐筆餵給獨立 actor 上的 `MiaiAnalyzer`，保持內建引擎同步。遇到缺失的歷史或非完整快照，在下一局完整開局重試。實際建議來源是 `local-miai3p` 或 `local-miai4p`，雲端啟用時沿用原先的對局優先順序。既有的操作表與時序授權仍必須通過。
- 本機複盤重建獨立控制器，清掉錄影的操作序號，不接雲端。牌譜缺 id 可以另給觀看座位，不能覆寫既有資料。含快照的自錄牌譜同時驗證 Naki 的還原資料及 SDK 的整場事件順序。只有通過兩層檢查的快照局才交給內建引擎。詳見[狀態轉換表](docs/decision-lifecycle.md)。
- 建置與測試使用[獨立副本和驗收指引](.claude/skills/release-manager/references/reference.md)。異變前後須核對每個測試名稱、隔離證據和斷言。`scripts/quick_rules.py` 只能快速驗證規則解析，不能代替完整宿主回歸。未實機驗證的項目見 [AUDIT.md](AUDIT.md)。
- [Miai Mahjong by nanomena](https://riichi.miai.moe/) 的轉換模型沿用 Miai Model License 1.0，作者在發布說明中建議避免於線上真人對局使用即時輔助。使用者應遵守各平台規則。

## MortalSwift／內建模型

- 目前解到 0.6.0／`da7238c`（`Package.resolved`）；bundled Core ML 仍是固定 Mortal v4 四麻模型。
- 四麻 Mortal（MortalSwift da7238c）的 action index 44 是 ryukyoku（九種九牌）：`MortalActionMapper` 已映射成 `.ryukyoku`，`AutoPlayActionExecutor` 送 `kyushu`（`ReqSelfOperation type=10`）。有單測（`RyukyokuActionIndexTests`），**送出未 live 驗證**（BT-03）。
- 0.5.2 移除了 `PlayerState` 的 `isAllLast`／`isWRiichi`／`kansOnBoard`／`dorasOwned`／`dorasSeen`／`atIppatsu`，Naki 全都沒用到。
- `BundledCoreMLBot` 的立直試算只取暫時宣言狀態的觀測，推論前即還原。活局只接受外部事件。自家大明槓等補摸再決策，多組暗槓或加槓用第二層選牌 mask。
- observation `1012 × 34`，action mask 46。
- libriichi parity 是兩套固定 fixtures 的逐格測試；Debug／Release 各 47 tests 通過，不是全狀態證明。
- 0.5.x 沒換 model blobs；沒有千局級 strength benchmark。不得稱「最新最強模型」。
- **內建三麻引擎是 Akagi 三麻**（2026-10-09 D23，取代 D15 的雲端-only）：
  `NativeBotController` 在三麻時使用 AkagiSanmaBot，若已設定本機選項則包成 MiaiBot，再依需要由 CloudBot 包裝，雲端優先、
  本地接手；bundled 四麻模型仍不碰三麻（obs 1012×34 對三麻是結構性無效）。
  `AkagiSanmaBot` 是 MortalSwift `AkagiSanma`（純 Swift、Akagi v3 三麻 BC 權重，
  **模仿天鳳人類，強度不是 Mortal 等級**），動作類別由 `LiqiOperationStore.pending`
  授權（和牌只看形狀、不判役）；pending 缺失或不是本家時只剩捨牌與 pass。
  自動送出另有三層 fail-closed（gate 逐決策看 `sanmaCapableDecision`＝推薦來自雲端 3p
  或 `source` 為 `local-akagi3p`、`local-miai3p`、resolver 降級、`runManualCycle` 自己擋），
  **伺服器授權的和牌三層都放行**（和牌不需要模型）：
  `AutoPlayGate.evaluate`（`.forceHora`）、`AutoPlayDecisionResolver.resolve`（終局保護）、`AutoPlayEngine.runManualCycle`。
  其餘動作仍擋。**三麻 live 已驗（2026-10-09，三局，`.swfd/logs/s3-live-{4,5,6}/`）**：
  本地引擎建構、立直、自摸／榮和、碰、拔北 11/11（含剛摸到北 `080b2801` 與在手北
  `080b`）鏈路完整；三麻友人房要帶三麻細則（赤寶 2、起點 35000、返點 40000），
  四麻值會回 error 1112。仍未驗證：被擠下線後的退避與停滯顯示（live 未遇到）、
  親家局首第一打偶發「受理卻無權威回音、700ms 後重送才打出」（三次，原因未明）。

## 2026-09-30 審查修正後的行為

以下都有單測（NakiTests 1181 個、0 failures（2026-10-17，2.20.0 發版前全量，`.swfd/logs/release-v2.20.0/test-full.log`；前一次 1138 個，2026-10-15，2.19.0 發版前全量，`.swfd/logs/rel219/test-full.log`；再前一次 1130 個，2026-10-15，IRC 第二輪三包整合閘，`.swfd/logs/irc2-integrate/test-full.log`；再前一次 1091 個，2026-10-14，WP-F2 合併後，`.swfd/logs/wp-f2-takeover/fixup-nakitests.log`；再前一次 1074 個，irc-integrate b2d7d73；更早 1010 個，2026-10-13，main 8b51848；WP-0p 時 996，init-guard 加 1，WP-0 加 13），**除非註明否則沒有 live 驗證**。

- **背景保活**：`naki-core.js` 的 `__nakiKeepAlive`（隱藏時以計時器驅動 rAF、對頁面偽裝可見）＋ `WebSession` 的 tick 迴圈（`callJavaScript` 定期喚醒被系統暫停的 WebContent）；`SettingsStore.keepAliveInBackground` 預設開、設定頁可關。**live 效果未驗證**：短時間對照（隱藏 60 秒）開關的心跳一樣，長時間對照結果未定（見 `docs/archive/notes/code-audit-implementation-notes.md`），之前不得宣稱有效。
- **插件**：插件 script 只注入 main frame（`WebSession.setPluginInjection`）；內建 WS 攔截仍是 `forMainFrameOnly: false`（`WebSocketInterceptor.createUserScript`）。匯入的 `id`／`entry` 限 `[A-Za-z0-9._-]`（`PluginRegistry.isSafeName`／`isSafeEntry`），不合即 `manifestInvalid`。「檢查更新」先預覽再確認，確認前不落地（`PluginImportSource.fetchUpdate` 只取回、不安裝）。
- **Debug server**（`DebugServer.swift`）：Origin 與 Host 由 `NakiMCPRequestGuard` 單一入口檢查，非 loopback 回 403（沒有 Host header 放行）；chunked 或「無 Content-Length 卻帶 body」回 411（無 body 的 POST 照常）；每連線 30 秒內必須收齊 request。`execute_js` 有 `timeout`（預設 30、上限 60，`ExecuteJSTool`），逾時後頁面端 Promise 仍可能在跑。`/js` 回傳非 JSON 型別（Date 等）經 `JSONSanitizer` 轉字串，不再崩潰。403／411 已有單測在 loopback 高位 port 起真 server 驗過（`DebugServerFramingTests`）；逾時與 live server 仍未測。Origin 的 port 判斷已在 `NakiMCPRequestGuard`／`NakiMCPOriginPolicy` 就緒（帶 Origin 且 port 不等於實際綁定 port 時拒絕）；`DebugServer.handleRequest` 已傳 `boundPort: actualPort`（SV-05，WP-F2 合併時接線）：帶 Origin 且 port 不符回 403，live 驗證見 `.swfd/logs/wp-f2-takeover/live-origin-9999.txt`（Origin `http://localhost:9999` 回 403）。8765 被占用而改綁 8766 的路徑沒有 live 驗證。
- **負分**：`LiqiWire.decodeSignedVarint` 讓 int32 欄位（scores）能解負數；`decodeVarint` 維持非負契約。
- **分數／場風解析失敗**（例如超出 Int32、`chang`／`ju` 型別錯）：`MajsoulBridge.roundBlocked` 讓**本局**不餵 bot，保留 `end_kyoku` 供局間確認。封鎖期間只允許已綁定的自家座位收到的明確和牌授權，其餘操作不進待處理表。

## WebGL 高亮

現行 `__nakiHighlight` 以 `_MainTex_ST` UV 解 tile identity，在 `drawElements(count===6)` 前暫改 `_Tint`／`_Color`，draw 後還原。

live tinted counter 證明 hook 有執行，不證明每次染對。已知限制：同名牌全染、只攔特定 WebGL2 draw、popup 是 frequency heuristic、沒有 screenshot regression。

MCP 已沒有手動高亮工具（6 個 `highlight_*` 失敗樁於 2026-08-02 移除，呼叫回 `Unknown tool`）。App 內建的自動染色與隱藏名稱開關已於 `c0b7564` 移除、交給插件：Swift 端不再自己呼叫 `__nakiHighlight.set()`，`WebSession.syncHighlight` 發布 `__nakiRecommendations` 後讀回當次插件交給渲染器的目標。`highlightedTiles` 不代表畫面驗證已通過。`__nakiHighlight`／`setNameMask` 等底層 API 仍保留給插件。

一般插件可熱重載。宣告 `sendGuard` 的插件只在載入頁面時啟用或更新，設定變更也等下次載入。停用立即執行，已觸發的守衛保留到重載。

## 假功能不得留在 UI／文件

位置校準、推薦溫度、旋轉 Laya 高亮三組無效控制已從 UI 移除；它們依賴的 `uiscript` 層已於 `341f1a6` 刪除（歷史），不可掛回 UI。

隱藏玩家名稱的**內建開關已移除**（`c0b7564`），Swift 端沒有任何呼叫端。底層仍有兩層 JS 能力，供插件使用：

- **協定層**（`naki-websocket.js` 的 `__nakiHideNames`；Swift 與 bundled 插件都沒有呼叫端、`docs/plugin-api-v1.md` 未記載，屬未記載的內部函式；只有 `scripts/plugin-regression.cjs` 在測它。WP12 判定保留 JS 不刪，刪碼不在文件包範圍）在遊戲解析封包前，就地把 `ResAuthGame` 的 nickname bytes 覆寫成等長 ASCII。等長是硬性條件——改長度就要連動所有外層 protobuf 長度前綴。範圍只有 authGame RESPONSE；syncGame 重連與 NotifyGameEndResult 結算畫面不在內。只對「開啟之後才開始的對局」生效。node 合成 frame 測過，**沒有 live 對局驗證**。
- **渲染層**（`naki-core.js` 的 `setNameMask`，`docs/plugin-api-v1.md` 記載的 API）在 draw 時把名字那個 draw 的 `_Color` alpha 設 0，**即時生效**，中途開關也有效。難點是認出「哪個 draw 是名字」——shader、貼圖、字數全部試過且都不穩（字數在人機場直接失效，「電腦（簡單）」由客戶端產生）。成立的判準是**幾何**：四家分坐四方，遮掉名字會讓變動像素散在 ≥3 個象限且總量很少。開啟時自我校準（逐一試遮 + `readPixels` 比對），認不到就什麼都不遮。**已 live 驗證**（銅之間・四人東：四家名字消失，稱號／分數／局數／手牌／按鈕／頭像完好）。詳見 `docs/unity-heap-access.md`。

UI 文字 draw 的識別特徵是 `_TextureSampleAdd`，不是 `_Tint`／`_Color`——3D 牌的 shader 也有 `_Tint`，用它當條件會把整桌的牌混進候選。

## 專案結構的坑

`#Preview` 的內容在 **Release 也會被編譯**（`ENABLE_PREVIEWS = YES` 兩個 configuration 都開，而 `DEBUG` 只在 Debug 定義）。用到 `#if DEBUG` 才存在的東西（例如 Action 的 `init(stub:)`）的 Preview 必須自己包一層 `#if DEBUG`，否則 `xcodebuild -configuration Release` 會失敗，而 Debug build 完全看不出來。

`Naki.xcodeproj` 的 `membershipExceptions` 是**包含清單**不是排除清單——新增的 Swift 檔要手動加進對應的 exception set（跟著同目錄既有檔案加），否則不會被編譯，錯誤訊息是 `cannot find 'X' in scope`，看起來像 import 問題。這只適用於 app target；`NakiTests` 是 synchronized group、沒有 exception set，新測試檔不必登記（2026-10-09 實測）。

MCP 工具需要 `import MCPKit`。

app target 開了 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`，`NakiTests` target 沒開。後果是**單測釋放任何 MainActor 隔離的 app class 會直接 SIGABRT**（`pointer being freed was not allocated`，堆疊在 `swift_task_deinitOnExecutor` → `TaskLocal::StopLookupScope::~StopLookupScope()`），test host 崩掉重啟，畫面上像「那批測試莫名其妙沒跑」而不是 fail。要單測的 MainActor class 得補一行 `nonisolated deinit { }`（`GameStore`、`NativeBotController` 已補）。最小重現已確認：`@MainActor final class` 崩、同一個 class 加 `nonisolated deinit` 過、`nonisolated final class` 過。

**測試會碰到用戶的真實設定檔。** `NakiTests` 的 test host 就是 App 本體，與 Naki app 共用 `UserDefaults.standard`，也就是 `~/Library/Preferences/org.39c154f25912233a.akagi.plist`。`TEST_RUNNER_CFFIXED_USER_HOME` 隔離不了它。後果與規則：

- 測試必須用隔離 suite，走現有的注入點：`L10n.defaults`、`SettingsStore(defaults:)`、`AutoPlayModeStore.defaults`（WP9c 加入，合併於 `5f78080`；本分支合併前的程式碼沒有它）。測試用 `.standard` 備份還原寫法仍是汙染來源。
- test host 一啟動，`NakiApp` 的 `@State runtime = NakiRuntime()` 就在任何 `setUp` 之前建構，之後 ContentView 的自動檢查更新也會寫 `lastUpdateCheck`。所以預設落點整體走 `SettingsStore.standard`：test host 落 `naki.tests.host` suite（`TestHostDefaultsTests` 鎖住）；Debug 下 UI 測試以 launchEnvironment `NAKI_UI_TEST_DEFAULTS_SUITE`／`NAKI_UI_TEST_KEYCHAIN_SERVICE` 改落隔離 suite 與 Keychain service（WP-F1，`UITestIsolationTests` 鎖住）。`L10n.defaults`、`AutoPlayModeStore.defaults`、`ObservedMatchSids.shared`、ContentView 的 `@AppStorage` 都經它；AppKit 視窗 frame autosave 等框架自己的寫入不在此列。
- `defaults read org.39c154f25912233a.akagi` 對此 app 會回 `Domain ... not found`（它解析到 `~/Library/Containers/org.39c154f25912233a.akagi/` 這個殘留目錄；App 本身不是 sandbox，實際檔案在 `~/Library/Preferences`）。查設定值要用 `plutil -p ~/Library/Preferences/org.39c154f25912233a.akagi.plist`。
- 隔離 suite 結束時用 `removePersistentDomain`，但它**不刪檔**：`~/Library/Preferences` 會累積 `naki.tests.*` 空殼 plist。2026-10-13 依用戶指示由主線清除 235 個，備份在 `.swfd/logs/prefs-cleanup/`，host plist 保留。2026-10-17 累積到 11,700 個。現在隔離 suite 一律用 `removeIsolatedSuite(name)`（`NakiTests/IsolatedDefaults.swift`）：清 domain、刪該 suite 自己的 plist，整包結束再掃一次；只認 `naki.tests.`／`naki.test.` 前綴。最後幾個測試的 plist 仍會被 cfprefsd 的延遲寫入補回，一次全量約 0–6 個殘留，見 `docs/archive/notes/test-defaults-leak-implementation-notes.md`。

`project.pbxproj` 裡的 `Naki-MTests` 是**孤兒 target**：它對應的 `Naki-MTests` 資料夾不存在、沒有任何原始檔、不在 `Naki.xcscheme` 或 `Naki-M.xcscheme` 裡，所以 `-only-testing` 找不到、也不會被跑。不要把它當成「iOS 單測」；本輪只記錄判定、不改 `project.pbxproj`；刪 target 或補測試要另案處理。

跑指令的環境差異：macOS 沒有 `timeout`（要逾時控制用 `perl -e 'alarm N; exec @ARGV'` 之類，或交給 `xcodebuild` 自己的機制）；BSD `sed -i` 要寫 `sed -i ''`，與 GNU 不同；zsh 的 glob 不加引號會直接報 `no matches found`，`grep --include=*.swift` 要寫成 `--include='*.swift'`。

## 測試腳本

| 腳本 | 用途 |
|------|------|
| `scripts/soak-test.sh N` | 連續跑 N 局（友人房+人機），逐局收集異常、停滯自救 |
| `scripts/action-shots.sh [dir]` | 輪到自己或出現異常時自動截圖（JPEG） |
| `scripts/replay-check.sh` | 重跑所有對局錄影，決策指紋與 baseline diff |

改完決策相關的程式碼後用 `replay-check.sh` 驗，不必真打一局。它**只**能驗事件流之內的東西（encoder／resolver／推論／決策順序），送出通道、oplist 時序、高亮、UI 都驗不到——不要拿它的綠燈當成全部驗過。

`soak-test.sh` 用 `[協調器] start_game` / `end_game` 判斷局的邊界，**不用 `/game/state` 的 `inGame`**（結束後不會歸位）。開局走 `room_quick_test` + 必要時 `bot_sync`——`startRoom` 只讓伺服器開局，客戶端常常不會自己進場。

MCP 工具結果現在同時回 `structuredContent`（真的 JSON 物件）與 `content[0].text`（同一份 JSON 的字串化，留給舊 client）。腳本比對一律讀 `structuredContent`——`soak-test.sh` 的 `structured()` 先把回應切到該欄位再比對，舊的 `tr -d '\\'` 去跳脫 workaround 已移除。

## 文件

- `docs/majsoul-unity-protocol.md`：唯一 Unity／Liqi／AI／高亮 current truth。
- `docs/architecture-deep-dive.md`：Naki current code architecture。
- `docs/majsoul-config-tables.md`：由 live manifest fresh parse 的 config 附錄。
- `docs/protocol/liqi.json`：協定欄位 schema。
- `AUDIT.md`：當前驗證差距與完成判準，不是歷史日誌。
- `docs/archive/plan/design-review-vs-akagi.md`：對照 Akagi v3 的**架構**檢討（2026-08-01）。
- `docs/archive/plan/akagi-audit-p0-decisions.md`：掃 Akagi 89 個 issue 對照出的**具體 bug**與修法
  取捨（2026-08-07），含兩個被推翻的判斷。
- `docs/plugin-api-v1.md`、`docs/plugin-system-design.md`：插件 API 契約與設計；`isNaki` 語意與授權邊界以 `plugin-api-v1.md` 為準。
- `docs/archive/audit/intention-revealing-2026-10-14.md`：2026-10-14 Intention-Revealing Code 審查報告（144 條發現、處理結果、待用戶決策清單、延後清單）。
- `docs/README.md`：全部文件的索引；其中「歷史工作紀錄」一節的各 `*-implementation-notes.md` 不是 current truth。

## 文件與程式碼的一致性

**查 Naki 現況不可拿 `CLAUDE.md` 與 `AUDIT.md` 自證。** 這兩份都漂開過，而且不只一次：

| 曾經寫錯的 | 實際 | 發現於 |
|---|---|---|
| iOS target 編不了（無 SDK） | 三個 build 全 `BUILD SUCCEEDED` | 2026-08-07 |
| executor 是「7-case switch」 | 9 種動作 + unknown | 2026-08-07 |
| 三麻仍送進四麻 model | 已改雲端-only，本地模型根本不建構 | 2026-08-07 |
| liqi.json「與 CDN byte-identical」＝已驗證 | 那個 CDN 基準本身就過期 | 2026-08-07 |
| `LiqiParser` 註解「負分 `parseVarint` 解得出來」 | 原本解不出來（10-byte varint 被 `shift >= 63` 拒絕），現以有號版本解 | 2026-09-30 |
| 文件「Liqi generic protobuf tag 只讀一 byte，field > 31 會錯」 | `parseProtobufBlocks` 的 tag 早已是 varint（基準 `48add0a` 就是） | 2026-09-30 |
| 程式把 `timeFixed`／`timeAdd` 當秒 | 單位是毫秒（同訊息推定，**未 live 驗證**），已改 | 2026-09-30 |
| 「msgId ≥ 60000 ＝ Naki 自送」 | 遊戲自己的 msgId 跑久了也進 60000+；改為登記制 | 2026-09-30 |
| 「log 保留 8 次」「三麻一律不自動送」 | 舊 session 可能只剩 `games/`；三麻的伺服器授權和牌照送 | 2026-09-30 |
| `LiqiResponseStore` 的 error 一律在 field 1 | 20 個 Res 不是（如 `ResServerTime` 在 field 2），曾把「被拒」讀成成功 | 2026-09-30 |
| 「停滯顯示在 `BotStatusView`」「`.off` 由 `RecommendationView` 讀」「內建高亮由 `syncGameHighlight()` 驅動」 | 型別與函式都已不存在：停滯在 `DecisionAlerts`，`.off` 由 `DecisionSidebar` 讀，內建染色已移交插件 | 2026-10-13 |
| 測試數停在舊快照；多處 `檔名:行號` 引用 | 測試數以最近一次整合閘為準（見上）；行號一律改成函式名（行號每次改動都會漂） | 2026-10-13 |
| 「四麻 action space 沒有九種九牌槽位」（`ActionType.ryukyoku` 舊註解） | 實際 index 44 就是 ryukyoku；修前被映射成打牌（BT-03） | 2026-10-14 |
| 「`.passed` 一律代表送出成功」 | `handled: false` 是送不出去，曾把停滯歸零（BT-01） | 2026-10-14 |
| 「斷線時『過』本輪照樣重送 5 次才停」 | 斷線送 1 次即停，交給跨輪退避（BT-02） | 2026-10-15 |
| 「『過』只要 `sendRaw` 成功就算送出」 | 改為同 msgId RESPONSE 且無 error；伺服器拒絕不消化 oplist（BT-06） | 2026-10-15 |

回答「目前是什麼狀態」一律以**執行中的 Naki loopback API、原始碼、或當場跑一次
build/test** 為準；文件只用來解釋「為什麼是這樣」。改了行為就順手改文件——
上面每一條都是「改了程式碼、沒改文件」累積出來的。

## 驗收回報

回報必須分開：已修改、已驗證、未驗證、已知風險。單測通過不能替代 WebView／server／視覺與 failure-path 驗收；沒有可重查 evidence 的推論不得寫成事實。

## 工作包與 live 的 Naki 規則

工作方式的通則在上一層 `../CLAUDE.md`；這裡只放 Naki 特有的。

- 文件歸檔：工作包 notes 放 `docs/archive/notes/`，設計與 ADR 放 `docs/archive/plan/`，審查回應放 `docs/archive/review/`，一次性審查報告放 `docs/archive/audit/`。`docs/` 第一層只留 current truth（協定、架構、契約、索引）。repo 根不放 notes 與截圖。
- live 驗收只用測試帳號；允許的外部副作用只有登入、`room_quick_test`、`bot_sync`、`game_vote_game_end`、`room_leave` 與對局中的自動打牌。不送表情、不換裝、不送任何未擁有物品的請求（插件設計 I2）。
- 例外（用戶 2026-10-17 裁決）：為了 live 驗證守衛與修正，允許送**帳號已擁有且目前裝備中**的同值換裝／稱號請求（no-op，伺服器狀態不變），以及測試帳號自己送一個表情；仍不得送任何未擁有物品的請求。「已知限制」能測就測、能修就修，不得只列在 release note。
- 要跑開發版 app 做 live 時：`osascript -e 'quit app "Naki"'` 關掉使用者的 `/Applications/Naki.app`，由開發版接手 8765；結束必重新啟動 `/Applications/Naki.app` 並以 `/status` 核對版本。
- 插件目錄 `~/Library/Application Support/Naki/Plugins/`：手放不觸發 rescan，要重啟 app 或用插件頁；啟用停用用插件頁開關（AXPress），不得 `defaults write`。live 用的測試插件結束必刪。
- 使用者設定檔是 `~/Library/Preferences/org.39c154f25912233a.akagi.plist`；`defaults` 要用**檔案路徑形式**（`defaults read/delete <path>`），用域名會被殘留 container 誤導成空。
- 單測前 `pgrep -x xcodebuild | wc -l`（macOS 沒有 `pgrep -c`）；≥1 就每 60 秒輪詢，兩個 worktree 同時全量會互相拖慢並污染 `naki.tests.*` 殘留計數。
- 可守衛方法全是換裝類，守衛「真的擋下」無法在真伺服器 live 驗證；只宣稱單測與角色鎖定、不誤擋兩項 live 證據。
