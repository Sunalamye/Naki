<h1 align="center">
  <img src="command/Resources/Assets.xcassets/AppIcon.appiconset/Generated%20Image%20November%2030%2C%202025%20-%202_32PM%202.jpeg" width="52" height="52" align="middle" alt="">
  Naki（鳴き）
</h1>

<p align="center">
  <strong>在雀魂牌桌旁，比較這一手的 AI 建議。</strong><br>
  Mac、iPhone 和 iPad 都能在本機分析三麻與四麻。
</p>

<p align="center">
  <strong>繁體中文</strong> · <a href="README.en.md">English</a> · <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <a href="https://github.com/Sunalamye/Naki/releases/latest"><img src="https://img.shields.io/badge/version-2.22.1-green" alt="最新發行版"></a>
  <a href="#快速開始"><img src="https://img.shields.io/badge/macOS-26%2B-255D91" alt="macOS 26 以上"></a>
  <a href="#快速開始"><img src="https://img.shields.io/badge/iOS-17%2B-255D91" alt="iOS 或 iPadOS 17 以上"></a>
</p>

<p align="center">
  <a href="#快速開始"><b>下載安裝</b></a> · <a href="#操作模式">模式</a> · <a href="#看懂推薦">看懂推薦</a> · <a href="#雲端與資料">雲端</a> · <a href="#給開發者">開發文件</a>
</p>

> [!WARNING]
> **只想看建議，開局前先選「推薦」。** 在支援自動操作的裝置上，首次安裝預設為「自動」，會替你出牌。<br>
> 僅供學習與研究。使用 Naki 可能違反雀魂服務條款，導致停權或永久封禁。請只用自己的測試帳號，勿用主帳號。

<p align="center">
  <img src="docs/images/macos-decision.png" width="820" alt="Mac 上的東二局。右側欄建議南家先打東，次選是一索。">
</p>

**東二局，你是南家。打東，還是打一索？** 圖中右欄把打東排在第一位（61.8%），打一索排第二（20.5%）。百分比代表模型對這一步的偏好，無法用來估算和牌機率。想知道當下能不能碰、槓或立直，先看上方的「可用動作」。

## 快速開始

Naki 把雀魂和推薦側欄放在同一個視窗。遊戲需要網路。AI 預設在本機運算，不需要 API 金鑰、Python、Docker、瀏覽器擴充功能或代理伺服器。

