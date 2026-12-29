# Naki MCP Server

**最後核對**：2026-08-02，source（`MCPToolRegistry.registerBuiltInTools()`）  
**Endpoint**：`http://127.0.0.1:8765/mcp`  
**工具數**：不寫死——查 live `tools/list` 或 `get_status.toolsCount`

MCP 與 Debug HTTP API 由同一個 Naki process／loopback port 提供。所有工具名稱與 schema 以 live `tools/list` 為準；本文件不保存已移除的 Laya 工具。

Debug HTTP endpoint（`/status`、`/logs`、`/screenshot`、`/game/*`、`/bot/*`…）的清單不在本文件裡：
`GET /` 的首頁由 `DebugServer.endpoints` 這張路由表直接產生，是唯一不會漂移的來源。

`initialize` 回的 `serverInfo.version` 讀 `Info.plist`（`NakiAppVersion`），與 App 版本同一個數字。

## 協定版本（雙版本並存）

程式端唯一來源是 `command/Services/MCP/MCPProtocolSpec.swift`。

| 支援版本 | 進入方式 |
|---|---|
| `2026-07-28`（current） | 請求 `params._meta` 帶 `io.modelcontextprotocol/protocolVersion` |
| `2025-11-25` / `2025-06-18` / `2025-03-26` | `initialize` handshake（client 宣告的版本我們支援就原樣回報） |

era 由請求自己決定，不靠連線狀態——這正是 2026-07-28 的 stateless 模型。

**2026-07-28 路徑的差異**

- `server/discover`（規格 MUST）：回 `supportedVersions`、`capabilities`、`instructions`、`_meta['io.modelcontextprotocol/serverInfo']`，並帶 `ttlMs` + `cacheScope`。
- 每個 result 帶 `resultType: "complete"` 與 `_meta` 裡的 serverInfo。
- `tools/list` 另外帶 `ttlMs` + `cacheScope: "public"`（CacheableResult），順序＝registry 註冊順序（deterministic）。
- 版本不支援回 `-32022`，`data.supported` 列出全部支援版本，HTTP 400。
- `MCP-Protocol-Version` header 與 body `_meta` 不一致、或 `Mcp-Name` 與 `params.name` 不一致 → `-32020`，HTTP 400。
- 未知方法 HTTP 404（body 仍是 `-32601`）。`initialize`、`ping`、`logging/setLevel` 在這條路徑上就是未知方法。

**兩條路徑都有的**

- 工具結果帶 `structuredContent`（真 JSON 物件）＋ `content[0].text`（同一份 JSON 字串化）；所有工具都有 `outputSchema`（`MCPToolOutputSchema.swift`）。
- 參數錯誤回 Tool Execution Error（`isError: true`），不是 protocol error——模型可以自己改參數重試。
- JSON-RPC batch（陣列 body）明確拒絕（`-32600`）。
- 非 loopback `Origin` 一律 403（**所有** Debug endpoint，不只 `/mcp`）；沒帶 Origin 的 curl／MCP client 不受影響。
- `Host` 也檢查（擋 DNS rebinding）：只接受 `127.0.0.1`／`localhost`／`[::1]`，其餘回 403；沒帶 Host（HTTP/1.0）放行。
- 沒有 `Content-Length` 卻帶 body、或用 `Transfer-Encoding: chunked`，回 411（沒有 body 的 POST 照常放行）。
- 一條連線必須在 30 秒內收滿整個 request，否則直接斷線（不回應）。

未實作且不打算實作：Authorization／OAuth、Roots／Sampling／Logging（已 Deprecated）、Tasks extension、MRTR、`subscriptions/listen`、session 與 SSE resumability。

