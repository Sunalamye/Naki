# Naki 現行 Unity／AI 技術基準

原始資料日期為 2026-08-01。2026-12-27 補充本地狀態機與離線驗收，未重新查詢遊戲版本或連線。

**程式基準**：Naki `main`，盤點起點 `7de0a04` 加目前工作樹

**用途**：這是目前唯一的 Unity、Liqi、Mortal、自動打牌與遊戲內高亮技術基準。

本文只保留能由下列來源支持的現況，不保存 Laya 時代做法或已被推翻的中間結論：

1. Naki 當前程式碼、測試與 Xcode package 設定。
2. 正在執行的 Naki loopback API（`127.0.0.1:8765`）唯讀查詢。
3. 由 Naki 頁面取得的雀魂當前資源索引，再下載並機械解析的資源。
4. 可重查的 runtime log。沒有這四類證據的項目一律標成「未驗證」。

## 目前結論

| 問題 | 現況 |
|------|------|
| 雀魂客戶端 | Unity WebGL `chs_t-WebGL-release-4.0.45(45)`，不是 Laya |
| Naki 狀態來源 | WebSocket → Liqi protobuf → Swift 狀態；不是 JS 遊戲物件 |
| Naki 動作來源 | Swift 組 Liqi request，再由 `window.__nakiWebSocket.sendRaw` 送出 |
| AI package | MortalSwift `0.6.0`／revision `da7238c…`，由已提交的 `Package.resolved` 釘住 |
| AI 權重 | 仍是既有 bundled Mortal v4 四麻權重；0.5.x 並不是新訓練模型 |
| 「最新最強」 | **不能這樣宣稱**。0.5.x 只改 encoder／parity，權重未更新，也沒有牌力 benchmark |
| 四麻 | 唯一有正確模型形狀與 parity 證據的模式 |
| 三麻 | 本地引擎是 Akagi 三麻（`AkagiSanmaBot`，default strength：模仿天鳳人類，非 Mortal 等級；2026-10-09 D23），雲端啟用時雲端優先；不會退回四麻模型。自動打牌在三麻 fail-closed（推薦須來自雲端 3p 或本地 Akagi 三麻），伺服器授權的和牌照送（2026-09-30）；三麻 live 已驗（2026-10-09 三局，`.swfd/logs/s3-live-{4,5,6}`） |
| 自摸保護 | resolver 純邏輯與整合的兩個漏洞（漏觸發、錯誤完成）在 source 層已收斂，有單測與注入式 fixture；**live 對局未驗證** |
| 遊戲內高亮 | 現行 WebGL hook 會執行；尚未證明每次都染到正確牌／按鈕 |
| MCP | 靜態計數 40 個（`MCPToolRegistry` 的 `register(` 呼叫，2026-10-13；未 live 複查）。歷史：2026-08-01 live `tools/list` 為 42 個，2026-08-02 移除 6 個高亮失敗樁後為 38，2026-10-13 移除三個過時匹配工具前為 43 |

## 現場唯讀查詢

2026-08-01 以正在執行的 Naki 查到：

- `GET /status`：Debug／MCP server 正在 `127.0.0.1:8765` 運行。
- `GET /bot/status`、`GET /bot/ops`、`GET /game/state`、`GET /game/hand`、`GET /game/ops`：都可從 Naki 的 Swift 協定層取得資料。
- `POST /js` 唯讀 probe：頁面為 `https://game.maj-soul.com/1/`，`unity-canvas` 存在；`Laya`、`view.DesktopMgr`、`uiscript` 不存在。
- loader、framework、wasm、data 都來自 `chs_t-WebGL-release-4.0.45(45)`。
- `unityInstance` 是 script-scope 的裸識別字；`window.unityInstance` 不存在。
- `window.__nakiWebSocket` 與 `window.__nakiHighlight` 存在；highlighter 的 `tinted` counter 持續增加。
- 2026-08-01 live `POST /mcp` 的 `tools/list` 回傳 42 個工具；此後移除 6 個高亮失敗樁，後續又新增工具，2026-10-13 靜態註冊為 43 個，同日移除三個過時匹配工具後為 40 個（數字以下次 live 查詢為準）。

這些 probe 是讀取狀態，不會送遊戲動作。最後重查時，running Naki 的 `/help` 已回 version 3.1 與 42 tools；這只證明部署中的 help／registry 版本，因為架構段落本身是程式內的靜態字串。Unity 客戶端由 `/js` probe 證明，Liqi 動作由 source 與實際 trace 證明；任何一項都不能替尚未走到的自摸、失敗重試或視覺流程背書。running build 未附可識別 commit，因此 source help／Debug 首頁的未提交後續調整仍視為 working-tree candidate。