| 裝置與需求 | 下載與安裝 |
| --- | --- |
| **Mac**<br>Apple Silicon<br>macOS 26+ | [Naki.dmg](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.dmg) · [Naki.zip](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.zip)<br>開啟 DMG 或解壓縮 ZIP，把 Naki 拖到「應用程式」。 |
| **iPhone / iPad**<br>iOS / iPadOS 17+<br>A12 以上 | [Naki-M.ipa](https://github.com/Sunalamye/Naki/releases/latest/download/Naki-M.ipa)<br>自行簽署並側載。 |

Mac 版未經 Apple 公證，IPA 未簽署。安裝前請核對[發行說明與下載來源](https://github.com/Sunalamye/Naki/releases/latest)。

1. **選擇區服。** 開啟 Naki，選擇帳號所屬的國服、日服或國際服。預設每次啟動都會詢問，日後可到「設定 → 連線」切換或取消固定。
2. **確認操作模式。** 在工具列選「推薦」，由你自己出牌。模式會保留到下次啟動。
3. **登入測試帳號。** 進入對局後，輪到你決定時，側欄會列出首選與其他選項。iPhone 橫向使用時，決策欄在牌桌右側。

<details>
<summary>查看 Mac 和 iPhone 的區服選擇畫面</summary>

<p align="center">
  <img src="docs/images/server-picker-macos.png" width="48%" alt="Mac 選擇雀魂區服">
  <img src="docs/images/server-picker-ios.png" width="48%" alt="iPhone 選擇雀魂區服">
</p>

介面支援繁體中文、简体中文、English、日本語和 한국어。Mac 可到「設定 → 一般 → 語言」切換。iPhone 和 iPad 請在系統設定中選擇 App 語言。

</details>

## 操作模式

<table>
<thead>
  <tr><th align="left" width="104">模式</th><th align="left">對局時的行為</th></tr>
</thead>
<tbody>
  <tr><td><strong>關閉</strong></td><td>隱藏推薦，由你操作。</td></tr>
  <tr><td><strong>推薦</strong></td><td>顯示推薦，由你操作。</td></tr>
  <tr><td><strong>自動</strong></td><td>顯示推薦，自動操作並確認下一局。</td></tr>
  <tr><td><strong>全自動</strong></td><td>同「自動」，整場結束後嘗試再配桌。</td></tr>
</tbody>
</table>

- **iOS / iPadOS 17–25** 只有「關閉」與「推薦」。macOS 26 以上和 iOS / iPadOS 26 以上提供四種模式。
- **全自動會配桌。** 在大廳按「開始」就可能立刻排隊。Naki 會參考你先前的配桌紀錄、段位與偏好，也可能選到你沒打過的房間。切換到其他模式可停止後續自動配桌。
- **「關閉」會隱藏推薦並停止自動操作。** 模型仍在背景運算。如要停止把牌局資料送往雲端，請另行關閉「雲端推論」。

## 看懂推薦

<p align="center">
  <img src="docs/images/ios-decision.png" width="740" alt="橫向 iPhone 的雀魂牌桌，右側列出可用動作、首選與其他選項">
</p>

- **先看可用動作。** 雀魂伺服器決定這一步能做什麼。自動操作會核對當前可用動作，伺服器允許和牌時優先和牌。
- **再比較選項。** 百分比反映目前模型對同一局面各個動作的偏好。不同模型的分數不能直接用來比較牌力。
- **倒數時可以取消。** 「最佳選擇」旁會顯示預計動作、剩餘時間和進度條。按「取消」後，這一手由你操作，下一手恢復自動。伺服器時限不足時可能縮短或略過倒數。動作一旦送出便無法撤回。
- **點開局況摘要。** 查看點數、寶牌指示牌、賽制、本局實際載入的模型與版本、運算設定，以及這一手建議的來源。

內建推薦顯示在側欄。截圖中牌桌上的綠色標記和暱稱遮罩來自較早版本，現在可透過[插件](#插件)實現。

<details>
<summary>查看展開後的局況與模型資訊</summary>

![Mac 側欄展開後的點數、寶牌與模型資訊](docs/images/macos-details.png)

![iPhone 側欄展開後的局況摘要](docs/images/ios-details.png)

</details>

## 本機模型與牌譜複盤

Naki 提供多種本機 AI 模型及推論介面，使用者可依需求自行下載、選擇及管理模型。各模型的來源、授權條款及相關使用建議均可於模型管理頁面查看。使用者應自行確認並遵守所使用服務的相關規範。

在**設定 → AI → 本機模型**，分別用四麻、三麻的下拉選單選擇內建模型或已安裝的相容模型。

| 牌桌 | 內建預設 | 可選下載 |
| --- | --- | --- |
| 四麻 | Mortal | Miai 4p、4p-H |
| 三麻 | AkagiSanma | Miai 3p |

1. 開啟「模型管理」。Naki 先顯示本機資料，再向 GitHub 取得簽署清單。點「下載模型」才會下載該模型的一份 FP32 檔案，約 46–47 MB。管理頁可查看版本、來源和授權，也可更新、取消下載、重新下載或移除。更新失敗或取消時，原本可用的版本會保留。
2. 驗證、編譯和試算成功後，回到「本機模型」選用。Miai 的運算裝置預設「自動」，可改為「僅 CPU」或「CPU 與 GPU」，共用同一份權重。模型和裝置變更從下一個完整局首或下一次複盤生效。雲端推論開啟時，對局仍優先使用雲端。
3. 在「牌譜複盤」選擇最近的對局或完整的 `.mjai.jsonl`。對局自動辨識東風或半莊，並將賽制存入牌譜。舊牌譜沒有 `id` 時，先指定觀看座位。已安裝的模型可離線複盤。

**賽制與重連**　無法辨識賽制時，使用 Miai 才需要為本場指定。若錄影只記下臨時選擇，或舊牌譜缺少賽制，複盤時可重新指定。重連後的錄影若只有局中快照，Naki 會先檢查手牌、副露和事件順序。可還原的這一局由內建模型分析，下一個完整局首再嘗試使用已選的 Miai。

**裝置設定損壞**　若「運算裝置」下方出現修復提示，可保留原設定檔的備份並恢復預設值。已安裝的模型不必重新下載。

[Miai Mahjong by nanomena](https://riichi.miai.moe/) 的作者在[原始發布說明](https://github.com/nanomena/mikiri/releases/tag/v2613)中建議避免於線上真人對局使用即時輔助。這是公平遊戲建議。權重適用 [Miai Model License 1.0](https://github.com/Sunalamye/MiaiCoreML/blob/main/licenses/MODEL-LICENSE.txt)，[Core ML 轉換與下載](https://github.com/Sunalamye/MiaiCoreML)由獨立專案維護。

## 雲端與資料

**雲端推論預設關閉。** 開啟後，Naki 會在請求推薦時，把本局至今的對局事件送到你指定的推論服務，**包含自己的手牌**。玩家暱稱會換成代稱。金鑰存在系統鑰匙圈。

<details>
<summary>設定雲端推論，確認目前使用的模型</summary>

1. 到「設定 → 開發者 → 雲端 API」。iPhone 和 iPad 請先展開「開發者」。
2. 先確認伺服器網址，再填入金鑰並按「測試連線」。預設為 Akagi 的 `https://mjapi.shinkuan.me`，也可使用自己的相容服務。請勿填入雀魂遊戲網址。
3. 到「設定 → AI → 雲端推論」選擇模型並啟用。側欄會顯示資料送往哪個主機，以及這一手實際使用的模型。
4. 雲端逾時或限流時，若有可用的本機模型，Naki 會切回本機並顯示提示。也可用工具列的雲端開關手動切回。

<p align="center">
  <img src="docs/images/settings-developer.png" width="48%" alt="Mac 開發者設定中的雲端 API、金鑰與測試連線">
  <img src="docs/images/settings-ai.png" width="48%" alt="Mac 的 AI 設定與雲端模型選擇">
</p>

![iPhone 的雲端推論設定](docs/images/ios-settings-cloud.png)

若曾把金鑰送到錯誤的主機，請到發放金鑰的服務撤銷並重新申請。更改網址無法收回先前送出的金鑰。

</details>

**對局紀錄會留在本機。** Mac 的 `~/Library/Logs/Naki/` 會保留最近 8 次啟動的完整日誌。收到整場結束通知後，Naki 會把可重播的牌局另存到 `games/`。重連時缺了局末的那一局可能會被捨棄。舊日誌清理後，錄影仍可能保留。回報問題前請移除金鑰、登入資訊、帳號識別碼和手牌等私人資料。

## 插件

工具列的拼圖按鈕可管理插件。可用 HTTPS 的 `plugin.json` 網址匯入，或在 Mac 把插件放進 `~/Library/Application Support/Naki/Plugins/<id>/`。插件可以替推薦的牌上色，或隱藏玩家暱稱。

一般插件可以立即啟用或停用。**標有「下次重新載入」的插件**在遊戲頁面載入時才會套用啟用、更新和設定變更。停用會立即停止插件，已生效的送出保護會持續到重載。建議等對局結束再重新載入。

**只安裝你信任的插件。** 插件與遊戲共用 JavaScript 環境，能接觸頁面資料。L1 可觀察事件，L2 可改變本機顯示，L3 可代帳號送出動作。L3 預設關閉，需另行確認。這些權限無法隔離惡意程式碼。

<details>
<summary>查看插件頁面與一般設定</summary>

![插件清單與匯入入口](docs/images/plugins.png)

<p align="center">
  <img src="docs/images/settings.png" width="48%" alt="Mac 的語言、畫面與更新設定">
  <img src="docs/images/settings-connection.png" width="48%" alt="Mac 的連線與區服設定">
</p>

![iPhone 的一般設定](docs/images/ios-settings-general.png)

</details>

## 給開發者

想了解某個下載版本包含哪些修正，請看[各版發行說明](https://github.com/Sunalamye/Naki/releases)。[驗證紀錄](AUDIT.md)追蹤原始碼的測試進度，並標示重連、實際對局及裝置驗證的缺口。

| 主題 | 文件 |
| --- | --- |
| 推薦的產生過程 | [架構與資料流](docs/architecture-deep-dive.md) · [Unity 與 Liqi 協議](docs/majsoul-unity-protocol.md) |
| 牌局與重播 | [MCP 工具](docs/mcp-server-guide.md) · [HTTP API](docs/debug-api-help-endpoint.md) |
| 開發插件 | [插件 API](docs/plugin-api-v1.md) · [設計與權限](docs/plugin-system-design.md) |
| 模型與介面 | [雲端推論 API](docs/reference/akagi-inference-api.md) · [完整文件索引](docs/README.md) |

<details>
<summary>從原始碼建置與測試 macOS 版</summary>

在 Apple Silicon Mac 上使用 Xcode 26 以上。先結束正在執行的 Naki，避免測試時同時開啟兩份 App。部分測試需要 `python3`。

```sh
git clone https://github.com/Sunalamye/Naki.git
cd Naki
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Release build
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Debug -parallel-testing-enabled NO -only-testing:NakiTests test
```

iOS 專案使用 `Naki-M` scheme。想看如何用同一段對局紀錄比對決策，可從[重播回歸測試](NakiTests/ReplayFingerprintTests.swift)開始。

</details>

<details>
<summary>檢查本機服務與連接 MCP</summary>

到「設定 → 開發者 → MCP Server」確認服務狀態與連接埠。HTTP 與 MCP 共用本機回送介面，預設埠為 `8765`。下列查詢只讀取狀態。

```sh
curl http://127.0.0.1:8765/status
curl http://127.0.0.1:8765/bot/status
curl http://127.0.0.1:8765/game/ops
```

在支援 HTTP 的 MCP 用戶端填入 `http://127.0.0.1:8765/mcp`。可用 `tools/list` 查看工具。請只連接可信任的用戶端，部分工具能執行對局動作或配桌。

</details>

## 授權與致謝

Naki 採用 [AGPL-3.0 加 Commons Clause](LICENSE)，附加條款限制銷售。使用或散布前請閱讀完整條款。

- [Mortal](https://github.com/Equim-chan/Mortal) 與 [MortalSwift](https://github.com/Sunalamye/MortalSwift) 提供四麻模型與 Swift 推論能力。
- [Akagi](https://github.com/shinkuan/Akagi) 提供三麻模型（Apache 2.0）與雲端推論協議。[RiichiEnv](https://github.com/smly/RiichiEnv) 是三麻規則的參考實作。授權聲明見 MortalSwift 的 `Sources/AkagiSanma/LICENSE-Akagi.txt`。
- 側欄牌圖來自 FluffyStuff 的 [riichi-mahjong-tiles](https://github.com/FluffyStuff/riichi-mahjong-tiles)（CC0 1.0）。[牌圖對照表](docs/third-party/riichi-mahjong-tiles.md)

Naki 是獨立研究專案，與雀魂、貓糧工作室及 Yostar 無隸屬或代言關係。第三方名稱與素材歸各權利人所有。軟體按現狀提供，不附擔保。任何模式都無法保證帳號安全。請自行確認遊戲規則與當地法規，並承擔使用風險。

[回報問題](https://github.com/Sunalamye/Naki/issues) · [Star History](https://star-history.com/#Sunalamye/Naki&Date)
