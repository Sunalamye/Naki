# Naki 牌局狀態機修正與驗收

後續關於快照、配桌、回音、插件及錄影的處理，請看[重連與操作驗收](restore-and-action-implementation-notes.md)。以下保留當時測得的範圍。

2026-12-27，起點為 `main` 的 `33af703820c1a80ee46e845df30ba8f3ea609628`。這份紀錄以離線重現為準。前次盤點的 148 項包含流程、狀態投影、工具與腳本。本輪逐一處理其中已定位的十組分歧以及 agy 的三組修正建議。線上結果見[驗證邊界](#驗證邊界)。

## 哪些狀態可以跨過邊界

| 觸發 | 實際處理 | 可重現的檢查 |
| --- | --- | --- |
| 四麻建議立直，玩家最後選普通捨牌 | `YonmaPosition.declarationEncoding` 只暫時改宣言旗標和候選，編碼後在離開函式前還原。沒有把合成立直餵回正式事件流。 | `BundledCoreMLBotTests` 對照另一份已宣言局面的張量。預覽有 3 種捨牌，正式局面維持 14 種。再用實際 Core ML 模型比對下一巡。 |
| 逾時自動過、取消提示、切換模式 | 每次嘗試重查當批、座位、模式、三麻能力和是否已有新推薦。延遲期間若換局或切模式就撤銷。回覆成功只消化原批，換批可立刻送相同動作。 | `AutoPlayEngineTests`、`AutoPassDispatcherTests` 涵蓋異座、重試中關閉、成功回覆跨模式、相同動作換批和寬限期。 |
| 導覽、斷線、重播 | 連線狀態和事件共用 `SerialEventIntake`。導覽換入口，舊回呼、佇列和遲到的推論不能回填。斷線停止消費但保留歷史。換頁及新對局取消續場，非同步查詢後重查房間偏好。 | `NakiWebCoordinatorTests`、`AutoRematchEngineTests` 涵蓋排隊局末、保留的舊回呼、推論暫停中換頁、重連與換房。 |
| 開局無效或無法確認自家身分 | 僅在三或四人座位表中唯一綁定自家。手牌數量、牌值或座位不合法時阻止錯誤事件和一般操作進入舊局。封鎖延續到有效開局或還原。 | `LiqiParserFailureTests`、`Irc2BridgeTests` 檢查無效局首、重連、越界座位、對局結束與回音。 |
| 自家大明槓、暗槓、加槓或拔北 | 等到補摸才產生新決策。雲端需自家有效操作序號，混合模式還須本地有非空、非強制推薦。 | `Irc2BridgeTests.testHybridDaiminkanOnlyUploadsOnAuthorizedDrawAndDefersMarkerUntilDiscard` 串接合成 Liqi 封包、實際四麻模型與攔截的 HTTP。大明槓後 0 次，補摸後累計 1 次，下次有效摸牌累計 2 次。 |
| 宣言、局首、槓寶牌 | 和牌取消未受理宣言。新局清空待受理、上一捨牌、碰牌與延期寶牌。每人每局只扣一次立直點數。解析暗加槓、拔北的欄位 6。暗槓先翻再補摸，明槓／加槓延至捨牌、宣言或拔北前。四麻計入新指示牌的已見牌數。 | `Irc2BridgeTests`、`NativeBotControllerTests`、`BundledCoreMLBotTests`、`KyokuStreamAccumulatorTests` 檢查缺局末、同清單重送、同人重複受理及跨局。 |
| 即時授權、三麻搶北與四麻搶槓 | 舊序號仍更新局面，失效序號或即時缺序號不能發布推薦。三麻榮和目標取觸發玩家。四麻加槓把相同碰補成四張，他家加槓依聽牌和振聽開搶槓，見逃進同巡振聽。 | `AkagiSanmaBotTests`、`NativeBotControllerTests`、`NakiWebCoordinatorTests`、`BundledCoreMLBotTests` 覆蓋序號換批、拔北與上一捨牌者不同、搶槓及振聽。 |
| 局末確認 | `ConfirmPhase` 為 `idle → pending → abandoned`，新局或終局回 `idle`。受理與未受理共用初送和最多三批重送，每批最多六次。受理後預設等 6 秒。無操作表也可告警。重複局末不能重開預算，舊回應不能替另一局確認。 | `AutoConfirmEngineTests` 用受控時鐘檢查從未受理、受理後無新局、回應跨局、重複局末及關閉模式。 |
| 還原與本機重播 | `syncGame` 可更新操作表但不計送牌回音。重連重播按收到的筆數扣雲端抑制額度，本地拋錯也扣。工作台離線重播在獨立控制器移除歷史序號，不得讀即時操作表。局終或視窗超過 512 筆就關閉該局上傳。 | `ReplayFingerprintTests` 對照版本庫內的錄影與既有指紋。`CloudBotTests` 驗證本地拋錯、第二段授權消失、422 退回及 429 重試。 |
| 開局首摸和三麻模型欄位 | 閒家 13 張配牌後補莊家一次 `tsumo("?")`。莊家 14 張拆成配牌和真實摸牌。中途快照不補虛構首摸。三麻的 `turnCount` 和 `riichiTile` 保留模型契約。 | `Irc2BridgeTests` 覆蓋兩種人數與莊閒。MortalSwift `SanmaFixtureParityTests` 以 26 個固定樣本比對 1,985 個決策點。 |

## agy 提出的其他細節

- **H7 與 H18** 涵蓋上表的協議順序、補摸、四麻宣言試算和搶槓。對照 Akagi v3.10.0 的[莊閒配牌](https://github.com/shinkuan/Akagi/blob/v3.10.0/src/bridge/majsoul/mod.rs#L1156-L1184)及[槓後翻牌](https://github.com/shinkuan/Akagi/blob/v3.10.0/src/bridge/majsoul/mod.rs#L657-L694)。422 診斷只記事件數及最後 12 個事件的類型，未知類型收斂為 `?`。
- **H3** 在自家 `ActionDealTile` 僅提供暗槓或拔北且推薦摸切／過時，透過 `inputOperation` 取消。副露取消走 `inputChiPengGang`。可和牌優先，未知或混合操作不能直接套用這個例外。
- **選牌與高亮** 保留雲端和本地的 `consumed`、槓種及 `pai`。`LiqiOperationSnapshot.meldChoice` 比對精確張數、紅五與候選原序，送出和高亮共用結果。加槓只標第四張。四麻多槓用第二組選牌 mask。無法唯一對照就不送該副露。如果同一批推薦中還有合法的捨牌或過，仍可依原規則改選。沒有其他合法動作就保留待處理操作。`AutoPlayActionExecutorTests` 驗證輸出資料，`WebSessionHighlightPublishTests` 驗證高亮資料。多槓第二階段以指定選牌測解碼及狀態還原。
- **雲端回應** 只有可取消且首選為 `none` 時，才把明確 `reaction: null` 解成過。缺欄位與不可取消時保留本地退路。通知按代碼每場去重，只記等級與代碼。`CloudProbeState` 用同一份查詢狀態處理自動探測及手動測試。設定改變或重查時清掉舊清單，過期回覆失效。成功取到清單而手填模型不可用時提示，保留使用者選擇。
- **插件移除** `RemovalConfirm` 在點擊當下也檢查 `[0.28, 4)` 秒視窗，舊計時器不能關掉新確認。檔案移除失敗保留原有啟用狀態與描述。`PluginRemovalConfirmTests`、`NakiRuntimeWiringTests` 用隔離目錄及偏好驗證。

## Decisions

1. 四麻修正在 Naki 的 `YonmaInference`，沿用 MortalSwift 0.6.0 公開的局面、觀測、解碼器和原模型。兩個 App target 都編譯這個檔案。套件來源、快取與版本鎖未改動。將來升版要重新比對搶槓、副露及追加指示牌，避免上游已處理後重複計算。
2. 即時協調器要求有效的自家操作序號。`AutoPlayGate` 對舊介面傳來的未知推薦來源仍保留相容行為，伺服器明確自家和牌優先。離線重播沒有當時的操作表，三麻無法據此還原所有可選副露或和牌。
3. 一般重連保留已知身分和局首封鎖。封鎖期間仍允許已確認自家座位的明確和牌、即時送牌回音及局末流程。整頁導覽清除身分與舊入口。
4. 立直第二段遇 429 最多短暫重試一次，仍限流就退回本地。沿用不因此開斷路器的規格。其他 HTTP 失敗保留退避。`reset` 清單場計數，設定改變才重建連線與健康狀態。

## Deviations

- 三麻 `turnCount = 0`、`riichiTile = nil` 是鎖定版 `Sources/AkagiSanma/SanmaAdapt.swift` 對 Rust 重播與訓練輸入的約定，保留此值。參考測試以授權後結果比對，另列 1 個只按牌形判斷的額外自摸候選和 5 個額外榮和視窗。這些項目不可當成伺服器已授權。
- 吃碰槓使用已知操作內從 0 起算的組合索引。沒有猜測額外 `tile` 欄位。精確候選不符或多種槓無法辨識時，不能直接猜第一種送出。歷史文件 [wp5 選槓調查](wp5-kan-select-implementation-notes.md) 列出的線上證據仍缺。
- 422 只留結構摘要，不記整副手牌、姓名、金鑰、伺服器任意文字或原始請求。換方案的模型提示不自動清空手填 ID。未更新和對局無關的大廳資料或遙測。
- 這輪用版本庫內匿名錄影、`ReplaySupport.run` 和既有 Python 指紋運算驗證事件流。沒有啟動連到帳號的 Debug App，也沒有對正在使用的 App 執行 `replay-check.sh`、配桌、建房或實際送牌。

## 測試與反向審閱

| 範圍 | 實測結果 |
| --- | --- |
| 乾淨基準 | 原提交 1,187 項通過。以 git archive 重建副本，再覆蓋工作樹變更，每份檔案逐一比對 SHA-256 及可執行權限。全新 DerivedData。 |
| macOS Debug | `NakiTests` 連續兩輪都通過 1,241 項，無跳過。相對基準新增 56 個測試名稱，其中 2 個替代舊預期，淨增 54。Swift 編譯警告按檔名與訊息去重，兩邊同為 11 種，無新增。 |
| 故意撤掉保護 | 隔離副本逐一反轉 19 項條件。每次只跑指定測試，均得到相應斷言失敗與退出碼 65。逐次還原及核對來源，兩輪完整測試均包含這 19 項。 |
| 協議基準 | 71 組樣本名稱不變。24 組無差異，44 組只補未知首摸。`newRound.kanDoraAfter` 另將未見前置槓的新增指示牌放到摸牌前。`newRound.sanmaOya` 將莊家修正為持有 14 張的座位 2。`snapshot.seatBeyondCount` 拒絕越界座位。原錄影決策指紋檔沒有修改。 |
| macOS / iOS Release | `Naki` arm64 本機 ad hoc 簽章建置並通過 `codesign --verify --deep --strict`。`Naki-M` 通用 iOS arm64 無簽章建置。兩者的 `weight.bin`、`akagi3p.safetensors` 分別與鎖定套件逐位元組相符。 |
| MortalSwift 0.6.0 | 相同提交的獨立副本，Debug 和 Release 各通過 60 項 XCTest 與 69 項 Swift Testing。兩者 1,985 點比對的 `mismatches=0`，`maxLogitDelta=1.5258789e-05`。差異範圍見上節。 |
| JavaScript 和介面 | keepalive 11、plugin 39、plugin-v2 21、plugin-v2-b2 279、plugin-v2-p4 24，合計 374 項通過。UI token 規則 7 項通過，字串目錄 405 個鍵無失敗。 |

替代的兩項舊預期是「沒有槓種時依固定優先順序送出」和「越界座位仍啟動全未知手牌」。新的測試分別要求保留操作、拒絕啟局。協議基準逐項比對，另以封包欄位、獨立模型狀態與原錄影指紋交叉檢查。

### 過程中發現並修正的驗證問題

- 第一次基準把暫存路徑的 `/tmp` 與 `/private/tmp` 混用，三個原始碼位置斷言失敗。改到使用者快取中的實體路徑，從原提交建立新副本與新 DerivedData，1,187 項通過才作為基準。
- 初版即時序號檢查套到 230 筆事件的離線錄影，四麻指紋從 32 筆決策降到 8 筆。改由離線入口移除歷史序號，再用原基線重測。初版多候選解析也會在其他候選損壞後誤選唯一剩餘者，已改成有歧義就拒絕。
- 其餘中間失敗包含舊錯誤文案契約、非同步 log 尚未寫完、測試字串被遮罩、設定測試建構式用錯。保留舊文案、改等佇列、分離測試值及改用實際建構式後重測。反向測試的檢查器也補識別 `XCTUnwrap` 及同檔多測試類別，未把編譯失敗算作抓到變異。

### 重跑方式

環境為 Apple Silicon、Xcode 27.0 (27A266a)、Swift 6.4、Node 22.22.0、Python 3.14.6。兩輪都使用 `MortalSwift 0.6.0 (da7238c)` 和 `MCPKit 0.2.1 (0bf9df9)`。插件為 `naki-plugins 651280e`。

下列命令在獨立的 Naki 工作副本內執行。`CHECK` 指向本次驗證專用的實體暫存目錄，`PACKAGES` 是已按 `Package.resolved` 備妥、與原快取分離的 SourcePackages 副本，`PLUGINS` 和 `MORTAL` 指向上述版本的獨立原始碼。先確認沒有同時執行的 Naki／Xcode 測試，另存測試偏好檔清單與雜湊。第一輪從空的 `DD` 開始。重驗基準時將專案還原到獨立的 `33af703` 副本，使用另一個空的建置目錄。

```bash
set -euo pipefail
export TMPDIR="$CHECK" NAKI_PLUGINS_DIR="$PLUGINS"
export TEST_RUNNER_CFFIXED_USER_HOME="$CHECK/home" TEST_RUNNER_HOME="$CHECK/home"
export TEST_RUNNER_NAKI_UI_TEST_KEYCHAIN_SERVICE="naki.tests.state.$(basename "$CHECK")"
export TEST_RUNNER_NAKI_PLUGINS_DIR="$PLUGINS"
mkdir -p "$CHECK/home"
DD="$CHECK/dd"
opts=(-project Naki.xcodeproj -derivedDataPath "$DD" -clonedSourcePackagesDirPath "$PACKAGES"
      -disableAutomaticPackageResolution -skipPackageUpdates -onlyUsePackageVersionsFromResolvedFile
      -parallel-testing-enabled NO -jobs 6 CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
      DEVELOPMENT_TEAM= COMPILER_INDEX_STORE_ENABLE=NO)
mac=(-scheme Naki -destination "platform=macOS,arch=arm64")
xcodebuild "${opts[@]}" "${mac[@]}" -configuration Debug test -only-testing:NakiTests
xcodebuild "${opts[@]}" "${mac[@]}" -configuration Release build
xcodebuild "${opts[@]}" -scheme Naki-M -destination generic/platform=iOS -configuration Release CODE_SIGNING_ALLOWED=NO build
xcodebuild "${opts[@]}" "${mac[@]}" -configuration Debug test -only-testing:NakiTests
for mode in debug release; do
  (cd "$MORTAL" && swift test --scratch-path "$CHECK/pm-dd" --disable-automatic-resolution -j 4 -c "$mode")
done
for suite in keepalive-regression plugin-regression plugin-v2-regression plugin-v2-b2-regression plugin-v2-p4-regression; do
  node "scripts/$suite.cjs" "$PLUGINS"
done
bash scripts/ui-token-gate.sh
python3 scripts/xcstrings-gate.py
```

驗收後比對原來的測試偏好檔雜湊，僅清理由本輪新增且已確認為空的測試檔，還原測試主程式的原始偏好。檢查暫存 App 註冊、程序、監聽埠、版本鎖、相鄰套件和 git 暫存區。原工作樹保留待審閱的程式、測試與文件，沒有提交或推送。

本機證據位於 `.swfd/logs/state-fixes-20261227/`，不進版控。`verification.json` 是各輪統計及原始輸出雜湊，`cases.txt` 列出兩輪都通過的測試，`manifest.sha256` 可在 Naki 根目錄用 `shasum -a 256 -c .swfd/logs/state-fixes-20261227/manifest.sha256` 核對。`bridge-fixtures.json` 是基準差異分類。`mutations.json` 含每個反向測試的相對路徑、正常來源雜湊、單一替換、測試名稱和結果。重跑反向案例時只在獨立副本進行。先核對來源雜湊，將唯一的 `before` 換成 `after`，只選 `-only-testing:NakiTests/<test>`，確認指定斷言失敗後還原檔案再做下一項。

## 驗證邊界

- **已驗證** 事件順序、牌局更新、模型輸入與本地結果、模擬 HTTP 次數及退路、請求組裝、失敗重試、過期回覆、插件移除失敗及兩端編譯。
- **未驗證** 原始 Mushin HTTP 422 的服務端判定。測試的 422 是指定的模擬回覆。未連線到實際推論服務，也未登入或送出真實牌局操作。
- **已知風險** 多種吃碰槓組合的原生 `index`／`tile` 解讀、立直後取消是否確實自動摸切、真實斷線或換頁時序及插件高亮仍需實機觀察。iOS 驗到未簽章的 Release 產物，未跑 iOS 實機或 UI 自動化。原有 Swift 警告尚在。