### 查詢的資料語意

`/game/*` 與 `/bot/*` 不是每次向雀魂伺服器重新抓完整狀態。它們攤開的是 Naki 自 WebSocket 事件累積的 Swift 狀態：

```text
WebSocket frame
  → LiqiParser
  → MajsoulBridge
  → NativeBotController / LiqiOperationStore
  → Debug API / MCP / SwiftUI
```

若 Naki 中途加入、漏掉事件或尚未完成 sync，回傳可能不完整。這時應先診斷 `bot_status`、`game_ops` 與 log；`bot_sync` 會強制重連，屬會改變 runtime 的操作，不是唯讀查詢。

## 兩條平台路徑並不等價

`WebSession.init` 的 `#available` 按 OS 版本挑 backend（p3-4 之後不再有 `WebViewModelFactory`、`WebViewModel`、`LegacyWebViewModel`）：

| 平台路徑 | Backend | 自動打牌現況 |
|----------|---------|--------------|
| macOS 26+／iOS 26+ | `WebPageBackend`（WebPage） | 有 `AutoPlayDecisionResolver`、oplist 合法性與 stale snapshot 檢查，可自動送出 |
| iOS 17–25 | `LegacyWebBackend`（WKWebView） | 走同一個 resolver、executor 與引擎；`supportsAutoPlay == false`，模式收斂掉 `.auto`，所以不自動送出，MCP 動作類能力回 `legacy_path_action_send_disabled` |

macOS deployment target 是 26.0，所以 macOS 實際只走 WebPage；iOS deployment target 是 17.0，仍會走 Legacy。決策層現在一致，但 Legacy 沒有 live 驗證（本機跑不到），不可宣稱兩條路徑等價。

## 自訂連線（User-Agent／header）

Naki 載入雀魂頁面時可設 User-Agent 與額外 header（`MajsoulRequestBuilder`）。WebKit 的限制：`URLRequest` 的自訂 header 只作用於**主文件請求**，子資源與 WebSocket 握手不帶；只有 User-Agent（`customUserAgent`）會套用到全部請求，含 WebSocket 握手。改完要整頁重新載入才生效。loopback 測試已驗證兩條 backend 的主文件請求都帶出 header 與 UA；真實雀魂伺服器的反應未驗證。

## Unity WebGL 可控面

### 存在

- DOM 與單一 `<canvas id="unity-canvas">`
- WebSocket constructor／`send`
- WebGL2 context 與 draw calls
- 頁面載入的 Unity resource URLs
- script-scope `unityInstance`
- Naki 注入的 `__nakiWebSocket`、`__nakiHighlight` 等物件

### 不存在

- `window.Laya`
- `window.GameMgr`
- `window.uiscript`
- `window.view.DesktopMgr`
- `window.cfg`
- `window.app.NetAgent`

因此不可再用 DOM tile、Laya sprite、`DesktopMgr.Inst.oplist`、座標點擊或 `uiscript` 控制遊戲。JS 仍可做 WebSocket、WebGL、resource 與頁面層 probe；「JS 全部失效」同樣是不正確的說法。

## WebSocket 與 Liqi

### 注入順序

`WebSocketInterceptor.jsModules` 目前依序注入：

1. `naki-core.js`
2. `naki-websocket.js`
3. `naki-plugins.js`（插件 runtime，提供 `window.__nakiPlugins`）

順序有意義：`naki-websocket.js` 取用 `naki-core.js` 的 base64／`sendToSwift`；`naki-plugins.js` 排最後也安全，因為 `naki-websocket.js` 的 `handleMessage` 是在 runtime 才查找 `dispatch`。第三方插件不在這三個模組內，走第二個 `WKUserScript`（只注入 main frame）。

`naki-autoplay.js`、`naki-game-api.js`、`naki-coordinator.js` 已於 2026-08-02 整檔刪除（合計約 2,900 行）。它們的每一條路徑都經過 `Laya` / `GameMgr` / `app.NetAgent` / `view.DesktopMgr` / `uiscript`，在 Unity 客戶端一律不存在，所以只會靜默失敗；注入腳本是 `forMainFrameOnly: false`，每個 iframe 都要 parse 一次，留著只有成本。同批移除的還有 `naki-core.js` 的 `__nakiAntiIdle`（改由 Swift 定期送 `.lq.Lobby.heatbeat`）、`__nakiEmojiAutoReply`，以及 `naki-websocket.js` 的 `interceptConsole`（零呼叫者）。

