//
//  naki-plugins.js
//  Naki
//
//  第三方插件的 hook 執行環境（bundled 模組，apiVersion: 1）。
//  契約見 docs/plugin-api-v1.md 與 docs/plugin-system-design.md §7。
//
//  載入順序：naki-core → naki-websocket → naki-plugins（本檔）。
//  本檔提供 window.__nakiPlugins.register / dispatch。
//  第三方插件的原始碼與授權（grants）由 Swift 端經「第二個 WKUserScript」注入：
//    window.__nakiPluginGrants = { id: {...} };   // 先設
//    window.__nakiPlugins.register({ id, onReceive, ... });   // 插件自己呼叫
//
//  observe 唯讀；rewriteReceive → ctx.replace（等長就地改寫；另宣告 reshapeReceive 才可長度不等整包換掉，Phase 4 草案；isNaki 流量不給）、
//  dropReceive → ctx.drop（只限 NOTIFY，受 L3 總開關把關；Phase 4 草案，docs/archive/plan/plugin-v2-phase4.md）、
//  rewriteSend → send 方向的 ctx.replace（可改長度與 method，受 L3 總開關把關；v2 草案，docs/archive/plan/plugin-v2.md §B）、
//  injectSend → ctx.sendRequest（受 L3 總開關把關）。
//  送出守衛（manifest sendGuard，docs/archive/plan/plugin-v2-b2.md）：守衛方法 fail-closed，插件污染後持續到頁面重載。
//
(function () {
    'use strict';

    if (window.__nakiPluginsLoaded) {
        return;
    }
    window.__nakiPluginsLoaded = true;

    var sendToSwift = (window.__nakiCore && window.__nakiCore.sendToSwift)
        || window.__nakiSendToSwift
        || function () {};
    // envelope 解析與 naki-websocket 共用 naki-core 那一份；缺了就不派發（fail-open）
    var parseEnvelope = (window.__nakiCore && window.__nakiCore.parseEnvelope)
        || function () { return null; };

    // 宿主快照用的原生入口，載入時保存。set 的來源是 typed array 時只讀內部槽；length 用 %TypedArray% 原型上的 getter
    // 以 .call 讀，實例上的自有屬性遮蔽不到。slice 會讀 constructor（species），只用在插件碰不到的陣列上
    var U8 = Uint8Array, u8set = Uint8Array.prototype.set, u8slice = Uint8Array.prototype.slice;
    var taLength = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), 'length').get;
    function hostCopy(b) {
        var c = new U8(taLength.call(b));
        u8set.call(c, b);
        return c;
    }

    var TYPE_NOTIFY = 1;
    var TYPE_REQUEST = 2;
    var TYPE_RESPONSE = 3;

    // manifest 是權威。grants 由 Swift 注入，插件在 JS 裡自稱什麼一律不算數。
    // 但這是「防誤用、不防惡意插件」：grants 與總開關 `__nakiPluginsMayModifyOutbound` 都是同一個 realm 裡
    // 可寫的全域變數，惡意插件能直接改寫（見 docs/plugin-api-v1.md §8）。
    // 形狀：{ id: { capabilities:[String], methods:[String], priority:Number,
    //              observeNakiTraffic:Bool, settings:Object } }
    function grantFor(id) {
        var g = window.__nakiPluginGrants;
        return (g && Object.prototype.hasOwnProperty.call(g, id)) ? g[id] : null;
    }

    // 已註冊插件：id -> { spec, grant }
    var registry = new Map();
    // 註冊實例代號與污染版本：守衛的放行只對「放行當時的那個實例、那個污染版本」有效（第八輪第 1 條）
    var registerSeq = 0, taintVersions = new Map();
    function versionOf(id) { return taintVersions.get(id) || 0; }
    // 連續失敗計數：id -> { hook名: Number }（同一個 hook 連續達上限才自動停用；
    // 別的 hook 成功不能沖掉它，否則永遠拋錯的 onReceive 會被正常的 onRecommendations 蓋掉）
    var failures = new Map();
    var FAILURE_LIMIT = 10;
    var diagnostics = { dispatches: 0, parsed: 0, hooks: 0, lastMethod: null,
        recommendationUpdates: 0, recommendationHooks: 0, lastError: null };
    function cleanup(entry) {
        if (!entry || typeof entry.spec.onDisable !== 'function') return;
        try { entry.spec.onDisable({ log: function (msg) { pluginLog(entry.id, msg); } }); }
        catch (e) { pluginLog(entry.id, 'cleanup failed: ' + e.message); }
    }
    // 自己維護的 (連線, msgId) -> method（只為 RESPONSE 對回；與 nicknameMask 各一份，刻意隔離）。
    // RESPONSE 只回到送出它的那條連線，所以一律以連線＋msgId 為鍵（審查第三輪第 2 條）。
    var pendingMethods = new Map();
    function msgKey(socketId, msgId) { return socketId + ':' + msgId; }
    var PENDING_LIMIT = 256;

    // ---- L3 送出側（injectSend，§7.6/§7.7b）----
    // 插件注入用 msgId 區段 64000–65500（Naki 自送收窄為 60000–63999）。
    // 遊戲計數器會進這個號段（pair-source）：輪用時跳過未答的注入、各連線未答的遊戲請求，以及各連線遊戲最後號碼之後 GAME_AHEAD 個。
    // 遊戲請求另記，不靠 pendingMethods（零消耗者不登記、FIFO 會淘汰）：不論有沒有插件都記。遊戲＝沒有 sendRaw 送出者，
    // 不看 D22 身分。記帳分兩段：派發一進入就保留號碼（同步 hook 內的注入要避開，第四輪第 15 條），判決外送後才提交進未答容量；
    // 提交後 failSafe 或底層 send 失敗時，只撤回這筆送出交易的增量（第五輪第 19、20 條，第六輪第 24 條）。沒被注入登記認領的 RESPONSE 才消耗（第三輪第 8、12 條）。
    // 每連線未答上限 GAME_INFLIGHT_LIMIT，超過就失準，該連線關閉前一律拒發（msgid_busy）；不可用號碼占滿號段也回 msgid_busy。
    // 遊戲以 Blob 送出的連線，號碼在送出當下不可知：標成不可信直到關閉，任一連線不可信就回 msgid_busy。
    // Blob 送出展開後照常派發，但不進遊戲記帳（第七輪主線裁決；live 未見遊戲 Blob 送出，Unity 走 TypedArray）
    var PLUGIN_MSGID_FIRST = 64000, PLUGIN_MSGID_LAST = 65500, GAME_AHEAD = 256, GAME_INFLIGHT_LIMIT = 256;
    var pluginMsgId = PLUGIN_MSGID_FIRST;
    var gameSends = new Map();   // socketId -> { last, inflight: Map(msgId -> 提交序號), lost, version }
    var gameDispatching = [];    // 派發中的遊戲請求 { msgId }
    // 可消耗紀錄（遊戲未答、配對、注入登記、歧義鍵）與 D22 登記共用 naki-websocket 的遞增序號（第九輪）。
    // 延後派發的 RESPONSE 帶抵達時的水位；比水位新的紀錄屬於之後才送出的同號請求，不歸它
    var localSeq = 0;
    function nextSeq() { var ws = window.__nakiWebSocket; return ws && ws.nextSeq ? ws.nextSeq() : ++localSeq; }
    function newerThan(watermark, seq) { return watermark != null && seq > watermark; }
    var openCommits = new Set();   // 送出交易還沒結束的提交紀錄：撤回資料只活在交易期間，未答表只存序號（第六輪第 23 條）
    var untrustedSockets = new Set();   // 遊戲送過 Blob 的連線
    // 接收不可信：接收 Blob 讀取失敗或接收佇列溢出的連線。讀不到不等於未匹配，之後的回應無法確定歸屬，
    // 所以回應一律只觀察（不認領注入、不進一般鏈、不給改寫），配對與未答照常消耗，直到關閉（pair-source 第十一輪第 39、42 條）
    var recvLostSockets = new Set();
    // 遊戲用掉的最後號碼。本地結局（守衛本地錯誤、respondLocally）不上 wire、不記未答，但遊戲計數器已經用掉這個號碼，
    // 避號視窗要跟著前進（inject-receive 裁決 a，修 pair-source 遺留缺口）。
    // 依遊戲進入送出的順序更新，不比號碼大小（環繞）：重入的較新送出先結案，外層較早的交易之後才結案也不倒退（第二輪第 5 條）
    var gameOrder = 0;
    function orderOf(tx) { return tx ? tx.order || (tx.order = ++gameOrder) : ++gameOrder; }
    function gameLast(socketId, msgId, order) {
        var g = gameSends.get(socketId);
        if (!g) gameSends.set(socketId, g = { last: msgId, lastOrder: 0, inflight: new Map(), lost: false, version: 0 });
        if (order >= g.lastOrder) { g.last = msgId; g.lastOrder = order; }
        return g;
    }
    // 本地回應（守衛擋下、respondLocally）交付前，它的號碼另行保留：遊戲還在等這個號碼，注入不得配發，但不算伺服器未答（第二輪第 4 條）。
    // 保留以送出交易為單位（第四輪第 1、2 條）：respondLocally 接受當下就建立並計入上限，之後守衛擋下、本地成功、failSafe 再結案都沿用同一筆；
    // 交付（localResponse）、排程失敗（localDropped）、沒有回應可交付、連線關閉時移出。每筆交易至多一筆，移出後不再建立，重複釋放無作用。
    // 每連線上限 LOCAL_PENDING_LIMIT 只限 respondLocally（滿了回 local_busy，不淘汰）；守衛擋下是強制結局，一律保留（第三輪第 4 條）
    var localHolds = new Set(), LOCAL_PENDING_LIMIT = 256;
    function localCount(socketId) {
        var n = 0;
        localHolds.forEach(function (h) { if (h.socketId === socketId) n++; });
        return n;
    }
    function holdLocal(tx, socketId, msgId) {
        if (tx && tx.hold !== undefined) return tx.hold;
        var h = msgId == null ? null : { socketId: socketId, msgId: msgId };
        if (h) localHolds.add(h);
        if (tx) tx.hold = h;
        return h;
    }
    function releaseLocal(h) { if (h) localHolds.delete(h); }
    // 提交回傳這筆的增量：自己的 msgId（及它取代的先前提交序號）、造成的淘汰與失準、提交後的版本
    function gameSent(socketId, msgId, order) {
        var g = gameLast(socketId, msgId, order);
        var c = { socketId: socketId, g: g, msgId: msgId, seq: nextSeq(), prev: g.inflight.get(msgId), evicted: null, lostSet: false };
        g.inflight.delete(msgId);
        g.inflight.set(msgId, c.seq);
        if (g.inflight.size > GAME_INFLIGHT_LIMIT) {
            c.evicted = g.inflight.entries().next().value;
            g.inflight.delete(c.evicted[0]);
            c.lostSet = !g.lost;
            g.lost = true;
        }
        c.version = ++g.version;
        return c;
    }
    // 已被進行中交易暫時淘汰的號碼收到回答：作廢那筆淘汰，撤回時不放回（第六輪第 22 條）
    function gameDone(socketId, msgId, watermark) {
        var g = gameSends.get(socketId);
        if (!g) return;
        if (g.inflight.has(msgId)) {
            if (newerThan(watermark, g.inflight.get(msgId))) return;
            g.inflight.delete(msgId);
            g.version++;
            return;
        }
        openCommits.forEach(function (c) { if (c.g === g && c.evicted && c.evicted[0] === msgId && !newerThan(watermark, c.evicted[1])) c.evicted = null; });
    }
    // 撤回只動自己：msgId 仍是這筆提交的才移除（先前提交放回，排到最新，不恢復原 FIFO 位置）。
    // 之後表有變動（版本不符）就不回復淘汰與失準，寧可保守失準
    function revertGameSend(c) {
        if (!c || !openCommits.delete(c) || gameSends.get(c.socketId) !== c.g) return;
        var g = c.g, clean = g.version === c.version;
        if (g.inflight.get(c.msgId) === c.seq) { g.inflight.delete(c.msgId); if (c.prev !== undefined) g.inflight.set(c.msgId, c.prev); }
        if (clean && c.evicted) g.inflight = new Map([c.evicted].concat(Array.from(g.inflight)));
        if (clean && c.lostSet) g.lost = false;
        g.version++;
    }
    function requestMsgId(b) { return b && b.length >= 3 && b[0] === TYPE_REQUEST ? b[1] | (b[2] << 8) : null; }
    // 提交掛到這筆送出交易上（只在 ws.send 同步期間發生；Blob 的延後派發不提交）
    function commitGameSend(tx, socketId, b) {
        var id = requestMsgId(b), c = id == null ? null : gameSent(socketId, id, orderOf(tx));
        if (!c || !tx) return;
        tx.commit = c;
        openCommits.add(c);
    }
    function nextPluginMsgId() {
        var busy = new Set(), lasts = [], lost = false;
        injectedMsgIds.forEach(function (v, k) { busy.add(Number(k.slice(k.lastIndexOf(':') + 1))); });
        localHolds.forEach(function (h) { busy.add(h.msgId); });
        gameSends.forEach(function (g) { lost = lost || g.lost; lasts.push(g.last); g.inflight.forEach(function (c, id) { busy.add(id); }); });
        gameDispatching.forEach(function (d) { busy.add(d.msgId); lasts.push(d.msgId); });
        if (lost || untrustedSockets.size) return null;
        for (var n = PLUGIN_MSGID_LAST - PLUGIN_MSGID_FIRST + 1; n > 0; n--) {
            var v = pluginMsgId;
            pluginMsgId = (v >= PLUGIN_MSGID_LAST) ? PLUGIN_MSGID_FIRST : (v + 1);
            if (!busy.has(v) && !lasts.some(function (last) { var a = (v - last + 65536) % 65536; return a > 0 && a <= GAME_AHEAD; })) return v;
        }
        return null;
    }
    // 插件注入的 (連線, msgId) -> 交易代號 { id: 發起插件, method }（回應路由，§7.7b）。注入的配對只存這裡，不進 pendingMethods。
    // 代號由 sendRequest 配發、經 sendRaw 綁在送進 ws.send 的 buffer 上，派發時以 raw.sender 帶回；來源只看代號（pair-source 第三輪）
    var injectedMsgIds = new Map(), liveTokens = new WeakSet();
    // sendRequest 呼叫 sendRaw 期間的注入內容：只給守衛用。相同 bytes 的重入派發照 Deviation 11 一併做注入退回判定（兩筆都擋），
    // 但配對來源仍看代號，遊戲那筆照常登記（第二輪第 13 條）
    var injecting = null;
    // 注入與遊戲同鍵都在等的 (連線, msgId)：哪一則回應是誰的只能靠順序，下一則回應只給 Naki observer 看、不給改寫。
    // 容量滿時不忘記：改標整條連線全部歧義，直到連線關閉（第三輪第 11 條）
    // 標記記的是它保護的遊戲配對世代（該配對的序號），不是建立當下的新序號：延後回應以配對世代比水位（第十輪第 37 條）
    var ambiguousPairs = new Map(), ambiguousSockets = new Set();   // 鍵 -> 所保護配對的序號
    function markAmbiguous(socketId, key) {
        if (ambiguousSockets.has(String(socketId))) return;
        ambiguousPairs.set(key, pendingMethods.get(key).seq);
        if (ambiguousPairs.size <= PENDING_LIMIT) return;
        ambiguousPairs.forEach(function (s, k) { ambiguousSockets.add(k.slice(0, k.lastIndexOf(':'))); });
        ambiguousPairs.clear();
        ambiguousSockets.forEach(function (id) { degrade(Number(id), 'ambiguity_overflow'); });
    }
    // 延後回應只消耗抵達前就有的歧義鍵；整條連線的歧義不消耗，一律算歧義（保守）
    function consumeAmbiguous(socketId, key, watermark) {
        var s = ambiguousPairs.get(key);
        if (s !== undefined && !newerThan(watermark, s)) { ambiguousPairs.delete(key); return true; }
        return ambiguousSockets.has(String(socketId));
    }
    // 注入的回應已無法確定（接收不可信，或登記被淘汰）：以 response_lost、空 bytes、原因交回發起插件
    function injectionLost(socketId, msgId, injection, reason) {
        var origin = registry.get(injection.id);
        if (!origin || typeof origin.spec.onInjectResponse !== 'function') return;
        var rctx = makeCtx({ direction: 'receive', wsId: socketId, url: '', bytes: new Uint8Array(0), mutable: false },
            { type: TYPE_RESPONSE, msgId: msgId, method: injection.method, payload: null }, injection.method, true, origin);
        rctx.inResponseTo = msgId;
        rctx.timedOut = false;
        rctx.error = 'response_lost';
        rctx.reason = reason;
        try { origin.spec.onInjectResponse(rctx); noteSuccess(origin, 'onInjectResponse'); }
        catch (e) { noteFailure(origin, 'onInjectResponse', e); }
    }
    // 同鍵注入登記；延後回應只認抵達前就有的
    function injectionFor(key, watermark) {
        if (key != null && recvLostSockets.has(key.slice(0, key.lastIndexOf(':')))) return undefined;   // 接收不可信的連線不認領（第十二輪第 43 條防線）
        var token = key != null ? injectedMsgIds.get(key) : undefined;
        return token !== undefined && !newerThan(watermark, token.seq) ? token : undefined;
    }
    // 同鍵配對也在等（延後回應只看抵達前就有的）
    function pairWaiting(key, watermark) { var p = pendingMethods.get(key); return !!p && !newerThan(watermark, p.seq); }

    // 連線角色由協定握手鎖定，URL 不參與（審查第四輪第 1 條）：每條連線第一個請求是 .lq.Route.requestConnection，
    // 第二個才揭露角色（大廳 oauth2Login／prepareLogin，對局 authGame；live 2026-10-17）。
    // 第一個 .lq.Lobby.* 請求 ⇒ lobby，第一個 .lq.FastTest.* ⇒ game，.lq.Route.* 不改；鎖定後不變，關閉才清。
    // 只有 lobby 進守衛。守衛方法都是 .lq.Lobby.*，而它本身就會先鎖定 lobby，所以未定角色的空窗漏不出守衛方法。
    // 角色只存在本閉包，插件改不到；守衛查找壞掉（grant 可被插件改）不影響角色判定。
    var roles = new Map();
    function lockRole(socketId, env) {
        if (!env || env.type !== TYPE_REQUEST || typeof env.method !== 'string' || roles.has(socketId)) return;
        if (env.method.indexOf('.lq.Lobby.') === 0) roles.set(socketId, 'lobby');
        else if (isFastTest(env)) roles.set(socketId, 'game');
    }
    function isLobby(socketId) { return roles.get(socketId) === 'lobby'; }
    function isFastTest(env) { return !!env && typeof env.method === 'string' && env.method.indexOf('.lq.FastTest.') === 0; }
    function isGuardable(bytes) {
        var env = parseEnvelope(bytes);
        return !!env && GUARDABLE_METHODS.indexOf(env.method) !== -1;
    }

    // ---- 送出守衛（N1／N2，docs/archive/plan/plugin-v2-b2.md §3–§4）----
    // 已污染：插件 id -> 守衛方法 Set。只增不減，活在本閉包裡：disable、setGrant、自動停用、熱重載都碰不到，
    // 頁面重載（本檔重跑）才清空。不受 L3 總開關限制。
    var tainted = new Map();
    var guardLog = [];
    var GUARD_LOG_LIMIT = 256;
    // 守衛擋下時合成的 Error.code。選擇依據見設計 §3.4；遊戲端怎麼顯示未驗證（需 live）。
    var GUARD_ERROR_CODE = 6;
    // 可宣告為守衛的方法：回應型別 field 1 已確認是 Error（docs/protocol/liqi.json），合成的錯誤回應才合型別。
    // PV2-C 把 schema 打包進 App 後改成載入時依 schema 檢查。
    var GUARDABLE_METHODS = [
        'changeCharacterSkin', 'changeMainCharacter', 'changeAvatar', 'useTitle', 'setRandomCharacter',
        'updateCharacterSort', 'setHiddenCharacter', 'changeCharacterView', 'changeCommonView', 'saveCommonViews',
        'useCommonView', 'setLoadingImage', 'sendGiftToCharacter', 'upgradeCharacter', 'addFinishedEnding',
        'receiveEndingReward', 'receiveCharacterRewards', 'mmoActivitySetCharacter', 'mmoActivitySetTeamMember'
    ].map(function (m) { return '.lq.Lobby.' + m; });

    // injectReceive／respondLocally 的上限是啟發式，未以 live 量測（inject-receive 裁決 b）。宿主接收端沒有既有的位元組上限可對齊，取 1 MiB
    var SYNTHETIC_MAX_BYTES = 1048576, INJECT_RECEIVE_MAX_PENDING = 32;
    // hook 執行中的 ctx：respondLocally 只在 hook 同步期間有效，返回後呼叫回 too_late
    var openCtx = new WeakSet();
    function callHook(fn, ctx) {
        openCtx.add(ctx);
        try { return fn(ctx); } finally { openCtx.delete(ctx); }
    }

    // ---- 連線退化事件（Astra pair-source 第十二輪第 46 條，inject-receive §3）----
    // 觸發點只記入 pendingDegraded，在新的 task（setTimeout 0）交付：當下堆疊上沒有任何插件回呼，也不在送出判決與上 wire 之間
    // （第二輪第 3、8 條；插件程式碼的進入點含 getter、toString、thenable，無法逐一計深度，所以以 task 邊界為排空點）。
    // 每個 (連線, reason) 只發一次，連線關閉時清除；恢復方式是該連線關閉後重連（與 response_lost 一致），變長鎖死要重載頁面
    var DEGRADED = {
        receive_blob_failed: ['connection', ['responses_observe_only', 'notify_observe_only', 'injections_refused'], 'reconnect'],
        receive_queue_overflow: ['connection', ['responses_observe_only', 'notify_observe_only', 'injections_refused'], 'reconnect'],
        send_blob: ['page', ['injections_refused'], 'reconnect'],
        send_inflight_overflow: ['page', ['injections_refused'], 'reconnect'],
        ambiguity_overflow: ['connection', ['responses_observe_only'], 'reconnect'],
        reshape_locked: ['page', ['reshape_disabled'], 'reload']
    };
    var degradedSeen = new Set(), pendingDegraded = [], degradeScheduled = false;
    function degrade(socketId, reason) {
        var key = socketId + ':' + reason;
        // 去重只管入隊；同 key 再觸發仍會喚醒先前排程失敗、還在等的事件（第五輪第 1 條）
        if (!degradedSeen.has(key)) {
            degradedSeen.add(key);
            var ws = window.__nakiWebSocket, conn = null;
            try { conn = ws && ws.getConnections ? ws.getConnections().filter(function (c) { return c.id === socketId; })[0] : null; }
            catch (e) { conn = null; }
            var d = DEGRADED[reason];
            pendingDegraded.push({ socketId: socketId, url: conn ? conn.url : '', reason: reason, scope: d[0], effects: d[1], recovery: d[2], at: Date.now() });
        }
        if (degradeScheduled || !pendingDegraded.length) return;
        // 排程成功才記已排；失敗不拋進觸發點、不主動重試，事件留在 pendingDegraded，下一次退化觸發時一併交付（第四輪第 3 條）
        try { setTimeout(deliverDegraded, 0); degradeScheduled = true; } catch (e) { /* 留待下次觸發 */ }
    }
    // 只交付本輪快照：回呼內新觸發的退化排到下一個 task（第三輪第 2 條）。hook 的取得與呼叫一起隔離、只讀一次，
    // 單一插件失敗（含 getter 拋錯）只記它自己的失敗，不中斷其他插件與同批其他事件（第三輪第 3 條）
    function deliverDegraded() {
        degradeScheduled = false;
        pendingDegraded.splice(0).forEach(function (d) {
            pluginLog('naki', '連線退化：socket ' + d.socketId + ' ' + d.reason + '（' + d.effects.join(',') + '，恢復：' + d.recovery + '）');
            registry.forEach(function (entry) {
                try {
                    var fn = entry.spec.onConnectionDegraded;
                    if (typeof fn !== 'function') return;
                    fn.call(entry.spec, Object.freeze({ socketId: d.socketId, url: d.url, reason: d.reason, scope: d.scope,
                        effects: Object.freeze(d.effects.slice()), recovery: d.recovery, at: d.at,
                        log: function (msg) { pluginLog(entry.id, msg); } }));
                    noteSuccess(entry, 'onConnectionDegraded');
                } catch (e) { noteFailure(entry, 'onConnectionDegraded', e); }
            });
        });
    }

    function encodeVarint(n) {
        var out = [];
        n = n >>> 0;
        while (n > 0x7f) { out.push((n & 0x7f) | 0x80); n = n >>> 7; }
        out.push(n & 0x7f);
        return out;
    }

    // 組 REQUEST envelope：[2][msgId LE 2B][0a][methodLen][method][12][payloadLen][payload]
    // field1=method、field2=payload；REQUEST 無 XOR（§7.4 送出側協定事實）。
    function buildRequestEnvelope(msgId, method, payload) {
        var mb = [];
        for (var i = 0; i < method.length; i++) mb.push(method.charCodeAt(i) & 0xff);
        var out = [2, msgId & 0xff, (msgId >> 8) & 0xff];
        out.push(0x0a); out = out.concat(encodeVarint(mb.length)).concat(mb);
        out.push(0x12); out = out.concat(encodeVarint(payload.length));
        for (var j = 0; j < payload.length; j++) out.push(payload[j] & 0xff);
        return new Uint8Array(out);
    }

    function uint8ToBase64(u8) {
        if (window.__nakiCore && window.__nakiCore.arrayBufferToBase64) {
            return window.__nakiCore.arrayBufferToBase64(u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength));
        }
        var bin = '';
        for (var i = 0; i < u8.length; i++) bin += String.fromCharCode(u8[i]);
        return btoa(bin);
    }

    function pluginLog(id, msg) {
        try {
            return sendToSwift('plugin_event', { id: id, kind: 'log', msg: String(msg) }) === true;
        } catch (e) { return false; /* log 不該反過來弄壞 dispatch */ }
    }

    // 只在需要時報一次某插件的內部錯誤，避免對局時間軸被洗版。
    // 記帳綁註冊實例（entry），不以 id 查表：實例已被停用或同 id 換掉時整筆丟棄，不算給新實例（第九輪第 2 條）
    function noteFailure(entry, hook, err) {
        // 錯誤訊息只讀一次，讀取本身拋錯也不中斷記帳（getter 是插件程式碼，可能換掉實例，所以讀完才核對）
        var message, id = entry.id;
        try {
            var m = err && err.message;   // getter 只觸發一次
            message = String(m ? m : err);
        } catch (x) { message = '（錯誤訊息無法讀取）'; }
        diagnostics.lastError = { id: id, message: message };
        if (!current(entry)) return;
        var f = failures.get(id) || {};
        var n = (f[hook] || 0) + 1;
        f[hook] = n;
        failures.set(id, f);
        pluginLog(id, hook + ' 拋錯（第 ' + n + ' 次）：' + message);
        if (n >= FAILURE_LIMIT) {
            registry.delete(id);
            cleanup(entry);
            pluginLog(id, '連續失敗達 ' + FAILURE_LIMIT + ' 次，本頁面生命週期內停用');
        }
    }

    function noteSuccess(entry, hook) {
        var f = current(entry) && failures.get(entry.id);
        if (f) f[hook] = 0;
    }

    // 接管 hook 回傳的 thenable。then 會同步跑插件程式碼（可能改 bytes），所以先接管、再由呼叫端驗證（第三輪第 1 條）。
    // 驗證結束前的結果先暫存；這次已判違規就不再記帳，rejection 仍被接住、不重複計失敗（第三輪第 3 條）
    // 記帳只算在當時的註冊實例：結果晚到時插件已停用或同 id 重新註冊，就不算（第八輪第 3 條）
    function current(entry) { return registry.get(entry.id) === entry; }
    function settle(thenable, entry, hook, state) {
        function done(ok, e) {
            if (!state.judged) { state.early = { ok: ok, e: e }; return; }
            if (state.failed) return;
            if (ok) noteSuccess(entry, hook); else noteFailure(entry, hook, e);
        }
        try { thenable.then(function () { done(true); }, function (e) { done(false, e); }); }
        catch (e) { done(false, e); }
    }
    function judge(state, entry, hook, failed) {
        state.judged = true;
        state.failed = failed;
        if (!failed && state.early) {
            if (state.early.ok) noteSuccess(entry, hook); else noteFailure(entry, hook, state.early.e);
        }
    }

    function taint(id, grant) {
        var set = tainted.get(id) || new Set();
        var first = !tainted.has(id), size = set.size;
        (grant.sendGuard || []).forEach(function (m) { set.add(m); });
        tainted.set(id, set);
        // 污染狀態真的變了（第一次、或多守衛了方法）才換版本；重複呼叫維持「沒有副作用」
        if (first || set.size !== size) taintVersions.set(id, versionOf(id) + 1);
        if (first) {
            try { sendToSwift('plugin_event', { id: id, kind: 'tainted', msg: '已污染：守衛方法到頁面重載前都不會原樣送出' }); }
            catch (e) { /* 通知失敗不影響守衛本身 */ }
        }
    }

    // 守衛這個 method 的插件：目前註冊且 sendGuard 含它的，加上曾污染且當時守衛它的（即使已不在鏈上）
    function guardFor(method) {
        var ids = [];
        registry.forEach(function (entry, id) {
            if ((entry.grant.sendGuard || []).indexOf(method) !== -1) ids.push(id);
        });
        tainted.forEach(function (set, id) {
            if (set.has(method) && ids.indexOf(id) === -1) ids.push(id);
        });
        return ids.length ? { method: method, ids: ids, approved: [], threw: [], async: [] } : null;
    }

    // Naki 與插件都經 sendRaw 送出、以 (連線, msgId) 登記；插件號段本身不算（D22：遊戲 msgId 會跑進號段）。
    // REQUEST 只認還沒收到 RESPONSE 的登記
    function isNakiMsgId(msgId, socketId, request) {
        var ws = window.__nakiWebSocket;
        return msgId != null && !!(ws && ws.isNakiSent && ws.isNakiSent(msgId, socketId, request));
    }

    // 守衛者全部有效放行才回 null。已污染者的放行另外要求：仍守衛這個方法、L3 開著（審查第 1 條）
    // respondLocally（b2 §4.2）：守衛者的呼叫被拒是第 3 步失敗，守衛身分以呼叫當時為準（之後退出仍有效，與拋錯一致，第二輪第 2 條）；
    // 第 3 步不成立而有守衛者的提案是 3b 本地成功，不再看第 4–7 步。非守衛者的提案只在呼叫當時還不是守衛方法時才會被接受，
    // 鏈中才成為守衛方法就本地錯誤（not_guardian），不外送也不交付（第二輪第 10 條裁決）
    function respondFailure(guard, tx) {
        var refused = ((tx && tx.refused) || []).filter(function (r) { return r.guardian || guard.ids.indexOf(r.id) !== -1; });
        if (refused.some(function (r) { return r.invalid; })) return 'response_invalid';
        return refused.length ? 'respond_rejected' : null;
    }
    function guardFailure(guard, tx) {
        if (guard.threw.length) return 'hook_threw';
        if (guard.async.length) return 'async_hook';
        var refused = respondFailure(guard, tx);
        if (refused) return refused;
        if (tx && tx.local) return tx.local.guardian ? null : 'not_guardian';
        var ids = guard.ids, m = guard.method, i, entry;
        for (i = 0; i < ids.length; i++) {
            entry = registry.get(ids[i]);
            if (!guard.approved.some(function (a) {
                return a.id === ids[i] && !!entry && a.token === entry.token && a.version === versionOf(a.id);
            })) return 'not_on_chain';
        }
        var taintedHere = ids.filter(function (id) { return tainted.has(id) && tainted.get(id).has(m); });
        for (i = 0; i < taintedHere.length; i++) {
            entry = registry.get(taintedHere[i]);
            if (!entry || (entry.grant.sendGuard || []).indexOf(m) === -1) return 'guard_revoked';
        }
        if (taintedHere.length && !window.__nakiPluginsMayModifyOutbound) return 'outbound_disabled';
        return null;
    }

    function recordGuard(msgId, method, outcome, reason, ids, socketId) {
        guardLog.push({ socketId: socketId == null ? null : socketId, msgId: msgId, method: method, outcome: outcome,
            reason: reason, guards: ids, at: Date.now() });
        if (guardLog.length > GUARD_LOG_LIMIT) guardLog.shift();
    }

    function sameBytes(a, b) {
        if (a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
    }

    // RESPONSE envelope：field 1 一定寫出空字串，與官方伺服器的形狀相同（見 LiqiEnvelope 註解），
    // payload 只有 field 1 = Error{ code }。守衛方法的 Res 型別 field 1 都是 error（liqi.json）。
    function guardErrorResponse(msgId) {
        var err = [0x08].concat(encodeVarint(GUARD_ERROR_CODE));
        var payload = [0x0a].concat(encodeVarint(err.length), err);
        return new Uint8Array([3, msgId & 0xff, (msgId >> 8) & 0xff, 0x0a, 0x00, 0x12]
            .concat(encodeVarint(payload.length), payload));
    }

    // 頁面上是否有守衛者（已污染，或已註冊且宣告 sendGuard）。查找本身出錯時當成有。
    function guardActive() {
        try {
            if (tainted.size) return true;
            var any = false;
            registry.forEach(function (entry) { if ((entry.grant.sendGuard || []).length) any = true; });
            return any;
        } catch (e) { return true; }
    }

    // 擋下：遊戲的 buffer 還原成原樣，交付用的是完整原始快照（審查第 7 條）。這裡不得拋錯，否則呼叫端會退回送出。
    // 錯誤回應依「原 REQUEST 的方法」建：只有它在 GUARDABLE_METHODS（回應型別 field 1 是 Error）才合成，
    // 否則不回應（審查第二輪第 4 條）。msgId 與原方法另外帶出，本地結案不再讀交付後的 bytes（第二輪第 5 條）。
    function blockSend(raw, origObj, original, msgId, method, origMethod, reason, ids) {
        var response = null, hold = null;
        try {
            // 擋下的請求不上 wire，它在鏈首登記的配對當場撤銷；本地結案不再刪配對，遊戲回呼內新送的同 msgId 請求才保得住（第十輪第 1 條）
            // 注入被擋不撤銷同鍵配對：那是遊戲的（第三輪第 9 條）。遊戲未答不在這裡動：派發後 failSafe 才擋的由 failSafe 整個還原，
            // 先前同號、真的已外送的未答留著（第四輪第 16 條）
            if (msgId != null && !raw.injected) pendingMethods.delete(msgKey(raw.wsId, msgId));
            restore(raw, origObj, original);
            recordGuard(msgId, method, 'local_error', reason, ids, raw.wsId);
            pluginLog(ids.join(','), '守衛擋下 ' + method + ' msgId=' + msgId + '（' + reason + '），改回本地錯誤');
            if (msgId != null && GUARDABLE_METHODS.indexOf(origMethod) !== -1) response = guardErrorResponse(msgId);
        } catch (e) { /* 擋下的決定不受記錄或建構失敗影響 */ }
        if (response) hold = holdLocal(raw.tx, raw.wsId, msgId);
        else if (raw.tx) releaseLocal(raw.tx.hold);   // 沒有回應可交付：接受提案時的保留就此結束
        return { block: true, reason: reason, request: original, response: response, hold: hold,
            socketId: raw.wsId, msgId: msgId, method: origMethod, injected: !!raw.injected };
    }

    // respondLocally 被接受：與守衛擋下同一條交付路徑，交付提案回應。請求不上 wire，鏈首登記的配對撤銷；守衛方法記 local_ok
    function localOk(raw, origObj, ids) {
        var original = u8slice.call(origObj), env = parseEnvelope(original) || { msgId: null, method: null }, local = raw.tx.local;
        var hold = raw.tx.hold || null;   // 接受提案時已建立，這裡只轉移（第四輪第 1 條）
        try {
            pendingMethods.delete(msgKey(raw.wsId, env.msgId));
            restore(raw, origObj, original);
            if (ids) recordGuard(env.msgId, env.method, 'local_ok', null, ids, raw.wsId);
            pluginLog(local.id, 'respondLocally ' + env.method + ' msgId=' + env.msgId + '（本地回應，不送出）');
        } catch (e) { /* 本地成功的決定不受記錄失敗影響 */ }
        return { block: true, local: 'ok', reason: 'respond_locally', request: original, response: local.response, hold: hold,
            socketId: raw.wsId, msgId: env.msgId, method: env.method, injected: false };
    }

    // 只收已鎖定為大廳、非 FastTest 的送出（dispatch 先分流）。守衛方法只有三種結局：原樣送出、本地成功（respondLocally，PV2-B2）、本地錯誤。
    // 跑鏈與鏈後判定在 try 內（第二輪第 1 條）；無法解析的在 try 前就依有無守衛者決定。出錯時只擋守衛方法與
    // 原方法在 GUARDABLE_METHODS 者；其他還原原 bytes 照送（第四輪第 3 條）。實際送出的是原 bytes，所以只看原方法；
    // 這個判斷只用本閉包的常數與 parser，不碰出錯的 grant。
    // 回應配對在守衛判決之後才提交，依最後真的上 wire 的內容（擋下、解除守衛、退回原內容時都是原請求）（第九輪第 1 條）
    function guardedSend(raw, env) {
        var result = guardedVerdict(raw, env);
        if (!(result && result.block) && !raw.injected) pairWith(raw.wsId, raw.bytes);
        return result;
    }
    function guardedVerdict(raw, env) {
        var origObj = raw.bytes, original = u8slice.call(origObj), guard = null;
        if (!env) return guardActive() ? blockSend(raw, origObj, original, null, null, null, 'guard_error', []) : undefined;
        try {
            guard = env.type === TYPE_REQUEST && env.method ? guardFor(env.method) : null;
            if (guard && isNakiMsgId(env.msgId, raw.wsId, true)) {
                return blockSend(raw, origObj, original, env.msgId, env.method, env.method, 'naki_traffic', guard.ids);
            }
            var out = runChain(raw, env, guard, true);
            // 鏈尾以目前的守衛者終判（第七、八輪）：守衛者名單重算，鏈中才出現的（註冊或經重入污染）沒有在鏈上放行，
            // 放行也只對當時的實例與污染版本有效，否則視同 not_on_chain
            var now = env.method ? guardFor(env.method) : null;
            if (!now && guard && !guard.threw.length && !guard.async.length && !respondFailure(guard, raw.tx)) {
                // 守衛者在鏈中全部退出（未污染者停用）：本筆解除守衛，照送原請求（第八輪第 4 條）；有提案時本地成功
                if (raw.tx && raw.tx.local) return localOk(raw, origObj, guard.ids);
                restore(raw, origObj, original);
                recordGuard(env.msgId, env.method, 'sent', 'guard_left', guard.ids, raw.wsId);
                return undefined;
            }
            if (now) guard = { method: env.method, ids: now.ids, approved: guard ? guard.approved : [],
                threw: guard ? guard.threw : [], async: guard ? guard.async : [] };
            if (!guard) return out;
            var local = raw.tx && raw.tx.local;
            var reason = guardFailure(guard, raw.tx) || (!local && !sameBytes(original, raw.bytes) ? 'rewritten' : null);
            if (reason) return blockSend(raw, origObj, original, env.msgId, env.method, env.method, reason, guard.ids);
            if (local) return localOk(raw, origObj, guard.ids);
            recordGuard(env.msgId, env.method, 'sent', null, guard.ids, raw.wsId);
            return out;
        } catch (e) {
            if (!guard && !isGuardable(original)) {
                restore(raw, origObj, original);
                return undefined;
            }
            return blockSend(raw, origObj, original, env.msgId, env.method, env.method,
                guard ? 'dispatch_error' : 'guard_error', guard ? guard.ids : []);
        }
    }

    // 插件注入落到非大廳連線（sendRaw 沒有大廳候選時退回全部連線，D28）：比照大廳的 naki_traffic，
    // 有守衛者就擋下。只在注入期間判定，遊戲與 Naki 自送不經這裡。先以常數排除，不可能有守衛的方法不讀 sendGuard（第二輪第 3 條）；
    // 查找出錯時只擋 GUARDABLE_METHODS
    function injectedFallback(raw, env) {
        var ids;
        if (env.type !== TYPE_REQUEST || GUARDABLE_METHODS.indexOf(env.method) === -1) return undefined;
        try {
            var guard = guardFor(env.method);
            if (!guard) return undefined;
            ids = guard.ids;
        } catch (e) { ids = []; }
        return blockSend(raw, raw.bytes, u8slice.call(raw.bytes), env.msgId, env.method, env.method, 'tainted_fallback', ids);
    }

    // naki-websocket.js 的 handleMessage 在中段呼叫（經 api.dispatch）。
    // raw = { direction:'send'|'receive', wsId:Number, url:String, bytes:Uint8Array, sender }
    function dispatchRaw(raw) {
        diagnostics.dispatches++;
        if (!raw || !raw.bytes) return;
        var send = raw.direction === 'send';
        // 沒有插件也鎖定角色（每條連線只解析到鎖定為止），之後才啟用的守衛一開始就認得大廳
        var env = send && !roles.has(raw.wsId) ? parseEnvelope(raw.bytes) : undefined;
        if (send) lockRole(raw.wsId, env);
        // 來源只看 sendRaw 帶回的代號：存活的注入代號才是注入；沒有送出者的是遊戲（第三輪）
        raw.injected = send && liveTokens.has(raw.sender);
        // 遊戲的回答：沒被同鍵注入登記認領的 RESPONSE 才消耗遊戲未答（與 runChain、零消耗者同序，第三輪第 8 條）
        var b = raw.bytes;
        if (!send && b.length >= 3 && b[0] === TYPE_RESPONSE && !injectionFor(msgKey(raw.wsId, b[1] | (b[2] << 8)), raw.watermark)) gameDone(raw.wsId, b[1] | (b[2] << 8), raw.watermark);
        if (noConsumers()) {
            // 配對的新增看有沒有人消耗，消耗不看：RESPONSE 到達、或同鍵送出新請求，舊配對一律清掉（第十四輪第 1 條）。
            // 注入登記與歧義標記同樣消耗：RESPONSE 先歸同鍵的注入，遊戲配對留給下一則（與 runChain 同序，第二輪第 4 條、第三輪第 14 條）
            if (pendingMethods.size || injectedMsgIds.size || ambiguousPairs.size) {
                var e = env === undefined ? parseEnvelope(raw.bytes) : env;
                var k = e && e.msgId != null ? msgKey(raw.wsId, e.msgId) : null;
                if (k && !send && e.type === TYPE_RESPONSE && injectionFor(k, raw.watermark)) { injectedMsgIds.delete(k); if (pairWaiting(k, raw.watermark)) markAmbiguous(raw.wsId, k); }
                else if (k && e.type === (send ? TYPE_REQUEST : TYPE_RESPONSE)) {
                    if (send || pairWaiting(k, raw.watermark)) pendingMethods.delete(k);
                    if (!send) consumeAmbiguous(raw.wsId, k, raw.watermark);
                }
            }
            return;
        }
        if (env === undefined) env = parseEnvelope(raw.bytes);
        // 注入本身，或注入期間相同 bytes 的重入派發（Deviation 11：兩筆都做注入退回判定）
        if (send && env && (raw.injected || (injecting && sameBytes(raw.bytes, injecting.bytes)))) {
            var fallback = isLobby(raw.wsId) ? undefined : injectedFallback(raw, env);
            if (fallback) return fallback;
        }
        // 對局、未定角色、大廳上的 FastTest：現行鏈原樣，例外與鏈後檢查都不經守衛（第四輪第 2 條）。
        // Blob 的非同步副本已送出，守衛無從判定，只觀察
        if (send && raw.mutable !== false && isLobby(raw.wsId) && !isFastTest(env)) return guardedSend(raw, env);
        return env ? runChain(raw, env, null, false) : undefined;
    }

    function restore(raw, origObj, original) {
        raw.bytes = origObj;
        if (origObj.length === original.length) u8set.call(origObj, original);
    }

    // 沒有插件也沒有污染：receive 不派發，配對沒人消耗（dispatch 與 remember 共用，第十三輪第 2 條）
    function noConsumers() { return registry.size === 0 && tainted.size === 0; }

    // 配對的唯一寫入口：容量 PENDING_LIMIT（FIFO，覆寫算最新）。同鍵舊配對一律先撤銷，沒人消耗時只撤銷、不新增，
    // 鏈中插件全部退出時不會留下鏈首依原請求登記的舊值（第十二輪第 1 條、第十三輪第 1 條）
    function remember(socketId, msgId, method) {
        var key = msgKey(socketId, msgId);
        pendingMethods.delete(key);
        if (noConsumers()) return;
        pendingMethods.set(key, { method: method, seq: nextSeq() });
        if (pendingMethods.size > PENDING_LIMIT) pendingMethods.delete(pendingMethods.keys().next().value);
    }

    // 依實際上 wire 的 bytes 登記回應配對（msgId → method）
    function pairWith(socketId, bytes) {
        var e = parseEnvelope(bytes);
        if (e && e.type === TYPE_REQUEST && e.msgId != null && e.method) remember(socketId, e.msgId, e.method);
    }

    function rememberIfRequest(env, direction, socketId) {
        if (direction === 'send' && env.type === TYPE_REQUEST && env.msgId != null && env.method) remember(socketId, env.msgId, env.method);
    }

    // RESPONSE envelope 不帶 method，靠送出時記下的 msgId 對回（可能對不上 → null）
    // watermark：延後派發的回應只認抵達時已存在的配對
    function resolveMethod(env, direction, socketId, watermark) {
        if (env.method) return env.method;
        if (direction === 'receive' && env.type === TYPE_RESPONSE && env.msgId != null) {
            var p = pendingMethods.get(msgKey(socketId, env.msgId));
            if (p && !newerThan(watermark, p.seq)) { pendingMethods.delete(msgKey(socketId, env.msgId)); return p.method; }
        }
        return null;
    }

    function makeCtx(raw, env, method, isNaki, entry) {
        var grant = entry.grant;
        var ctx = {
            direction: raw.direction,
            socketId: raw.wsId,
            url: raw.url || '',
            type: env.type,
            msgId: env.msgId,
            method: method,
            bytes: raw.bytes,
            payload: env.payload,
            isNaki: isNaki,
            log: function (msg) { pluginLog(grant.__id, msg); },
            // 主動污染自己：只對宣告 sendGuard 的插件有效，走與大廳改寫相同的 taint；不可解除，頁面重載才清
            taint: function () {
                if (!(grant.sendGuard || []).length) return false;
                taint(grant.__id, grant);
                return true;
            },
            isTainted: function () { return tainted.has(grant.__id); }
        };
        // Phase 2 起才有 settings；沒宣告就不掛這個屬性（與契約 §6 一致）
        if (grant.settings && typeof grant.settings === 'object') {
            ctx.settings = grant.settings;
        }
        if (raw.synthetic) {
            ctx.synthetic = 'injectReceive';
            ctx.syntheticBy = raw.synthetic;
        }

        // rewriteReceive → ctx.replace（等長就地改寫）。
        // 只在「有 rewriteReceive capability + receive 方向 + 非 Naki 流量 + method 不在禁改名單」時掛。
        // raw.bytes 是遊戲那份 buffer 的 view，set 就地改 ⇒ 遊戲與 Naki 都看到改後的。
        var caps = grant.capabilities || [];
        if (raw.direction === 'receive'
            && !isNaki
            && raw.mutable !== false
            && caps.indexOf('rewriteReceive') !== -1
            && !isForbiddenMethod(method, grant)) {
            ctx.replace = function (newBytes) {
                // 先物化再以實際長度選路（第七輪第 4 條）：自有 length 騙不過，只收 TypedArray。raw.bytes 也只讀內部槽
                var next;
                try { next = hostCopy(newBytes); } catch (e) { return false; }
                // 長度不等：宣告 reshapeReceive 才走 Phase 4 整包替換（攔原事件、重派合成事件），否則照 v1 回 false。等長仍就地改
                if (taLength.call(next) !== taLength.call(raw.bytes)) {
                    return caps.indexOf('reshapeReceive') !== -1 && reshapeReceive(raw, env, method, entry, next);
                }
                var original = hostCopy(raw.bytes);
                u8set.call(raw.bytes, next);
                // 等長改寫可以把整個 envelope 換掉：改後重新解析，method 變了或落進禁改名單
                // 就還原並計一次失敗（禁改名單只擋改寫前的 method 等於沒擋）。
                var after = parseEnvelope(raw.bytes);
                var afterMethod = after && (after.method || method);
                if (!after || !isWellFormed(raw.bytes) || after.type !== env.type || after.msgId !== env.msgId
                    || afterMethod !== method || isForbiddenMethod(afterMethod, grant)) {
                    u8set.call(raw.bytes, original);
                    noteFailure(entry, 'replace', new Error('改寫換掉了 method 或觸及禁改名單，已還原'));
                    return false;
                }
                noteSuccess(entry, 'replace');
                return true;
            };
        }

        // dropReceive → ctx.drop：遊戲與 Swift 都收不到這則。只限 NOTIFY（RESPONSE 被丟遊戲會一直等），受 L3 總開關把關
        if (raw.direction === 'receive' && !isNaki && raw.reshape && env.type === TYPE_NOTIFY
            && caps.indexOf('dropReceive') !== -1 && !isReshapeForbidden(method)) {
            ctx.drop = function () {
                if (!window.__nakiPluginsMayModifyOutbound) return false;
                raw.drop = true;
                return true;
            };
        }

        // L3：rewriteSend → send 方向的 ctx.replace。整包換掉遊戲要送的 REQUEST（可改長度、可換 method），
        // 換上的 bytes 由 dispatch 交回 ws.send 包裝送出，Swift 也收到換後的（與伺服器看到的一致）。
        // type 與 msgId 不得變（遊戲在等這個 msgId 的回應）；改前改後的 method 都要過 isSendForbidden。
        if (raw.direction === 'send'
            && !isNaki
            && raw.mutable !== false
            && caps.indexOf('rewriteSend') !== -1
            && !isSendForbidden(method)) {
            ctx.replace = function (newBytes) {
                if (!window.__nakiPluginsMayModifyOutbound || (raw.tx && raw.tx.local)) return false;   // 已有本地回應提案：請求不會送出
                // 先物化成宿主自有副本再驗證，驗的與採用的是同一份；之後插件改它傳進來的物件（含共用的 ArrayBuffer）無效。
                // 只收 TypedArray，ArrayBuffer／SAB／DataView／array-like／Proxy 回 false，不讀自有 length（第六輪第 1 條）
                var next;
                try { next = hostCopy(newBytes); } catch (e) { return false; }
                var after = sendViolation(next, env.msgId) ? null : parseEnvelope(next);
                if (!after) {
                    noteFailure(entry, 'replace', new Error('rewriteSend 不合規（type／msgId 變了、envelope 不完整或觸及送出禁改名單），已放棄'));
                    return false;
                }
                // 不得改寫成另一個守衛方法：遊戲等的是原方法的回應型別，擋下時合不出正確的錯誤（第二輪第 4 條）
                if (after.method !== env.method && isLobby(raw.wsId) && guardFor(after.method)) {
                    noteFailure(entry, 'replace', new Error('rewriteSend 不得改寫成守衛方法 ' + after.method + '，已放棄'));
                    return false;
                }
                raw.bytes = next;
                noteSuccess(entry, 'replace');
                pluginLog(grant.__id, 'rewriteSend ' + method + ' → ' + after.method + '（' + next.length + ' bytes）');
                return true;
            };
        }

        // L3：injectSend → ctx.sendRequest（送一筆 REQUEST）。受總開關把關。合成 NOTIFY 的 ctx 沒有
        if (caps.indexOf('injectSend') !== -1 && !raw.synthetic) {
            ctx.sendRequest = function (method, payloadBytes) {
                // 總開關（§8.1）：預設 false，關著一律拒——對應「送 Liqi request 前先確認」。
                if (!window.__nakiPluginsMayModifyOutbound) {
                    return { ok: false, reason: 'outbound_disabled' };
                }
                if (typeof method !== 'string' || !method) {
                    return { ok: false, reason: 'bad_method' };
                }
                var payload = payloadBytes || new Uint8Array(0);
                var msgId = nextPluginMsgId();
                if (msgId == null) return { ok: false, reason: 'msgid_busy' };
                var envBytes = buildRequestEnvelope(msgId, method, payload);
                var b64;
                try { b64 = uint8ToBase64(envBytes); }
                catch (e) { return { ok: false, reason: 'encode_failed' }; }

                var ws = window.__nakiWebSocket, r, prev = injecting, token = { id: grant.__id, method: method };
                liveTokens.add(token);
                injecting = { bytes: envBytes };
                try { r = (ws && ws.sendRaw) ? ws.sendRaw(b64, token) : { success: false, reason: 'no_sendRaw' }; }
                finally { injecting = prev; liveTokens.delete(token); }
                if (!r || !r.success) {
                    return { ok: false, reason: (r && r.reason) || 'send_failed' };
                }
                // 檢查之前做完所有可能呼叫外部程式的步驟（第十三、十四輪）：nextSeq 可被包裝；sendRaw 回傳值的 socketId 可能是 getter，
                // 只讀一次存快照；token 欄位賦值可能觸發原型上的 setter。檢查之後到登記只剩 Set／Map 與字串運算
                token.seq = nextSeq();
                var socketId = r.socketId, sid = String(socketId);
                token.socketId = socketId;
                token.msgId = msgId;
                // 上述期間（同步重入）連線已接收不可信：不登記，下一 tick 以 response_lost 結案（第十二輪第 43 條）
                if (recvLostSockets.has(sid)) {
                    Promise.resolve().then(function () { injectionLost(socketId, msgId, token, 'receive_untrusted'); });
                    return { ok: true, msgId: msgId };
                }
                // 登記 (連線, msgId) → 發起插件（§7.7b 回應路由）；連線是 sendRaw 實際選到的那條
                injectedMsgIds.set(msgKey(sid, msgId), token);
                // 超過 256 筆淘汰最舊一筆，下一 tick 以 response_lost（evicted）結案，不靜默遺失（第十三輪）
                if (injectedMsgIds.size > 256) {
                    var evictedKey = injectedMsgIds.keys().next().value, evicted = injectedMsgIds.get(evictedKey);
                    injectedMsgIds.delete(evictedKey);
                    Promise.resolve().then(function () { injectionLost(evicted.socketId, evicted.msgId, evicted, 'evicted'); });
                }
                pluginLog(grant.__id, 'sendRequest ' + method + ' msgId=' + msgId + '（送出，成功要看 RESPONSE）');
                return { ok: true, msgId: msgId };
            };
        }

        // L3：injectReceive → ctx.injectReceive（plugin-v2.md §4.2，inject-receive §1）。合成一則 NOTIFY 給 ctx 的連線：
        // 下一個 task 先送 Swift 再交付遊戲（setTimeout 0，排在目前這則之後的推論未 live 驗證），交付當下觀察項排進接收佇列尾，
        // 只給 observeNakiTraffic observer。isNaki 與合成 ctx 沒有它（切斷回授）。回 ok 只代表已排入；交付前連線關閉或接收不可信就丟棄
        if (caps.indexOf('injectReceive') !== -1 && !isNaki) {
            ctx.injectReceive = function (notifyBytes) {
                if (!window.__nakiPluginsMayModifyOutbound) return { ok: false, reason: 'outbound_disabled' };
                var next;
                try { next = hostCopy(notifyBytes); } catch (e) { return { ok: false, reason: 'bad_bytes' }; }
                if (taLength.call(next) > SYNTHETIC_MAX_BYTES) return { ok: false, reason: 'bad_bytes' };
                var e = parseEnvelope(next);
                if (!e || e.type !== TYPE_NOTIFY || !e.method || !isWellFormed(next)) return { ok: false, reason: 'bad_envelope' };
                if (isReshapeForbidden(e.method) || FORBIDDEN_METHODS.indexOf(e.method) !== -1) return { ok: false, reason: 'forbidden_method' };
                var ws = window.__nakiWebSocket;
                var r = ws && ws.injectReceive ? ws.injectReceive(raw.wsId, next, grant.__id, INJECT_RECEIVE_MAX_PENDING) : { ok: false, reason: 'no_connection' };
                if (!r.ok) return { ok: false, reason: r.reason };
                // 守衛插件的合成內容可能展示未擁有的項目：接受即污染，之後停用、熱重載都保留守衛（第二輪第 1 條）
                if ((grant.sendGuard || []).length) taint(grant.__id, grant);
                pluginLog(grant.__id, 'injectReceive ' + e.method + '（已排入，下一個 task 交付）');
                return { ok: true };
            };
        }

        // L3：respondLocally → ctx.respondLocally（plugin-v2.md §4.3、b2 §5.3，inject-receive §2）。只在送出 hook 同步期間有效，
        // 提案存在送出交易 tx.local，先到先得；鏈不停止。判決改為本地成功（與守衛擋下同一條交付路徑），請求不上 wire。
        // 守衛方法依 b2 §4.2：只收守衛者的提案（呼叫當時的守衛者，非守衛者回 not_guardian）；守衛者的呼叫被拒是第 3 步失敗，接受是 3b
        if (raw.direction === 'send' && !isNaki && raw.mutable !== false && raw.tx
            && caps.indexOf('respondLocally') !== -1 && !isRespondForbidden(method)) {
            ctx.respondLocally = function (responseBytes) {
                var tx = raw.tx, next = null, reason = null, guard = raw.lobbyChain ? guardFor(method) : null;
                var guardian = !!guard && guard.ids.indexOf(grant.__id) !== -1;
                if (!window.__nakiPluginsMayModifyOutbound) reason = 'outbound_disabled';
                else if (!openCtx.has(ctx)) reason = 'too_late';
                else if (guard && !guardian) reason = 'not_guardian';
                else if (localCount(raw.wsId) >= LOCAL_PENDING_LIMIT) reason = 'local_busy';
                else {
                    try { next = hostCopy(responseBytes); } catch (e) { next = null; }
                    var after = next && taLength.call(next) <= SYNTHETIC_MAX_BYTES ? parseEnvelope(next) : null;
                    if (!next || taLength.call(next) > SYNTHETIC_MAX_BYTES) reason = 'bad_bytes';
                    else if (!after || after.type !== TYPE_RESPONSE || after.msgId !== env.msgId || !isWellFormed(next)) reason = 'bad_envelope';
                    else if (!sameBytes(raw.bytes, raw.sendOriginal)) reason = 'rewritten';
                    else if (tx.local) reason = 'already_responded';
                }
                if (reason) {
                    if (reason !== 'too_late') (tx.refused = tx.refused || []).push({ id: grant.__id, guardian: guardian, invalid: reason === 'bad_bytes' || reason === 'bad_envelope' });
                    return { ok: false, reason: reason };
                }
                tx.local = { id: grant.__id, response: next, guardian: guardian };
                holdLocal(tx, raw.wsId, env.msgId);   // 接受即占容量，結案沿用這一筆（第四輪第 1 條）
                if ((grant.sendGuard || []).length) taint(grant.__id, grant);   // 同 injectReceive：接受即污染（第二輪第 1 條）
                return { ok: true };
            };
        }
        return ctx;
    }

    function makeRecommendationCtx(grant, recommendations, context) {
        var ctx = {
            recommendations: JSON.parse(JSON.stringify(Array.isArray(recommendations) ? recommendations : [])),
            context: JSON.parse(JSON.stringify(context || window.__nakiRecommendationContext || {})),
            log: function (msg) { pluginLog(grant.__id, msg); }
        };
        if (grant.settings && typeof grant.settings === 'object') {
            ctx.settings = grant.settings;
        }
        return ctx;
    }

    // §8.2 預設禁改名單：這些 method 是 Naki 判斷牌局的真相來源，改了畫面看不出來、
    // 但會污染推薦與自動打牌。除非 manifest 明確在 rewriteAllow 逐一解除（§11 #5）。
    var FORBIDDEN_METHODS = [
        '.lq.ActionPrototype',
        '.lq.FastTest.syncGame',
        '.lq.NotifyGameEndResult'
    ];
    // 送出禁改名單只保障兩件事：Swift 從遊戲自己的送出學東西的來源（對局 .lq.FastTest.* 全部、authGame、
    // startUnifiedMatch／matchGame 的 sid），與帳號登入／session／憑證／付費操作（依 docs/protocol/liqi.json 的
    // Lobby 方法盤點）。其餘大廳寫入不在保障內，只靠 L3 總開關與測試帳號。改前改後兩側都查，rewriteAllow 解不開。
    var SEND_FORBIDDEN_METHODS = [
        'login', 'oauth2Login', 'emailLogin', 'fastLogin', 'prepareLogin', 'dmmPreLogin', 'loginSuccess', 'logout',
        'oauth2Auth', 'oauth2Check', 'oauth2Signup', 'signup', 'fetchOauth2Info',
        'bindAccount', 'bindEmail', 'bindOauth2', 'bindPhoneNumber', 'unbindPhoneNumber', 'createPhoneLoginBind',
        'fetchPhoneLoginBind', 'createEmailVerifyCode', 'createPhoneVerifyCode', 'modifyPassword',
        'deleteAccount', 'cancelDeleteAccount', 'yostarDeleteAccount',
        'fetchOBToken', 'generateAnnualReportToken', 'generateContestManagerLoginCode', 'gameMasterCommand',
        'verifyMyCardOrder', 'verifySteamOrder', 'cancelGooglePlayOrder',
        'startUnifiedMatch', 'matchGame'
    ].map(function (m) { return '.lq.Lobby.' + m; });
    function isSendForbidden(method) {
        return typeof method !== 'string' || method.indexOf('.lq.Lobby.') !== 0
            || SEND_FORBIDDEN_METHODS.indexOf(method) !== -1;
    }
    // respondLocally 禁用名單：送出禁改名單，加 LiqiParser 在送出方向會改變配桌狀態的取消、加入及建立房間方法（plugin-v2.md §4.3）。
    // JSContractTests 從 LiqiParser 反查，缺一即紅；rewriteAllow 解不開
    var RESPOND_FORBIDDEN_METHODS = ['.lq.Lobby.cancelUnifiedMatch', '.lq.Lobby.cancelMatch',
        '.lq.Lobby.joinRoom', '.lq.Lobby.createRoom'];
    function isRespondForbidden(method) { return isSendForbidden(method) || RESPOND_FORBIDDEN_METHODS.indexOf(method) !== -1; }

    // Phase 4 變長 replace／drop 的禁改名單（docs/archive/plan/plugin-v2-phase4.md §4），rewriteAllow 解不開，canonical 全名比對。
    // 來源是 Swift 消費端清單：Swift 據以改牌局、帳號或匹配狀態的 NOTIFY／RESPONSE（MajsoulBridge、LiqiParser、
    // LiqiResponseStore 表情廣播）；JSContractTests 從 Swift 原始碼反查，缺一即紅。另加對局與連線層兩個前綴。
    var RESHAPE_FORBIDDEN_METHODS = [
        '.lq.ActionPrototype', '.lq.NotifyGameEndResult', '.lq.NotifyGameTerminate', '.lq.NotifyGameBroadcast',
        '.lq.Lobby.login', '.lq.Lobby.oauth2Login', '.lq.Lobby.emailLogin', '.lq.Lobby.oauth2Auth', '.lq.Lobby.startUnifiedMatch'
    ];
    function isReshapeForbidden(method) {
        return typeof method !== 'string' || !method || RESHAPE_FORBIDDEN_METHODS.indexOf(method) !== -1
            || method.indexOf('.lq.FastTest.') === 0 || method.indexOf('.lq.Route.') === 0;
    }

    // 整包替換 receive：type、msgId 不變；NOTIFY 的 method 不變，RESPONSE 不得帶 method（field 1 可省，Naki 按欄位號取 payload）
    // next 是 replace 入口已物化的宿主副本（第六、七輪），插件拿不到
    function reshapeReceive(raw, env, method, entry, next) {
        if (!raw.reshape || isReshapeForbidden(method)) return false;
        var after = parseEnvelope(next);
        if (!after || !isWellFormed(next) || after.type !== env.type || after.msgId !== env.msgId
            || (env.type === TYPE_RESPONSE ? !!after.method : after.method !== method)) {
            noteFailure(entry, 'replace', new Error('變長 replace 不合規（type／msgId／method 變了或 envelope 不完整），已放棄'));
            return false;
        }
        raw.bytes = next;
        noteSuccess(entry, 'replace');
        return true;
    }

    // 送出改寫的結構與名單驗證，對宿主自有快照判定：replace 入口與每個 hook 結束各跑一次
    function sendViolation(next, msgId) {
        var after = parseEnvelope(next);
        return !after || !isWellFormed(next) || after.type !== TYPE_REQUEST || after.msgId !== msgId || isSendForbidden(after.method);
    }

    function finalViolation(bytes, type, msgId, method, lobby) {
        var fin = parseEnvelope(bytes);
        if (!fin || fin.type !== type || fin.msgId !== msgId) return 'type／msgId 變了或無法解析';
        if (SEND_FORBIDDEN_METHODS.indexOf(fin.method) !== -1 || (fin.method !== method && isSendForbidden(fin.method))) {
            return '觸及送出禁改名單 ' + fin.method;
        }
        if (lobby ? fin.method !== method && guardFor(fin.method) : GUARDABLE_METHODS.indexOf(fin.method) !== -1) {
            return '改寫成守衛方法 ' + fin.method;
        }
        return null;
    }

    // envelope 逐欄位走到結尾、沒有越界、field 1（method）非空（RESPONSE 可省）。parseEnvelope 對截斷的 fixed32／fixed64
    // 會回 complete:true（naki-core 的既有行為），整包替換不能只靠它。
    function isWellFormed(b) {
        var i = b[0] === 1 ? 1 : 3, method = false;
        while (i < b.length) {
            var tag = readVarint(b, i);
            if (!tag) return false;
            var wire = tag[0] & 7;
            i = tag[1];
            if (wire === 0) { var v = readVarint(b, i); if (!v) return false; i = v[1]; }
            else if (wire === 2) {
                var len = readVarint(b, i);
                if (!len || len[1] + len[0] > b.length) return false;
                if (tag[0] >>> 3 === 1) method = len[0] > 0;
                i = len[1] + len[0];
            }
            else if (wire === 5) { if (i + 4 > b.length) return false; i += 4; }
            else if (wire === 1) { if (i + 8 > b.length) return false; i += 8; }
            else return false;
        }
        return method || b[0] === TYPE_RESPONSE;
    }
    function readVarint(b, i) {
        var n = 0, shift = 0;
        for (; i < b.length && shift < 35; shift += 7) {
            var x = b[i++];
            n += (x & 0x7f) * Math.pow(2, shift);
            if (!(x & 0x80)) return [n, i];
        }
        return null;
    }
    function isForbiddenMethod(method, grant) {
        if (method == null) return true;
        if (FORBIDDEN_METHODS.indexOf(method) === -1) return false;
        // manifest 逐一解除：grant.rewriteAllow 含這個 method 才放行
        var allow = grant.rewriteAllow || [];
        return allow.indexOf(method) === -1;
    }

    // lobby：由 guardedSend 呼叫（大廳上的非 FastTest 送出）才為 true；現行鏈不讀任何守衛狀態
    function runChain(raw, env, guard, lobby) {
        diagnostics.parsed++;
        // 注入的配對只存在注入登記，不寫也不撤銷 pendingMethods（同號的遊戲配對保留，pair-source）
        if (!raw.injected) rememberIfRequest(env, raw.direction, raw.wsId);
        var injectedKey = raw.direction === 'receive' && env.msgId != null ? msgKey(raw.wsId, env.msgId) : null;
        // 延後回應（帶水位）的每一處匹配都只認抵達前就有的紀錄（第九輪）
        var wm = raw.watermark;
        var injection = injectionFor(injectedKey, wm);
        var injected = injection !== undefined;
        // 同鍵遊戲配對也在等：這一則歸注入（依送出順序），下一則對回遊戲方法但只觀察（第二輪第 6 條）
        var ambiguous = injected ? pairWaiting(injectedKey, wm) : (injectedKey != null && consumeAmbiguous(raw.wsId, injectedKey, wm));
        if (injected && ambiguous) markAmbiguous(raw.wsId, injectedKey);
        // 注入回應用注入自己的方法、只消耗注入登記；同號的遊戲配對留給遊戲的回應
        var method = injected ? injection.method : resolveMethod(env, raw.direction, raw.wsId, wm);
        diagnostics.lastMethod = method;
        // 未匹配的延後回應（抵達前沒有任何同鍵紀錄）走到這裡時 method 為 null：下面的鏈一個 hook 都不派，也不消耗、不建歧義
        // 注入登記還在就是插件自送，即使 sendRaw 登記已被淘汰（D22 第二輪第 1 條）
        // injectReceive 的合成 NOTIFY 一律算 Naki 流量：只給 observeNakiTraffic observer，沒有改寫類函式
        var isNaki = !!raw.synthetic || injected || ambiguous || (raw.direction === 'receive' && recvLostSockets.has(String(raw.wsId))) || isNakiMsgId(env.msgId, raw.wsId, raw.direction === 'send');

        // §7.7b 回應路由：插件注入的 request（msgId 64000–65500）的 RESPONSE 回來時，
        // **只**回派給發起它的那一個插件（其餘看不到，§7.7 不變），走 onInjectResponse。
        if (injected) {
            injectedMsgIds.delete(injectedKey);
            var origin = registry.get(injection.id);
            if (origin && typeof origin.spec.onInjectResponse === 'function') {
                var rctx = makeCtx(raw, env, method, isNaki, origin);
                rctx.inResponseTo = env.msgId;
                rctx.timedOut = false;
                try { origin.spec.onInjectResponse(rctx); noteSuccess(origin, 'onInjectResponse'); }
                catch (e) { noteFailure(origin, 'onInjectResponse', e); }
            }
            return;   // 注入回應不進一般鏈
        }

        // 建鏈：isNaki 走「只含宣告 observeNakiTraffic 的 observer」另一條，
        // 與一般鏈分開，同一則訊息永遠只屬於其中一條（契約 §7.7）。
        var chain = [];
        registry.forEach(function (entry) {
            var g = entry.grant;
            if (isNaki && !g.observeNakiTraffic) return;
            // 白名單在 Naki 這側過濾；method 為 null（RESPONSE 對不回）視為不命中
            if (method == null) return;
            var methods = g.methods || [];
            if (methods.indexOf(method) === -1) return;
            chain.push(entry);
        });
        if (chain.length === 0) return;

        // priority 升冪，同值 id 字典序
        chain.sort(function (a, b) {
            var pa = a.grant.priority || 0, pb = b.grant.priority || 0;
            if (pa !== pb) return pa - pb;
            return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
        });

        // 送出（可改寫）時插件只拿副本：每個 hook 拿從宿主快照 cur 複製的新陣列，hook 結束後宿主只讀內部槽把它物化成新快照，
        // 驗證的是這份快照。遊戲的原 buffer 與 cur 從不交給插件，驗證之後才執行的插件程式碼（記帳、getter、onDisable）
        // 只碰得到過期的副本（第五輪）。receive 維持與遊戲共用 buffer 的就地改寫（契約 §4）
        var copy = raw.direction === 'send' && raw.mutable !== false;
        raw.lobbyChain = lobby;   // respondLocally 以呼叫當時的守衛者判定（guardedSend 的鏈才有守衛）
        var original = raw.bytes, cur = copy ? hostCopy(original) : null, by = [], type = env.type, msgId = env.msgId;
        if (copy) raw.sendOriginal = original;   // respondLocally 的 rewritten 判定：遊戲原 buffer 不交給插件
        var passed = [], last = null;   // 送出鏈：成功記帳等本筆終判（第八輪第 2 條）；last 是最後改動的註冊實例
        for (var k = 0; k < chain.length; k++) {
            var entry = chain[k];
            var hook = raw.direction === 'receive' ? 'onReceive' : 'onSend';
            if (copy) raw.bytes = cur;
            var fn = entry.spec[hook];
            if (typeof fn !== 'function') continue;
            var before = copy ? hostCopy(cur) : raw.bytes;
            if (copy) raw.bytes = before;
            var ctx = makeCtx(raw, env, method, isNaki, entry);
            var snapshot = copy || raw.mutable === false ? null : u8slice.call(before);
            var isGuard = !!guard && guard.ids.indexOf(entry.id) !== -1;
            var approval = { id: entry.id, token: entry.token, version: versionOf(entry.id) };   // hook 執行前的版本
            var state = { judged: false, failed: false, early: null };
            var thenable = false, failure = null, staged = null, replaced = false;
            try {
                diagnostics.hooks++;
                var ret = callHook(fn, ctx);   // 改寫只能經 ctx.replace（見 makeCtx）；回傳 Promise／thenable 不算放行（審查第 2 條）
                thenable = !!ret && typeof ret.then === 'function';
                if (thenable) {
                    if (isGuard) guard.async.push(entry.id);
                    settle(ret, entry, hook, state);
                }
                if (copy) {
                    replaced = raw.bytes !== before;
                    try { staged = hostCopy(raw.bytes); } catch (x) { staged = null; }   // 副本的 buffer 被分離時原生 set 會拋錯
                    if (!staged) throw new Error('送出內容無法讀取（buffer 已分離），已撤回');
                    // 物化後的快照一律完整重驗，replace 入口驗過也重驗（第六輪第 1 條）：經 replace 的照 rewriteSend 規則，
                    // 就地改的 type／msgId／method 都不得變，換 method 只能經 replace（第七輪第 2 條）。不合規或改寫成守衛方法：當成這個 hook 失敗，撤回它這次的改動，原請求照常送。
                    // 大廳（guardedSend 的鏈）：改成另一個守衛方法（第三輪第 5 條），改動有守衛者的方法本身由鏈後判定。
                    // 其他連線：改後是 GUARDABLE_METHODS 就撤回，只看閉包常數、不讀 sendGuard（第四輪第 2 條，guard-gaps b、第二輪第 1 條）
                    if (!sameBytes(staged, cur)) {
                        var now = parseEnvelope(staged);
                        if (now && now.method && (lobby ? now.method !== method && guardFor(now.method) : GUARDABLE_METHODS.indexOf(now.method) !== -1)) {
                            throw new Error('改寫成守衛方法 ' + now.method + '，已撤回');
                        }
                        if (replaced ? sendViolation(staged, msgId)
                            : !now || !isWellFormed(staged) || now.type !== type || now.msgId !== msgId || now.method !== method) {
                            throw new Error('送出改寫不合規（type／msgId／method 變了、envelope 不完整或觸及送出禁改名單），已撤回');
                        }
                    }
                }
                // 守衛插件改了或丟了大廳的回應／通知 ⇒ 已污染，直到頁面重載
                if (raw.direction === 'receive' && snapshot && (entry.grant.sendGuard || []).length
                    && isLobby(raw.wsId) && (raw.drop || !sameBytes(snapshot, raw.bytes))) {
                    taint(entry.id, entry.grant);
                }
            } catch (e) {
                // fail-open：hook 拋錯就撤回它這次的全部改動（整包替換與就地改寫）。守衛方法另由 guardedSend 改為不送出。
                // 送出鏈的改動只在副本上，不採用 staged 就是撤回
                if (!copy) {
                    raw.bytes = before;
                    raw.drop = false;
                    if (snapshot) u8set.call(before, snapshot);
                }
                failure = { error: e };
            }
            var changed = false;
            if (copy) {
                changed = !failure && !sameBytes(staged, cur);
                replaced = changed && replaced;
                if (changed) cur = staged;
                raw.bytes = cur;
            }
            // receive：驗證（或撤回）完成即定案，記帳後還原（第四輪第 1 條）。送出鏈已定案在 cur，插件碰不到
            var committed = raw.bytes, committedDrop = raw.drop, frozen = !copy && snapshot ? u8slice.call(committed) : null;
            try {
                if (failure) {
                    if (isGuard) guard.threw.push(entry.id);
                    judge(state, entry, hook, true);
                    noteFailure(entry, hook, failure.error);
                } else if (copy) {
                    passed.push({ entry: entry, hook: hook, state: state, thenable: thenable, isGuard: isGuard, approval: approval });
                } else {
                    // 驗證都過了才記成功：先記會把違規前的連續失敗歸零（第二輪第 4 條）；thenable 的結果出來才記（第二輪第 6 條）
                    judge(state, entry, hook, false);
                    if (!thenable) {
                        noteSuccess(entry, hook);
                        if (isGuard) guard.approved.push(approval);
                    }
                }
            } finally {
                raw.bytes = committed;
                raw.drop = committedDrop;
                if (frozen && !sameBytes(frozen, committed)) u8set.call(committed, frozen);
            }
            if (copy) {
                if (changed) {
                    // 後續插件的 ctx 依目前快照解析；換了 method（只可能經 replace）就停——後面的插件是照舊 method 的白名單選進鏈的
                    by.push(entry.id);
                    last = entry;
                    env = parseEnvelope(cur);
                    if (env.method !== method) break;
                }
                continue;
            }
            if (raw.drop || raw.bytes !== before || (snapshot && !sameBytes(snapshot, raw.bytes))) by.push(entry.id);
            if (raw.drop) break;   // drop 短路：後續插件不再收到
            if (raw.bytes !== before) env = parseEnvelope(raw.bytes);   // 換 buffer：後續插件看新 bytes
        }
        if (raw.direction === 'receive') {
            if (!raw.drop && raw.bytes === original) return undefined;
            return { reshape: true, drop: !!raw.drop, bytes: raw.drop ? null : raw.bytes, method: method, msgId: env.msgId, by: by };
        }
        // 鏈尾終判（第七輪第 1 條）：最終候選以目前狀態再判一次，任一不過整筆退回遊戲原內容（不是中間快照），記在最後改動的
        // 註冊實例。成功記帳在判決之後（第八輪第 2 條）；記帳會執行插件程式碼（onDisable、thenable），之後再判一次，
        // 第二次不過只退回、不再記帳，不再給插件程式碼執行的機會
        if (copy) {
            var bad = last && !sameBytes(cur, original) ? finalViolation(cur, type, msgId, method, lobby) : null;
            if (bad) { cur = original; env = parseEnvelope(original); }
            passed.forEach(function (p) {
                var charged = bad && p.entry === last;
                if (charged && p.isGuard) guard.threw.push(p.entry.id);
                judge(p.state, p.entry, p.hook, charged);
                if (charged || p.thenable) return;
                noteSuccess(p.entry, p.hook);
                if (p.isGuard) guard.approved.push(p.approval);
            });
            if (bad) {
                try { noteFailure(last, 'onSend', new Error('鏈尾終判：' + bad + '，整筆退回原內容')); } catch (x) { /* 退回不受記帳影響 */ }
            } else if (last && !sameBytes(cur, original) && finalViolation(cur, type, msgId, method, lobby)) {
                cur = original;
                env = parseEnvelope(original);
                pluginLog(last.id, '鏈尾終判（記帳後）不合規，整筆退回原內容');
            }
        }
        // 送出：內容沒變就送原物件（插件從未拿到它）；變了就送宿主快照 cur
        if (copy) raw.bytes = cur;
        if (raw.bytes === original || (copy && sameBytes(cur, original))) { raw.bytes = original; return undefined; }
        // RESPONSE 對回「實際送出」的 method，與 Swift 的 pendingRequests 一致。大廳鏈由 guardedSend 在守衛判決後提交（第九輪第 1 條）
        if (!lobby && !raw.injected) pairWith(raw.wsId, raw.bytes);
        return raw.bytes;
    }

    // 載入來源：宿主注入 script 開頭呼叫 beginBootstrap、結尾呼叫 endBootstrap；兩者每頁只能成功一輪，
    // 之後（含熱啟用）一律 'hot'，插件無法重新進入 document-start 狀態。
    var bootstrapState = 'idle';   // idle → loading → done
    var DEV_LOG_LIMIT = 500;
    var devLogCounts = new Map();
    var devLogSealed = new Set();
    var SEAL_META_MAX_BYTES = 512;

    var api = {
        get loadSource() { return bootstrapState === 'loading' ? 'document-start' : 'hot'; },

        beginBootstrap: function () {
            if (bootstrapState !== 'idle') return false;
            bootstrapState = 'loading';
            devLogCounts.clear();
            devLogSealed.clear();
            return true;
        },
        endBootstrap: function () {
            if (bootstrapState === 'loading') bootstrapState = 'done';
            return bootstrapState === 'done';
        },

        // 拿到 ctx.log 之前就能寫宿主 log（同一管道、同一前綴）。只收已註冊或持有宿主 grant 的 id，每插件每頁 500 行。
        // 回 true＝sendToSwift 確認已交給宿主；bridge 缺席／拋錯／line.toString 拋錯＝false 且不佔配額。
        devLog: function (pluginId, line) {
            if (typeof pluginId !== 'string' || devLogSealed.has(pluginId) || !(registry.has(pluginId) || grantFor(pluginId))) return false;
            var n = devLogCounts.get(pluginId) || 0;
            if (n >= DEV_LOG_LIMIT) return false;
            if (!pluginLog(pluginId, line)) return false;
            devLogCounts.set(pluginId, n + 1);
            return true;
        },

        // 封存：宿主以真實交付數組 seal 行（插件無法偽造 count），成功後該插件本頁 devLog／devLogSeal 一律 false。不佔 500 行配額。
        devLogSeal: function (pluginId, meta) {
            if (typeof pluginId !== 'string' || devLogSealed.has(pluginId) || !(registry.has(pluginId) || grantFor(pluginId))) return false;
            if (meta === null || typeof meta !== 'object') return false;
            var proto = Object.getPrototypeOf(meta);
            if (proto !== null && Object.getPrototypeOf(proto) !== null) return false;   // 純物件（含跨 realm），排除 class 實例
            var metaJson;
            try { metaJson = JSON.stringify(meta); } catch (e) { return false; }
            if (typeof metaJson !== 'string' || unescape(encodeURIComponent(metaJson)).length > SEAL_META_MAX_BYTES) return false;
            var line = '{"kind":"seal","plugin":' + JSON.stringify(pluginId) + ',"count":' + (devLogCounts.get(pluginId) || 0) + ',"meta":' + metaJson + '}';
            if (devLogSealed.has(pluginId)) return false;   // stringify 期間 getter／toJSON 可能重入並已封存
            if (!pluginLog(pluginId, line)) return false;
            devLogSealed.add(pluginId);
            return true;
        },

        // 插件進入點自己呼叫。manifest（grant）是權威。
        register: function (spec) {
            // id 只讀一次並固定在 registry 實例上，之後歸責、停用都用它，不再讀插件持有的 spec（第八輪第 3 條）
            var id = spec ? spec.id : undefined;
            if (typeof id !== 'string') {
                return false;
            }
            var grant = grantFor(id);
            if (!grant) {
                // 未啟用或未知 id。不 log 封包內容，只記 id。
                pluginLog(id, 'register 被拒：未啟用或未知 id');
                return false;
            }
            if (registry.has(id)) {
                pluginLog(id, 'register 被拒：重複註冊');
                return false;
            }
            var badGuard = (grant.sendGuard || []).filter(function (m) {
                return GUARDABLE_METHODS.indexOf(m) === -1 || (grant.methods || []).indexOf(m) === -1;
            });
            if (badGuard.length) {
                pluginLog(id, 'register 被拒：sendGuard 含不可守衛（回應型別未確認）或不在 methods 的方法：' + badGuard.join(','));
                return false;
            }
            // 把 id 綁進 grant 供 ctx.log 使用（不動原物件語意）
            grant.__id = id;
            var entry = { id: id, token: ++registerSeq, spec: spec, grant: grant };
            registry.set(id, entry);
            failures.set(id, {});
            pluginLog(id, 'registered（capabilities=' + (grant.capabilities || []).join(',') + '）');

            // 高亮類插件不應該等下一個 WebSocket 封包才看見已經算好的推薦。
            // 熱啟用時如果頁面上已經有推薦，立刻補一次目前狀態。
            if (typeof spec.onRecommendations === 'function'
                && Array.isArray(window.__nakiRecommendations)) {
                try {
                    spec.onRecommendations(makeRecommendationCtx(grant, window.__nakiRecommendations));
                } catch (e) {
                    noteFailure(entry, 'onRecommendations', e);
                }
            }
            return true;
        },

        // naki-websocket.js 的 handleMessage 在中段呼叫。
        // raw = { direction:'send'|'receive', wsId:Number, url:String, bytes:Uint8Array, sender }
        // 回傳：send 方向被 rewriteSend 換掉時回新的 Uint8Array（呼叫端改送它），其餘一律 undefined。
        // 守衛方法的 REQUEST 被擋下時回 { block:true, reason, response }：呼叫端不得送出，改把 response 交給遊戲與 Swift。
        // 遊戲送出：派發期間保留號碼，判決確定外送後才記入未答（被擋的不算，第三輪第 12 條）；派發拋錯時由 failSafe 記。
        // 提交記在呼叫端為這筆送出建立的交易 raw.tx，同一筆的 failSafe 才撤得回（第五輪第 19 條）
        // respondLocally 的提案（tx.local）在這裡把非守衛方法的判決改為本地成功：鏈跑完照送、判決出錯退回原請求時都一樣（守衛方法由 guardedVerdict 判）。
        // 本地結局（守衛擋下、本地成功）不記未答，但遊戲最後號碼依進入順序前進（裁決 a、第二輪第 5 條）
        dispatch: function (raw) {
            var game = !!raw && raw.direction === 'send' && raw.sender === undefined && !!raw.bytes && !raw.deferred;
            var mark = game && requestMsgId(raw.bytes) != null ? { msgId: requestMsgId(raw.bytes), order: orderOf(raw.tx) } : null;
            var origObj = raw && raw.bytes;
            if (mark) gameDispatching.push(mark);
            try {
                var result = dispatchRaw(raw);
                if (raw && raw.tx && raw.tx.local && !(result && result.block)) result = localOk(raw, origObj, null);
            } finally {
                if (mark) gameDispatching.splice(gameDispatching.indexOf(mark), 1);
            }
            if (game && !(result && result.block)) commitGameSend(raw.tx, raw.wsId, raw.bytes);
            else if (mark) gameLast(raw.wsId, mark.msgId, mark.order);
            return result;
        },

        // 有守衛者（已污染或已註冊 sendGuard）時拒送無法同步辨識的送出（Blob 等，審查第 4 條）。
        // 角色未定的連線比照大廳（guard-gaps c）：Blob 無法同步解析，守衛方法本可在這裡先於鎖定外送；只有已鎖 game 的放行。
        // 呼叫端不得送出，也沒有 msgId 可回應。
        refuseOpaqueSend: function (socketId) {
            if (roles.get(socketId) === 'game') return false;
            var ids = Array.from(tainted.keys());
            registry.forEach(function (entry, id) {
                if ((entry.grant.sendGuard || []).length && ids.indexOf(id) === -1) ids.push(id);
            });
            if (ids.length === 0) return false;
            recordGuard(null, null, 'refused_opaque', isLobby(socketId) ? 'opaque' : 'opaque_unknown_role', ids, socketId);
            pluginLog(ids.join(','), '已污染：拒送一筆無法同步辨識的送出');
            return true;
        },

        // naki-websocket 的送出路徑出錯時問這裡。只管已鎖定為大廳的連線，其他連線與 FastTest 一律照舊送出。
        // 大廳上：守衛方法擋下；已知非守衛方法照送；查找出錯時只擋 GUARDABLE_METHODS；無法解析時有守衛者才擋下。
        // 回 undefined ＝照舊送出。自己不得拋錯。
        // 照送時上 wire 的是遊戲原 bytes：派發已依改寫後內容提交的配對改回原請求（第十一輪第 1 條）；擋下時由 blockSend 撤銷
        // tx：handleMessage 為這筆送出建立的交易；派發已提交的遊戲未答在這裡擋下時只撤回它
        failSafe: function (data, socketId, sender, tx) {
            var b = null, original = null, env = null, ids = [];
            var injected = liveTokens.has(sender);   // 這次注入：配對在注入登記，不寫 pendingMethods
            // 照送：遊戲的才登記配對並記入未答（派發已記過的同號只會刷新）。
            // 已有 respondLocally 提案時改為本地成功：插件已拿到 ok，照送等於送出插件說不要送的請求（inject-receive §2.5）
            function sendOriginal() {
                if (tx && tx.local) {
                    var ok = localOk({ bytes: b, wsId: socketId, tx: tx }, b || new Uint8Array(0), null);
                    if (sender === undefined && ok.msgId != null) gameLast(socketId, ok.msgId, orderOf(tx));
                    return ok;
                }
                try { if (env && !injected) pairWith(socketId, original); } catch (x) { /* 照送不受配對失敗影響 */ }
                if (sender === undefined && original && !(tx && tx.commit)) commitGameSend(tx, socketId, original);
            }
            try {
                b = data instanceof ArrayBuffer ? new Uint8Array(data)
                    : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
                original = u8slice.call(b);
                env = parseEnvelope(original);
                lockRole(socketId, env);
                if (!isLobby(socketId) || isFastTest(env) || (!env && !guardActive())) return sendOriginal();
                if (env) {
                    var guard = env.type === TYPE_REQUEST && env.method ? guardFor(env.method) : null;
                    if (!guard) return sendOriginal();
                    ids = guard.ids;
                }
            } catch (e) {
                if (!isLobby(socketId) || isFastTest(env) || (env && !isGuardable(original)) || (!env && !guardActive())) return sendOriginal();
            }
            var empty = new Uint8Array(0);
            var verdict = blockSend({ bytes: b || empty, wsId: socketId, injected: injected, tx: tx }, b || empty, original || empty,
                env ? env.msgId : null, env && env.method, env && env.method, 'bridge_error', ids);
            if (sender === undefined && tx) revertGameSend(tx.commit);
            if (sender === undefined && verdict.msgId != null) gameLast(socketId, verdict.msgId, orderOf(tx));
            return verdict;
        },

        // naki-websocket 的 ws.send 包裝在每筆送出結束時呼叫（含底層 send 拋錯）：失敗撤回這筆的提交，成功只釋放撤回資料
        // 未答溢出的退化事件在這裡才觸發：這筆造成溢出、結算後仍失準才算（乾淨撤回會解除失準；撤回時表已變動則保守維持失準，照實發）
        sendSettled: function (tx, failed) {
            if (!tx) return;
            var c = tx.commit;
            if (failed) revertGameSend(c);
            else openCommits.delete(c);
            if (c && c.lostSet && c.g.lost && gameSends.get(c.socketId) === c.g) degrade(c.socketId, 'send_inflight_overflow');
            tx.commit = null;
        },

        // naki-websocket 在 ws.send 入口看到遊戲的 Blob 送出時同步呼叫：這條連線的號碼不可信直到關閉
        markUntrusted: function (socketId) { untrustedSockets.add(socketId); degrade(socketId, 'send_blob'); },

        // naki-websocket 在接收 Blob 讀取失敗、或接收佇列溢出時呼叫：該連線接收不可信到關閉，拒發新注入；
        // 既有注入登記立即以 response_lost 結案交回發起插件（第十一輪第 39 條）
        // reason：receive_blob_failed 或 receive_queue_overflow（退化事件）
        receiveLost: function (socketId, reason) {
            degrade(socketId, reason === 'receive_queue_overflow' ? reason : 'receive_blob_failed');
            untrustedSockets.add(socketId);
            recvLostSockets.add(String(socketId));
            var prefix = socketId + ':';
            Array.from(injectedMsgIds.keys()).forEach(function (k) {
                if (k.indexOf(prefix) !== 0) return;
                var injection = injectedMsgIds.get(k);
                injectedMsgIds.delete(k);
                injectionLost(socketId, Number(k.slice(prefix.length)), injection, 'receive_untrusted');
            });
        },

        // naki-websocket 在連線關閉時呼叫：角色跟著連線走，重連是新的 socketId、重新握手
        // 這條連線的回應不會再來，配對一併清掉（第十二輪第 1 條）
        closed: function (socketId) {
            roles.delete(socketId);
            var prefix = socketId + ':';
            Array.from(pendingMethods.keys()).forEach(function (k) { if (k.indexOf(prefix) === 0) pendingMethods.delete(k); });
            Array.from(injectedMsgIds.keys()).forEach(function (k) { if (k.indexOf(prefix) === 0) injectedMsgIds.delete(k); });
            Array.from(ambiguousPairs.keys()).forEach(function (k) { if (k.indexOf(prefix) === 0) ambiguousPairs.delete(k); });
            ambiguousSockets.delete(String(socketId));
            gameSends.delete(socketId);
            untrustedSockets.delete(socketId);
            recvLostSockets.delete(String(socketId));
            Array.from(degradedSeen).forEach(function (k) { if (k.indexOf(prefix) === 0) degradedSeen.delete(k); });
            localHolds.forEach(function (h) { if (h.socketId === socketId) localHolds.delete(h); });
        },

        // naki-websocket 在變長交付出故障、鎖死變長改寫時呼叫（只記 log；改寫者只是候選，可能是多個插件共同的結果）
        reshapeLocked: function (kind, meta) {
            pluginLog('naki', '變長交付故障（' + kind + '，' + (meta.method || '?') + ' msgId=' + meta.msgId
                + '，候選改寫者 ' + (meta.by || []).join(',') + '），本頁面停用變長 replace／drop');
            degrade(meta.socketId, 'reshape_locked');
        },

        // 唯讀：變長 replace／drop 是否禁改這個 method（契約測試從 Swift 消費端反查用）
        isReshapeForbidden: function (method) { return isReshapeForbidden(method); },
        // 唯讀：respondLocally 是否禁用這個 method（契約測試從 LiqiParser 反查用）
        isRespondForbidden: function (method) { return isRespondForbidden(method); },

        // 本地回應交給遊戲之後呼叫：插件注入的請求把本地結果交回發起插件（審查第 8 條）。
        // 配對已在擋下當時撤銷，這裡不碰 pendingMethods：遊戲在回呼內可能已用同 msgId 送出新請求（第十輪第 1 條）。
        // msgId 與原方法來自擋下當時的判定，bytes 是交付前另存的快照（第二輪第 5 條）。不跑改寫鏈、不送 Swift。
        // injected：被擋的是這次注入本身；遊戲被擋的本地錯誤不認領同鍵注入（第二輪第 5 條）
        // naki-websocket 丟棄待交付的 injectReceive 時呼叫：記在發起插件的 log（bridge 訊息的欄位契約由本層的 pluginLog 負責）
        injectDropped: function (pluginId, why) { pluginLog(pluginId, 'injectReceive 未交付：' + why); },

        // naki-websocket 排不進本地回應的交付時呼叫：遊戲收不到這則，判決帶出的保留立即釋放（第三輪第 4 條）
        localDropped: function (hold) { releaseLocal(hold); },

        localResponse: function (socketId, msgId, method, bytes, injected, hold) {
            releaseLocal(hold);   // 已交付給遊戲：判決帶出的保留釋放（第二輪第 4 條、第四輪第 2 條）
            if (msgId == null) return;
            if (!injected) return;
            var key = msgKey(socketId, msgId);
            var injection = injectedMsgIds.get(key);
            if (injection == null) return;
            injectedMsgIds.delete(key);
            var origin = registry.get(injection.id);
            if (!origin || typeof origin.spec.onInjectResponse !== 'function') return;
            var env = parseEnvelope(bytes) || { type: TYPE_RESPONSE, msgId: msgId, method: null, payload: null };
            var rctx = makeCtx({ direction: 'receive', wsId: socketId, url: '', bytes: bytes, mutable: false },
                env, method || null, true, origin);
            rctx.inResponseTo = msgId;
            rctx.timedOut = false;
            rctx.local = true;
            try { origin.spec.onInjectResponse(rctx); noteSuccess(origin, 'onInjectResponse'); }
            catch (e) { noteFailure(origin, 'onInjectResponse', e); }
        },

        // 推薦不是 WebSocket hook 的副產品：它要等 Swift / Mortal 推論完成才存在。
        // 由 WebSession 在 __nakiRecommendations 更新後主動呼叫，讓插件拿到同一拍資料。
        recommendationsChanged: function (recommendations, context) {
            diagnostics.recommendationUpdates++;
            var recs = Array.isArray(recommendations) ? recommendations : [];
            registry.forEach(function (entry, id) {
                if (typeof entry.spec.onRecommendations !== 'function') return;
                try {
                    diagnostics.recommendationHooks++;
                    entry.spec.onRecommendations(makeRecommendationCtx(entry.grant, recs, context));
                    noteSuccess(entry, 'onRecommendations');
                } catch (e) {
                    noteFailure(entry, 'onRecommendations', e);
                }
            });
        },

        diagnostics: function () {
            return JSON.parse(JSON.stringify({ runtime: diagnostics, registered: api.list(), guard: api.guardState(),
                pendingPairs: pendingMethods.size,
                pendingInjections: injectedMsgIds.size,
                gameInflight: Array.from(gameSends.values()).reduce(function (n, g) { return n + g.inflight.size; }, 0),
                openCommits: openCommits.size,
                untrustedSockets: untrustedSockets.size,
                receiveLost: recvLostSockets.size,
                localPending: localHolds.size,
                websocket: window.__nakiWebSocket && window.__nakiWebSocket.diagnostics
                    ? window.__nakiWebSocket.diagnostics() : null,
                recommendations: (window.__nakiRecommendations || []).length,
                topRecommendation: (window.__nakiRecommendations || [])[0] || null,
                highlight: window.__nakiHighlight && window.__nakiHighlight.state ? window.__nakiHighlight.state() : null,
                nameMask: window.__nakiHighlight && window.__nakiHighlight.nameMaskStatus ? window.__nakiHighlight.nameMaskStatus() : null }));
        },

        // 診斷用（唯讀）：目前註冊了哪些插件
        list: function () {
            var out = [];
            registry.forEach(function (entry, id) {
                out.push({ id: id, capabilities: entry.grant.capabilities || [], tainted: tainted.has(id) });
            });
            return out;
        },

        // 送出守衛現況（唯讀複本）：已污染插件與其守衛方法、最近 256 筆守衛方法的結局、連線角色
        guardState: function () {
            var t = {};
            var r = {};
            tainted.forEach(function (set, id) { t[id] = Array.from(set); });
            roles.forEach(function (role, id) { r[id] = role; });
            return JSON.parse(JSON.stringify({ tainted: t, log: guardLog, roles: r }));
        },

        // ---- 熱插拔（runtime enable/disable，免 reload）----
        //
        // Swift 端 toggle 時呼叫：先 setGrant 下發權威 grant，再由呼叫端 evaluateJavaScript
        // 插件源碼（源碼會呼叫 register，register 讀 grant 生效）。disable 反向移除。
        // 這條路不經 WKUserScript，所以不必重新載入頁面。

        // 更新後的 manifest 即使拿掉 sendGuard，當前頁面的舊實例仍須保留至重載。
        requiresPageReload: function (id) {
            var entry = registry.get(id);
            return tainted.has(id) || !!(entry && (entry.grant.sendGuard || []).length);
        },

        // 設定/更新某 id 的 grant（register 前必須先有 grant，否則 register 會被拒）
        setGrant: function (id, grant) {
            if (typeof id !== 'string' || !grant) return false;
            window.__nakiPluginGrants = window.__nakiPluginGrants || {};
            window.__nakiPluginGrants[id] = grant;
            return true;
        },

        // 熱停用：從 registry 移除、清 grant、歸零失敗計數。回可觀測結果。
        // onDisable 內可能已註冊同 id 的新實例：有新實例就不清它的失敗計數與 grant；只換 grant、沒有重新註冊時照刪（第十輪第 2 條，與契約一致）
        disable: function (id) {
            var entry = registry.get(id);
            var wasRegistered = registry.delete(id);
            cleanup(entry);
            if (!registry.has(id)) {
                failures.delete(id);
                if (window.__nakiPluginGrants) delete window.__nakiPluginGrants[id];
            }
            pluginLog(id, 'disabled（熱停用，免 reload）');
            return { ok: true, wasRegistered: wasRegistered };
        }
    };

    window.__nakiPlugins = api;
    console.log('[Naki Plugins] naki-plugins.js 已載入（apiVersion 1，Phase 1 observe）');
})();