```bash
# 2026-07-28 路徑
curl -s http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: server/discover' \
  -d '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

## 設定

```bash
claude mcp add --transport http naki http://127.0.0.1:8765/mcp
```

Repo agent 應先讀 `.claude/skills/naki-mcp-proxy/SKILL.md`，讓 proxy 先做 `tools/list` 再選工具，不可依舊 catalog 猜名稱。

## 現行工具

工具數以 live `tools/list`、`get_status.toolsCount` 或 `get_help.tools_count` 為準；
`MCPToolRegistry.registerBuiltInTools()` 是程式端唯一真實來源，三個回報欄位都直接數 registry，
所以文件與註解不再寫死數字（下表分組標題只是給人讀的索引，數字對不上時以 registry 為準）。
2026-08-01 的 live snapshot 是 42，其中含 6 個已於 2026-08-02 移除的 highlight 失敗樁；2026-10-13 靜態註冊為 40 個（同日移除三個過時的匹配工具，原為 43 個；各分組合計相同）。

### 系統（6）

| Tool | 作用 |
|------|------|
| `get_status` | server／port／App 版本／`toolsCount`／時間／log 路徑／JS 注入結果 |
| `get_help` | current JSON help（含 `app_version`） |
| `get_logs` | 近期記憶體 log（來源 LogManager，時間排序） |
| `clear_logs` | 清除記憶體 log（檔案 log 不動） |
| `replay_list` | 列出已錄的對局 |
| `replay_game` | 重跑錄影的決策；`file` 只接受 `~/Library/Logs/Naki/` 底下的檔（解析 symlink 與 `..` 後比對），否則參數錯誤 |

### Bot（7）

| Tool | 作用 |
|------|------|
| `bot_status` | Bot、手牌、mode、推薦 |
| `bot_trigger` | 手動觸發自動打牌 |
| `bot_ops` | pending／latest oplist |
| `bot_deep` | game snapshot、response、diagnostics |
| `bot_chi` | 送出 chi |
| `bot_pon` | 送出 pon |
| `bot_sync` | 強制 WebSocket reconnect／重建 Bot |

`bot_trigger` 的回傳只代表「排進引擎下一輪」，不代表已送出：

| 回傳 | 意義 |
|------|------|
| `success: true, queued: true` | 已排入；引擎那一輪仍可能因三麻 fail-closed（和牌除外）、stale、Legacy path 不送，結果看 `bot_status`／`get_logs` |
| `success: false, error: "no_recommendation", queued: false` | 目前沒有推薦**且** oplist 沒有和牌授權，擋下、沒排入（有和牌授權時即使無推薦也會排入，交給 resolver 和牌） |
| `success: false, error: "no_oplist", queued: false` | 伺服器沒有授權的 oplist，擋下、沒排入 |

### 遊戲狀態／動作（8）

| Tool | 作用 |
|------|------|
| `game_state` | Swift protocol-layer game snapshot |
| `game_hand` | 手牌與推薦 |
| `game_ops` | 可用操作 |
| `game_discard` | 以牌字串 discard |
| `game_action` | 依 `game_ops.pending` 送動作。`hora` 依當次機會選自摸或榮和 |
| `game_action_verify` | 送 action 並等 RESPONSE／snapshot 前進 |
| `game_confirm_new_round` | 送 `.lq.FastTest.confirmNewRound`，確認局間結算並進下一局（走 game-gateway）。會改變對局狀態；自動模式下引擎會自己送，本工具供手動除錯 |
| `game_vote_game_end` | 送 `.lq.FastTest.voteGameEnd`，投票提前結束對局（`yes` 預設 true）。破壞性操作，不接進任何自動路徑 |

### JavaScript（1）

| Tool | 作用 |
|------|------|
| `execute_js` | 在 WebView 執行 function body；取值必須 `return`。`timeout` 秒數（預設 30，上限 60），逾時回錯誤但頁面端 Promise 可能仍在背景執行 |

### 大廳（8）

| Tool | 作用 |
|------|------|
| `lobby_status` | Naki lobby／connection 狀態 |
| `lobby_match_sids` | 列出從遊戲流量觀察到的 `match_sid`（string，統一匹配用）；沒有靜態表，要先在遊戲裡自己點一次段位場入口才有資料 |
| `lobby_start_unified_match` | 開始段位場匹配（現行入口，`.lq.Lobby.startUnifiedMatch`）；`match_sid` 不填則用最近觀察到的一組。會真的排進伺服器隊列 |
| `lobby_cancel_unified_match` | 取消段位場匹配（`.lq.Lobby.cancelUnifiedMatch`） |
| `lobby_account_info` | 查帳號資訊 |
| `lobby_server_time` | 唯讀 server-time request／連線自檢 |
| `lobby_heartbeat` | 送 lobby heartbeat |
| `lobby_login_beat` | 送 login beat |

`lobby_start_match`、`lobby_cancel_match`、`lobby_match_modes` 已於 2026-10-13 移除（live 1306 證據）。

### 防閒置（1）

| Tool | 作用 |
|------|------|
| `lobby_anti_idle` | 查詢或切換 Naki 自動 heartbeat |

### 友人房（7）

| Tool | 作用 |
|------|------|
| `room_create` | 建立友人房（mode：四人 1／2，三人 11／12；三人預設 12，給 1／2 會映射並回 `modeAdjusted`） |
| `room_add_robot` | 加入機器人 |
| `room_start` | 開局 |
| `room_info` | 查房間資訊 |
| `room_join` | 加入房間 |
| `room_leave` | 離開房間 |
| `room_quick_test` | 建房 → 補機器人 → 開局（mode 規則同 `room_create`） |

### 表情（2）

| Tool | 作用 |
|------|------|
| `game_emoji` | 送表情 |
| `game_emoji_listen` | 讀取／清除已捕獲的表情廣播 |

### 高亮：沒有 MCP 工具（2026-08-02 移除 6 個失敗樁）

`highlight_tile`／`reset_tile_color`／`highlight_status`／`highlight_settings`／
`show_recommendations`／`hide_highlight` 已移除，呼叫會得到 `Unknown tool: <name>`。

它們的參數契約源自 Laya 牌物件，從來沒接到現行的 `window.__nakiHighlight` WebGL hook，
也不打算接：內建的自動染色已於 2026-08-10 移交插件：Swift 的 `WebSession.syncHighlight` 只發布唯讀推薦通道 `__nakiRecommendations`
（模式 = 關閉時送 `clear()`），MCP 不需要第二個入口。要程式化取得推薦請用
`bot_status` / `game_hand`。

## 已移除，不可再呼叫

```text
detect
explore
test_indicators
click
calibrate
ui_names_status / ui_names_hide / ui_names_show / ui_names_toggle
lobby_match_status
lobby_navigate
lobby_idle_status
lobby_account_level
game_emoji_list
game_emoji_auto_reply
```

它們依賴 Laya／DesktopMgr／UI 座標或不存在的 server semantics。不要用 `execute_js` 重造同一條舊路徑。

## 安全分級

### 唯讀優先

```text
get_status, get_help, get_logs
bot_status, bot_ops, bot_deep
game_state, game_hand, game_ops
lobby_status, lobby_match_sids, lobby_account_info, lobby_server_time
room_info, game_emoji_listen(clear=false)
```

`execute_js` 只有在 code 本身唯讀時才算唯讀。

### 會改 local runtime

```text
clear_logs
bot_sync
lobby_anti_idle(enabled=...)
game_emoji_listen(clear=true)
```

### 會影響帳號／對局

```text
bot_trigger
bot_chi, bot_pon
game_discard, game_action, game_action_verify, game_confirm_new_round, game_vote_game_end
lobby_start_unified_match, lobby_cancel_unified_match, lobby_heartbeat, lobby_login_beat
room_create, room_add_robot, room_start, room_join, room_leave, room_quick_test
game_emoji
```

這些只在測試帳號、明確授權與正確 oplist／gateway 下使用。

## 建議流程

### 唯讀診斷

```text
get_status
  → bot_status
  → game_state
  → game_ops
  → bot_deep（需要 request／response 細節時）
  → get_logs