現存的主要 JS 全域面是：`__nakiCore`（base64／`sendToSwift`）、`__nakiWebSocket`（連線清單／`sendRaw`／`forceReconnect`／`isNakiSent`）、`__nakiHideNames`（authGame 暱稱等長覆寫；未記載於插件 API 的內部函式）、`__nakiHighlight`（WebGL draw hook）、`__nakiPlugins`（插件 runtime）、`__nakiPluginGrants`（Swift 注入的插件授權表）、`__nakiPluginsMayModifyOutbound`（L3 外送改寫總開關）、`__nakiRecommendations`（唯讀推薦通道）、`__nakiRecommendationContext`（推薦的對局脈絡）、`__nakiKeepAlive`（背景保活）、`__nakiHeap`（wasm heap 唯讀存取）。任何 `window.naki`、`NakiCoordinator`、`__nakiGameAPI`、`__nakiAutoPlay`、`__nakiRecommendHighlight`、`__nakiPlayerNames`、`__nakiDoraHook`、`__nakiAntiIdle`、`__nakiEmojiAutoReply` 都已不存在，probe 到的一定是 `undefined`。

### Envelope

```text
[type: 1 byte][msgId: 2 bytes little-endian][protobuf envelope]
```

- type `1`：NOTIFY
- type `2`：REQUEST
- type `3`：RESPONSE
- envelope field 1：method name
- envelope field 2：payload
- Naki 自送 request 使用 `60000–63999` msgId（插件 `64000–65500`），避免與遊戲低位遞增 id 衝突；Swift 端辨識 Naki 自送靠配發器登記，不看號段（遊戲自己的 id 跑久了也會進 60000+）

一般 `.lq.ActionPrototype` 收包會做 Liqi XOR decode；`syncGame`／`enterGame` response 內的 restore actions 已是 payload，不應再 XOR。

協定欄位的唯一 schema 來源是 [`docs/protocol/liqi.json`](protocol/liqi.json)。2026-10-17 起它由 `scripts/extract-liqi.py` 從雀魂官方 Unity 資源包抽出：入口 `https://game.maj-soul.com/1/`（productVersion 4.0.47）→ `assetbundles/clientBundleSettings/chs_t-release.json` → warehouse → `assetbundles/DXT/bundle_info_so.majset` → `Protol/*_pb.lua` 與 `proto_config.bytes`。格式仍是 protobufjs nested。內容含 1125 個頂層型別與 443 個 RPC，與 Akagi v3 的 `liqi.proto` 逐欄相同。SHA-256：

```text
fa234be58831ccfccf0bea108f5897f2f77f302df4a38a76e3b45f914436fa25
```

舊檔來自 CDN 的 `res/proto/liqi.json`，那是 Laya 時代的遺留檔，已不再更新。新舊差異摘要：RPC 439→443（+14 活動類、−10 amuletActivity*），型別 1319→1390，Naki 用到的欄位無變動；完整 diff 在本機 `.swfd/logs/liqi-refresh/`。`scripts/check-liqi-drift.sh` 以同一條管線重抽後比對。

### 連線選擇

- `.lq.FastTest.*` 對局 request 必須走 OPEN 的 `/game-gateway`。
- 大廳 request 走 OPEN 的 `/gateway`。
- 不能假設第一條 connection 就是正確連線，也不能寫死連線數。
- 選錯線常見結果是 code 6／method not found。

`sendRaw` 成功表示瀏覽器接受了資料。`LiqiActionSender` 在送出前登記這一次的等待者，依方法與編號核對 RESPONSE，避免重用舊紀錄。未帶錯誤、空的 `Error` 或明示 `code = 0` 都代表沒有伺服器錯誤。非零、截斷、型別錯誤與重複的錯誤欄位都不能當成受理。

還需要動作確認時，核對送出後第一個本人動作或局末。立直須匹配同包的宣言捨牌，副露核對動作與組合。和牌核對和牌者與自摸旗標。依[公開欄位說明](https://wikiwiki.jp/majsoul-api/%E3%83%87%E3%83%BC%E3%82%BF%E5%9E%8B%28A~G%29%E4%B8%80%E8%A6%A7%E3%81%AB%E3%82%83)，`ActionLiuJu.type = 1` 才表示九種九牌，其他流局的 0 號座位不能作為宣告證據。座位欄位省略時，和牌至少要有合法和牌張，九種九牌至少要有可辨識的手牌，才套用座位 0 的預設值。這些條件已用合成封包檢查，尚未比對真實結算。

### 牌局事件與寶牌順序

- `authGame` 必須在三或四人座位表中唯一找到帳號。`seat_list` 缺席或空白時才參考完整的 `players` 順序，省略欄位的帳號仍以 0 佔位。有明示座位表卻無法完整解碼時，不從其餘玩家猜本家。重新綁定座位會使舊動作的等待失效。綁定失敗就撤銷待回填的配桌資訊。
- 開局時自家是莊家須收到 14 張，前 13 張進 `tehais`，第 14 張另發自家 `tsumo`。自家是閒家須收到 13 張，`start_kyoku` 後補莊家 `tsumo("?")`。中途快照另走還原路徑，不能假設缺一筆莊家首摸。
- 每次開局與快照還原先清上一局的捨牌者、碰牌、未受理立直及延期寶牌。宣言打牌被和牌時取消 `reach_accepted`，同局同人重複受理只扣一次點數、加一次供託。
- `ActionAnGangAddGang` 和 `ActionBaBei` 的 `doras` 都是欄位 6。暗槓先發 `ankan`，新指示牌在補摸前揭示。大明槓或加槓時先補摸，在下一次捨牌、立直或拔北前揭示。若又發生槓，已收到的上一張指示牌先於新槓事件送入模型。若上一張到第二次補摸才送達，則在該次摸牌前補上，新的明槓或加槓指示牌仍然延後。依清單位置逐張發布，相同牌種可占不同位置。
- 即時吃碰槓要核對座位、來源、牌形和赤五。來源缺漏時只採用緊鄰且一致的捨牌。來源矛盾、張數不符或沒有足夠證據時，停止該局推論，等下次完整還原或新局。
- 局首被擋時，後續局內事件不送進舊 Bot。已綁定自家座位的和牌授權、即時自家回音和局末通知仍保留。一般重連保留封鎖，成功還原或開局才恢復。`syncGame` 歷史不作為本次送牌的回音。
- `syncGame` 或 `enterGame` 成功回覆的 `is_end` 會結束已綁定的對局，忽略附帶的還原動作。遲到的終局通知不會再產生一次 `end_game`。若伺服器拒絕該請求，不能用同包的終局旗標結案。

### 有副露的重連快照

- 重連歷史若在 `GameRestore`、動作封裝或動作內容被截斷，當次還原失敗，清除斷線前的可用操作。依賴快照時還要檢查快照、玩家與副露資料的完整性。不能把殘缺歷史的前半段套到舊的局面。
- `GameRestore.actions` 含 `ActionNewRound` 時只採還原動作。否則讀取 `GameSnapshot.players` 第 9 欄、`PlayerSnapshot.mings` 第 5 欄與 `Fulu` 的 `type`、`tile` 和 `from`。來源座位支援 packed 及逐筆編碼。
- 已在合成封包驗證的對照為 0 吃、1 碰、2 明槓、3 暗槓。逐組檢查牌形、同種牌數和來源座位。快照的四張明槓只能代表一組已公開的槓，不能還原當時是直接大明槓或先碰後加槓，也不重開搶槓窗口。
- 自家已有 `m` 組副露時，立手是 `13 − 3m` 張。如果有吃碰，輪到自家且多一張可能是剛吃碰待打，保留整手，等下一次真實捨牌才扣除。可辨識的摸牌只用來還原，不觸發出牌。
- 快照另保留 `index_player`、有提供時的 `left_tile_count`、`zhenting` 和各家牌河。`liqiposition` 只採計大於零且未超過河牌數的值。零與省略不能區分，不據此推斷立直。點數及供託沿用快照，不重扣立直棒。無法還原每一巡的全桌順序和摸切資訊。
- 無論有沒有副露，快照重建事件均不產生操作授權。當局不向雲端提交不完整牌序，錄影仍保留離線重播需要的快照欄位。
- 這些代碼與手牌排列仍待有副露的真實重連封包驗證。[本機協議定義](protocol/liqi.json)與[公開欄位表](https://protodoc.io/Cryolite/kanachan/lq)列出欄位和型別，沒有為 `Fulu.type` 定義列舉。

## Oplist 與動作

`OptionalOperationList` 是 server 提供的可用操作權威。Naki 將它存成帶 sequence、seat、source、context tile 的 snapshot。

目前 enum：

| type | 程式語意 | runtime 狀態 |
|------|----------|--------------|
| 1 | discard | 已有大量成功紀錄 |
| 2 | chi | 尚缺實際組合選擇驗收 |
| 3 | pon | 已見 `inputChiPengGang` → `ActionChiPengGang` |
| 4 | ankan | 未驗證 |
| 5 | minkan | 未驗證 |
| 6 | kakan | 未驗證 |
| 7 | riichi | 已有送出紀錄；完整 failure-path 仍未覆蓋 |
| 8 | tsumo | protocol 送出曾成功；「AI 想打牌時由 resolver 強制自摸」尚未端到端驗證 |
| 9 | ron | 已見 `inputOperation` payload `0809` → RESPONSE → `ActionHule` |
| 10 | kyushu | 未驗證 |
| 11 | babei | `080b`（只帶 type）在北早已在手時成功過（房 13364 三次），剛摸到的北（含嶺上）不被執行（房 30887、13364）。現送摸到北時 `moqie=true`（`080b2801`／在手維持 `080b`），**已 live 驗證**（房 99869：11/11 收到 ActionBaBei，剛摸 5、在手 6，含嶺上與立直後）；回音窗 1.5 秒 |

`LiqiOperationSnapshot.meldChoice` 將模型提供的 `consumed` 和 `pai` 對照對應操作內的 `combination`。保留紅五、重複張數與原始索引。精確牌組不符、同時多種槓卻沒有槓種、或粗分類仍對應多組不同候選，都不按第一項猜測。只有一種吃法且模型只提供粗變體時，保留既有的唯一候選退路。加槓只高亮手中的第四張。

以上已驗證合成候選的選擇及請求位元組。程式把 `index` 當成所選操作內從零起算的組合索引，暗槓和加槓沿用 `inputOperation`，沒有額外猜測 `tile`。原生客戶端在同種多選時是否另外帶 `tile`、伺服器如何解讀索引及回音是否一致，仍未驗證。

## 自動打牌決策

### Resolver 已做的事

OS 26+ 主路徑的 `AutoPlayDecisionResolver`：

- 沒有 snapshot 時 fail closed。
- snapshot seat 不符時不動作。
- snapshot 有自摸或榮和時，和牌凌駕 AI 推薦。
- 其他 AI 推薦必須存在於同一份 oplist。
- 送出前再比 sequence、seat、source、context tile，拒絕 stale decision。
- recommend mode 只呈現，off mode 不送。

自家摸牌的操作表只有暗槓或拔北時，若模型建議捨牌或過，用 `inputOperation` 取消選項。首選無法配對時，只有推薦序號確實相同才採用捨牌或過的次選。四麻已受理立直時，暗槓候選必須是剛摸到第四張且槓前後的聽牌集合一致，送出時仍須核對伺服器授權。逾時仍無推薦時，重試前逐次核對模式、座位、三麻來源、當前序號及推薦。一般副露的取消走 `inputChiPengGang`。可和牌、混合不明操作及已換批的授權不能走這個逾時取消分支。

四麻決策會檢查吃碰後能否合法捨牌、牌山是否已摸盡，以及桌上總槓數是否已達四槓。[雀魂規則](https://mahjongsoul.com/faq/)允許國士無雙搶暗槓，本機另核對聽牌與振聽。實際送出仍依伺服器當批授權。

推薦抵達後以操作表接收時間扣除已流逝的預算，避免模型耗時後再等一整段延遲。對局連線斷開時，即使大廳連線仍可用也走離線退避。

局間確認等待 `ActionNewRound`。初送與最多三批重送共用上限，每批最多六次嘗試。受理後等開局的時限預設為 6 秒。停用自動確認的時間不累積為告警，但切回自動不會重開嘗試額度。整批只遇到離線就保留預算。已發生失敗才斷線，仍算一次失敗批次。重複局末不會重新計算。新局已到但無法還原時，依序撤下前局確認，保留當局可驗證的和牌機會。沒有可用操作表仍可回報停滯。換頁及新對局撤銷尚未送出的續場動作。

[2026-12-27 的離線驗證](archive/notes/state-fixes-implementation-notes.md) 包含實際模型、合成 Liqi 封包、模擬雲端及失敗重試。線上行為仍須另驗。

### 為什麼曾經「能自摸卻不自摸」（歷史診斷，兩個 P0 已於 source 收斂，仍缺 live 驗證）

> 下面兩個漏洞與其後的手動工具風險，是 2026-08 的診斷。現況見 `CLAUDE.md`「自摸問題的 current truth」：入口閘門已開例外、`AutoPlayActionExecutor` 只有 `success == true` 才 `markHandled`，手動 `game_action(hora)` 無 snapshot 已改 fail-closed（2026-09-30）。文中的 `WebViewModel` 已不存在，其職責在 `AutoPlayEngine`。

當時的兩個 P0 漏洞：

1. **resolver 的入口仍被 recommendations gate 擋住。** `WebViewModel` 只有在 Mortal 產生非空推薦時才進自動動作；timer 在推薦空時只處理副露 pass。若 server oplist 有 type 8，但 Mortal 回空，resolver 根本不會被呼叫。
2. **hora 送出失敗仍會被當成已完成。** 外層呼叫送出後，只看 resolved action 是 `.hora` 就 log 成功並 `markHandled`；它沒有取得 `LiqiSendResult`。沒有 game-gateway、JS send 失敗或 server 拒絕時，機會仍可能被吃掉而不重試。

Legacy iOS 17–25 的第三個漏洞（完全沒走 resolver）已修，見 AUDIT §15.2；剩下的差異是 send 失敗不重試。

同一種「先消化、後確認」問題也出現在其他 failure path：空推薦的副露 pass 在 send 前就 `markHandled`；打牌牌字串轉換失敗或立直找不到捨牌時，也會在沒有 request 的情況下標記 snapshot。這些不直接解釋漏自摸，但會讓重試與 rollback 語意不可靠。

另有一條手動工具風險：MCP／HTTP `game_action` 使用 `action=hora` 且沒有 oplist snapshot 時，
`NakiGameAction` 目前會 fallback 成 tsumo，而不是 fail closed。這不是自動 resolver 路徑，但同樣應改成缺權威資料就拒絕。

Mode 語意（2026-08-02 收斂）：`.off` 同時關掉自動送出與顯示——`DecisionSidebar` 顯示 `RecommendationsDisabledView`（「推薦顯示已關閉」），
`WebSession.syncHighlight` 推空推薦並送 `__nakiHighlight.clear()`（`GameHighlightScript` 只剩 `clear`；推薦發布腳本由 `WebSession.recommendationScript` 組）。AI 仍在背景推論（刻意保留：否則切回 `.recommend` 是一片空白），
`/bot/status` 的 recommendations 也照舊為真。「關閉 = 不顯示、不送出」是目前程式事實；
「關閉 = AI 也不算」**不是**。畫面上真的清空未 live 驗證。

### 正確調整方向

優先順序應是：

1. **由新 oplist 驅動決策。** snapshot 一到就先檢查 `horaOperation`；不應等待 AI recommendation。
2. **讓送出回傳結果。** `executeAutoPlayAction` 回傳 `LiqiSendResult`；只有確認 WebSocket send 成功，最好再確認同 msgId RESPONSE／權威 action 後，才 `markHandled`。
3. **失敗保留 pending 並重試。** 加上 bounded retry、sequence guard 與清楚 log；不能把「函式被呼叫」當成功。
4. ~~把 Legacy 收斂到同一個 resolver／sender。~~ 已完成（AUDIT §15.2），但未 live 驗證。
5. **加整合與 live 驗收。** 至少覆蓋：`[discard,riichi,tsumo] + AI discard`、空推薦 + tsumo、send failure、server reject、stale snapshot、recommend/off 絕不送。

## MortalSwift 與模型

### 真正的版本狀態

Xcode 使用 `upToNextMinorVersion`，最低版本為 `0.6.0`，允許 `[0.6.0, 0.7.0)`。四麻的 `YonmaInference` 用套件公開的 `PlayerState`、`ObsEncoder`、`ActionDecoder` 與 bundled 模型。宣言牌試算只暫時改動編碼所需的欄位，計算模型前已經還原。吃碰後可從當前局面取得捨牌推薦。自家大明槓等待補摸，他家加槓依振聽、聽牌及目標玩家開啟搶槓。三麻使用同套件的 `AkagiSanma`。

真正決定 revision 的是已提交的 `Package.resolved`（2026-08-02 起不再被 `.gitignore` 排除）：

```text
MortalSwift 0.6.0
revision da7238c28d18a42c3d065435ac66c68b404c0b02
```

`Package.resolved` 現在解到 `0.6.0`／`da7238c…`（2026-08-02 時 remote 最高 tag 還是 `v0.5.1`／`78b048e…`；`Package.resolved` 已解到 0.6.0 代表該 tag 現在可解析，remote 最高 tag **未重查**）。這不代表模型權重最新或最強。

lockfile 進版控後，clean clone 會固定在同一 revision（2026-08-02 以 `78b048e` 機械驗過 clone → `-resolvePackageDependencies` → `build`；0.5.2、0.6.0 未重做這個 clean-clone 驗證）。代價是**改 requirement 或跑 `-resolvePackageDependencies` 之後，要把重寫的 `Package.resolved` 一起 commit**。

0.5.2 移除 `PlayerState` 的 `isAllLast`／`isWRiichi`／`kansOnBoard`／`dorasOwned`／`dorasSeen`／`atIppatsu`，Naki 全都沒用到。

### 0.5.x 驗證了什麼

MortalSwift test target 用 libriichi v4 當 oracle。兩套固定 MJAI 劇本會把每個需要決策的 snapshot 同時餵給兩邊，逐格比對：

- observation：固定 `1012 × 34`
- action mask：46 actions
- `knownUnportedChannels`：目前為空
- Debug 與 Release 各 47 tests：通過，測試輸出為 observation mismatch 0、mask parity pass

這只證明內建劇本所覆蓋的 snapshots 一致，不是所有牌局狀態的形式證明。

### 為什麼不能叫「最新最強模型」

- MortalSwift 0.5.0 更新的是 encoder、和牌／期望值相關邏輯與 parity，不是重新訓練權重；0.5.1 只多了 `inferCurrentState` 與 parity 測試（`git diff v0.5.0 v0.5.1` 僅動 README、版本常數、`NativeMortalBot.swift`、`ObsParityTests.swift`）。
- bundled `mortal.mlmodelc` 在 0.3.0、0.4.0、0.5.0、0.5.1 的 blobs 相同（0.5.2 未重比對）。
- Naki 沒有千局級牌力、順位、和率、放銃率或相對基準 benchmark。
- 現有 obvious-discard sanity test 不能代表實戰強度。

所以能說的是：「Naki 目前使用已完成這批 encoder parity 修正的 MortalSwift（現為 0.6.0）」；不能說「模型已升成最新最強」。

### 三麻

`is3P` 時 `NativeBotController` 建的是 `CloudBot(local: nil, …)`，bundled 四麻模型不會建構（2026-08-05）；本地沒有 sanma constructor、775×34 encoder 或專用權重。雲端不可用時那一手無推薦。三麻推薦在結構上未驗證，不應用於品質判斷。

## Unity 遊戲內高亮

現行高亮不是 Laya material，也不是螢幕座標推算。`naki-core.js` 攔截 WebGL2 `drawElements`：

1. 只看 `count === 6` 的 quad draw。
2. 從 `_MainTex_ST` UV 解出牌種與牌號。
3. 若牌名在 Swift 傳入的 target set，暫時覆寫 `_Tint` 或 `_Color`。
4. draw 完立即還原 uniform。

Swift 端目前**不再**自己呼叫 `window.__nakiHighlight.set(...)`：內建自動染色已於 2026-08-10（`c0b7564`）移交插件，`WebSession.syncHighlight` 只發布 `__nakiRecommendations` 並在 `.off` 時 `clear()`。以下是 `GameHighlightScript.make` 參考實作當時的行為（歷史）：
目前工作樹會把第一推薦牌設為綠色，並把其餘手牌 identity 以帶 alpha 的灰色調淡；
`naki-core.js` 也把字牌 UV 索引改為 `round(u × 10)`。這兩項是 current source candidate，尚未完成 screenshot／實戰視覺驗收。

live `state()` 的 tinted counter 持續增加，能證明 hook 與染色分支有執行；不能證明視覺命中正確。現有限制：

- target 以牌名為 key，同名牌會一起染。
- 只攔 WebGL2 `drawElements` 與特定 quad signature。
- 同 UV 的非手牌 draw 可能誤染。
- popup／動作按鈕用頻率 heuristic，不是穩定 identity。
- 帶 alpha 的「其餘手牌調淡」與字牌 UV 修正仍是未提交、未做視覺回歸的工作樹變更。
- 沒有 JS 自動測試或 screenshot-based 驗收。

MCP 已沒有手動高亮工具：6 個 `highlight_*` 舊 API 於 2026-08-02 移除（呼叫回 `Unknown tool`）。
內建自動染色已移交插件（`c0b7564`）。Swift 發布推薦後只接納當次渲染器回報的有效目標。動作文字、過期回覆與調暗的背景牌都排除。實際染色仍須在 WebGL 畫面驗證。

## 客戶端資源與配置表

live Naki 取得：

```text
version.json                    0.11.252.w
res/proto/liqi.json prefix      v0.11.243.w（Laya 遺留檔，已不是 schema 基準）
res/proto/config.proto prefix   v0.10.1.w
res/config/lqc.lqbin prefix     v0.11.252.w
```

正確 URL 公式是：

```text
/1/<prefix>/<path>
```

`prefix` 已含前導 `v`，不可再補一個 `v`。

2026-08-01 依這份 live manifest fresh download 並用 repo 工具解析：

| 資源 | bytes | SHA-256 |
|------|------:|---------|
| `config.proto` | 855 | `7291c02850e0eebd913a585e123355fad04f06d44c2c5388a923328ba4d07873` |
| `lqc.lqbin` | 17,483,020 | `a5959513fa31d3b5297d2dda400c86c0eacbdb4adad461b583439d7f673c9086` |

解析結果仍是 41 tables、263 sheets、119,289 rows。詳細 current-only 表格見 [majsoul-config-tables.md](majsoul-config-tables.md)。

## Debug／MCP 現況

Debug server 只綁 loopback，HTTP 與 MCP 共用 port 8765。2026-10-13 靜態註冊 40 個工具（live 數字請現查 `tools/list`）：

| 類別 | 數量 |
|------|-----:|
| 系統 | 6 |
| Bot | 7 |
| 遊戲狀態／動作（含局間確認、投票結束） | 8 |
| JavaScript | 1 |
| 大廳（含統一匹配） | 8 |
| 防閒置 | 1 |
| 友人房 | 7 |
| 表情 | 2 |

`detect`、`explore`、座標 click／calibrate、`ui_names_*`、`lobby_navigate` 等舊工具不存在。完整列表見 [mcp-server-guide.md](mcp-server-guide.md)。

## 目前已知風險

| 優先級 | 風險 | 驗證狀態 |
|--------|------|----------|
| 已處理 | tsumo snapshot 可能因推薦空而沒進 resolver | source 已收斂，注入式 fixture 覆蓋；尚缺 live 對局 |
| 已處理 | hora send 失敗仍被 mark handled | source 已收斂（成功才 `markHandled`，bounded retry），fixture 覆蓋；尚缺 live failure |
| 已處理 | Legacy iOS 已接上 resolver（AUDIT §15.2） | source 已確認；未 live 驗證 |
| 已處理 | 手動 `game_action(hora)` 無 snapshot 時會猜 tsumo | 已改 fail-closed（`GameTools.swift`）；單測覆蓋，live 未驗證 |
| 已處理 | off mode 的顯示閘門（`DecisionSidebar` + `WebSession.syncHighlight`） | source 與單測已確認；畫面未 live 驗證 |
| 已處理 | 無效的捨牌、立直、副露或取消會提早消化操作表 | 無法組成請求即保留操作表，成功才標記原批次，失敗與換批有模擬測試，線上未驗證 |
| 待驗證 | Mushin 四麻 HTTP 422 | 已驗證開局首摸、寶牌時序及自家大明槓後的詢問次數。缺少原始失敗請求與服務端判定，無法確認線上根因 |
| 已處理 | 三麻使用四麻模型 | 已改本地 Akagi 三麻＋雲端 3p（原為雲端-only，D23 取代）；三麻 live 已驗（2026-10-09 三局，`.swfd/logs/s3-live-{4,5,6}`） |
| 已處理 | Package.resolved 已納入版本控制、requirement 下界隨升級調整（現為 0.6.0） | 0.5.1 時 clean clone → resolve → build 已機械驗過（`78b048e`）；0.5.2、0.6.0 未重做 |
| 已處理 | 3 組無效設定已從 UI 移除；隱藏玩家名稱曾改以協定層重做（AUDIT §15.3），2026-08-10（`c0b7564`）內建功能已移除，`__nakiHideNames` 只剩 JS 函式（未記載於插件 API 的內部函式，有 node 回歸測試）| 歷史紀錄；當時協定層改寫只有合成 frame 測試，未 live 驗證 |
| P1 | WebGL highlighter 可能誤染／重複染 | hook 執行已確認；視覺正確性未驗證 |
| 已處理 | Liqi generic protobuf tag 只讀一 byte，field > 31 會錯 | `parseProtobufBlocks` 的 tag 是 varint（`LiqiEnvelope.swift:165-176`）；此列為過期紀錄 |
| P2 | AI 實戰強度未知 | 沒有 benchmark，未驗證 |

## 驗收邊界

已驗證：

- Unity 客戶端、canvas、Laya 缺席、WebSocket 與 WebGL hook 的 live 存在性。
- live Debug API 與 42-tool MCP registry。
- 當前 `liqi.json` 與官方資源包 4.0.47 重抽結果逐位元組相同（2026-10-17，`scripts/check-liqi-drift.sh`）。
- 當前 config 資源 fresh download／hash／解析統計。
- MortalSwift parity fixtures 與 Naki resolver／builder 單元測試。
- runtime 榮和、碰與一般 discard／pass 的協定鏈。

未驗證：

- 使用者回報的核心情境：server 有 tsumo、AI 想 discard 時，最新版整合能否每次成功 override 並收到 `ActionHule`。
- 空 recommendation + tsumo。
- send failure／server reject／中斷後 retry 與 cleanup。
- Legacy iOS 實機完整對局。
- chi variants、赤五 combination、三種槓。
- WebGL 高亮是否視覺上每次命中正確牌與正確動作按鈕。
- AI 相對其他模型或版本的實戰強度。