```

### 對局動作

```text
game_ops
  → 確認 seat、sequence、type、combination
  → game_action_verify
  → 檢查 sent、response、verified／新 snapshot
```

不要只因 `sent.success=true` 就宣稱 server 已接受。

### 連線自檢

`lobby_server_time` 是較低風險的 request。需要確認對局 sender 時，必須在測試帳號與實際 game-gateway 下用合法動作驗證，不能把 lobby 成功外推成 game action 成功。

### Unity 唯讀 probe

```javascript
return JSON.stringify({
  canvas: !!document.getElementById('unity-canvas'),
  laya: typeof window.Laya,
  sockets: window.__nakiWebSocket?.getConnections?.(),
  highlight: window.__nakiHighlight?.state?.()
})
```

`execute_js` 是 function body，沒有 `return` 只會得到 null／undefined。

## 資料語意與限制

- 工具結果讀 `structuredContent`；`content[0].text` 只是同一份 JSON 的字串化 fallback。腳本不要再對回應做 `tr -d '\\'`。
- 整數參數超出目標型別範圍（例如 `UInt32`）回參數錯誤；負數夾成 0。
- `outputSchema` 只宣告程式碼保證的欄位，其餘 `additionalProperties: true`——它是契約，不是完整欄位清單。
- `game_state`／`game_hand`／`game_ops` 讀 Naki 的 Swift protocol state，不是 server 完整查詢。
- `game_state` 的 `bot.canKita` 表示三麻自家目前是否有拔北選項。操作權可能隨下一個事件改變。
- `game_action`、`game_discard`、`game_action_verify`、`bot_chi` 和 `bot_pon` 都要求 `game_ops.pending` 有對應動作，並和自動出牌共用這批操作的送出資格。指定吃碰槓的 `index` 時只驗該筆。查不到待處理的操作回 `reason=no_oplist`，動作或組合不符回 `operation_not_offered`，忙碌或已換批回 `operation_busy_or_superseded`。遇到這些結果要重讀 `game_ops`。收到對應的成功回覆才會消耗原批次。
- `game_action_verify` 的 `serverAccepted` 來自對應回覆，`opsAdvanced` 表示操作表已換批或清空。回覆明確拒絕或錯誤欄位損壞，會回 `verified=false` 及 `verifyReason=server_not_accepted`，即使剛好換批也一樣。只有沒收到回覆時才用 `opsAdvanced` 推定是否生效。即使 `timeout=0` 仍讀一次當前批次。本機把當批標為已受理不會令 `opsAdvanced` 變真。終局還要核對和牌者及和牌方式。
- `clear_logs` 立即清空記憶體中的查詢結果，磁碟日誌另由寫入佇列處理。錄影會保留離線還原需要的快照欄位，移除連線識別訊號與即時操作序號。
- Legacy iOS 17–25 與主路徑共用同一個 resolver 和 executor，但 Legacy 不自動送出（`supportsAutoPlay == false`），MCP 的動作類工具回 `legacy_path_action_send_disabled`；MCP sender 與自動模式仍不可混為一談。
- 三麻本地 AI 是 `AkagiSanmaBot`（Akagi v3 三麻 BC 權重，模仿天鳳人類，不是 Mortal 等級；2026-10-09 三局 live 已驗），雲端啟用時雲端優先。
- 完整 current facts 見 [majsoul-unity-protocol.md](majsoul-unity-protocol.md)。
