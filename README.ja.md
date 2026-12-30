<h1 align="center">
  <img src="command/Resources/Assets.xcassets/AppIcon.appiconset/Generated%20Image%20November%2030%2C%202025%20-%202_32PM%202.jpeg" width="52" height="52" align="middle" alt="">
  Naki（鳴き）
</h1>

<p align="center">
  <strong>雀魂の卓を見ながら、AI が勧める次の一手を比較できます。</strong><br>
  四麻も三麻も、初期設定では Mac、iPhone、iPad の端末内で推論します。
</p>

<p align="center">
  <a href="README.md">繁體中文</a> · <a href="README.en.md">English</a> · <strong>日本語</strong>
</p>

<p align="center">
  <a href="https://github.com/Sunalamye/Naki/releases/latest"><img src="https://img.shields.io/github/v/release/Sunalamye/Naki?label=version&amp;color=green" alt="最新リリース"></a>
  <a href="#クイックスタート"><img src="https://img.shields.io/badge/macOS-26%2B-255D91" alt="macOS 26 以降"></a>
  <a href="#クイックスタート"><img src="https://img.shields.io/badge/iOS-17%2B-255D91" alt="iOS または iPadOS 17 以降"></a>
</p>

<p align="center">
  <a href="#クイックスタート"><b>導入</b></a> · <a href="#操作モード">モード</a> · <a href="#おすすめの見方">おすすめ</a> · <a href="#クラウドと対局データ">クラウド</a> · <a href="#開発者向け">開発</a>
</p>

> [!WARNING]
> **自分で打つ場合は対局前に「おすすめ」を選んでください。** 対応端末では初期設定が「自動」のため、Naki が代わりに打牌します。<br>
> 学習・研究用です。雀魂の規約に抵触し、アカウントが停止されるおそれがあります。メインアカウントは避け、ご自身のテスト用アカウントのみでご利用ください。

<p align="center">
  <img src="docs/images/macos-decision.png" width="820" alt="Mac での東2局。南家の打牌候補として、右側に東、次いで一索が表示されている">
</p>

**東2局、あなたは南家。東を切る？ それとも一索？** 画面右の第一候補は打東（61.8%）、第二候補は打一索（20.5%）です。数値はその局面でモデルが各手をどれだけ支持しているかを表します。和了率の推定には使えません。ポン、カン、リーチができるかは、候補の上にあるアクション欄で確認できます。

## クイックスタート

雀魂の卓とおすすめのサイドバーが一つのウインドウに収まります。ゲームにはインターネット接続が必要です。端末内での推論に API キー、Python、Docker、ブラウザ拡張機能、プロキシは不要です。

| 対応端末 | ダウンロードと導入 |
| --- | --- |
| **Mac**<br>Apple シリコン<br>macOS 26+ | [Naki.dmg](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.dmg) · [Naki.zip](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.zip)<br>DMG を開くか ZIP を展開し、Naki を「アプリケーション」にドラッグします。 |
| **iPhone / iPad**<br>iOS / iPadOS 17+<br>A12 以降 | [Naki-M.ipa](https://github.com/Sunalamye/Naki/releases/latest/download/Naki-M.ipa)<br>ご自身で署名してサイドロードします。 |

Mac 版は Apple の公証を受けていません。IPA は未署名です。導入前に[リリースノートと配布元](https://github.com/Sunalamye/Naki/releases/latest)をご確認ください。

1. **サーバーを選ぶ。** Naki を開き、アカウントに合わせて中国、日本、国際のいずれかを選びます。初期設定では起動のたびに選択画面が開きます。「設定 → 接続」でサーバーの変更や固定の解除ができます。
2. **モードを確認する。** 自分で打つときは、ツールバーで「おすすめ」を選びます。設定は次回の起動時にも引き継がれます。
3. **テスト用アカウントでログインする。** 対局中に判断が必要になると、サイドバーに第一候補とその他の候補が表示されます。iPhone を横向きにすると卓の右側に表示されます。

<details>
<summary>Mac と iPhone のサーバー選択画面</summary>

<p align="center">
  <img src="docs/images/server-picker-macos.png" width="48%" alt="Mac での雀魂サーバー選択">
  <img src="docs/images/server-picker-ios.png" width="48%" alt="iPhone での雀魂サーバー選択">
</p>

表示言語は繁体字中国語、簡体字中国語、英語、日本語、韓国語に対応しています。Mac では「設定 → 一般 → 言語」、iPhone と iPad ではシステム設定のアプリごとの言語で変更できます。

</details>

## 操作モード

<table>
<thead>
  <tr><th align="left" width="104">モード</th><th align="left">対局中の動作</th></tr>
</thead>
<tbody>
  <tr><td><strong>オフ</strong></td><td>候補を表示せず、自分で打ちます。</td></tr>
  <tr><td><strong>おすすめ</strong></td><td>候補を見ながら、自分で打ちます。</td></tr>
  <tr><td><strong>自動</strong></td><td>候補を表示し、打牌と次局への確認を自動化します。</td></tr>
  <tr><td><strong>全自動</strong></td><td>「自動」に加え、終局後に次の対局を探します。</td></tr>
</tbody>
</table>

- **iOS / iPadOS 17〜25** では「オフ」と「おすすめ」のみ選択できます。macOS 26 以降と iOS / iPadOS 26 以降では全モードが使えます。
- **全自動ではすぐにマッチングが始まることがあります。** ロビーで「開始」を押すと、Naki はこれまでのマッチング履歴、段位、希望条件をもとに卓を選びます。初めての部屋に入ることもあります。以降の自動マッチングを止めるには、別のモードに切り替えてください。
- **「オフ」で止まるのは候補の表示と自動操作です。** 推論はバックグラウンドで続きます。外部サービスへの対局データ送信も止めるには、「クラウド推論」もオフにしてください。

## おすすめの見方

<p align="center">
  <img src="docs/images/ios-decision.png" width="740" alt="横向きの iPhone。卓の右に可能なアクション、第一候補、その他の候補が並ぶ">
</p>

- **可能なアクションを確認する。** その場で選べる操作は雀魂のサーバーが決めます。自動操作では現在の選択肢を確認し、和了できるときは和了を優先します。
- **候補を比較する。** 割合は現在のモデルが同じ局面で各打牌をどの程度支持するかを示します。異なるモデルの強さをこの値で比較することはできません。
- **カウントダウン中にキャンセルする。** 「最善の選択」の横に予定の操作、残り時間、進捗バーが表示されます。「キャンセル」を押すと今回だけ手動になり、次の手から自動操作に戻ります。サーバーの制限時間が迫ると待ち時間が短くなるか省略されます。送信済みの操作は取り消せません。
- **局の概要を開く。** 各家の点数、ドラ表示牌、対局形式、この局で読み込まれたモデルとバージョン、演算設定、今回の提案の提供元を確認できます。

標準のおすすめはサイドバーに表示されます。以前の画面例にある牌の緑色の強調表示や名前の非表示は、現在は[プラグイン](#プラグイン)で実現できます。

<details>
<summary>局の概要とモデル情報を開いた画面</summary>

![Mac で点数、ドラ表示牌、モデル情報を確認](docs/images/macos-details.png)

![iPhone で局の概要を表示](docs/images/ios-details.png)

</details>

## ローカルモデルと牌譜解析

Naki は複数のローカル AI モデルと共通の推論インターフェースを提供します。必要に応じてモデルをダウンロードし、選択・管理できます。管理画面で各モデルの提供元、ライセンス、使用上のお願いを確認し、利用するサービスの規約を守ってください。

**設定 → AI → ローカルモデル**で四人麻雀と三人麻雀のメニューを開き、それぞれ内蔵モデルかインストール済みの対応モデルを選べます。

| 卓 | 内蔵の既定モデル | 追加ダウンロード |
| --- | --- | --- |
| 四人麻雀 | Mortal | Miai 4p、4p-H |
| 三人麻雀 | AkagiSanma | Miai 3p |

1. 「モデル管理」を開くと、端末の情報を先に表示し、GitHub で署名付き一覧を確認します。「モデルをダウンロード」を押すと、選んだモデルの FP32 ファイル 1 件（約 46～47 MB）を取得します。バージョン、提供元、ライセンスを確認でき、更新、キャンセル、再ダウンロード、削除もできます。更新に失敗した場合やキャンセルした場合も、利用中の旧版は残ります。
2. 検証、コンパイル、試験推論の完了後に「ローカルモデル」に戻って選択します。Miai の演算デバイスは既定で自動です。「CPU のみ」「CPU と GPU」に切り替えても再ダウンロードは不要です。変更は次の局の開始時または次の牌譜解析から反映されます。対局中は有効なクラウド推論が優先されます。
3. 「牌譜解析」で最近の対局か完全な `.mjai.jsonl` を選びます。東風戦か半荘戦かを自動判定し、牌譜にも保存します。判定できないときや古い牌譜に形式がないときは、Miai の利用時にその対局の形式を指定してください。`id` がなければ先に席を選びます。インストール後はオフラインでも解析できます。

[Miai Mahjong by nanomena](https://riichi.miai.moe/) の作者は、オンラインの対人戦でリアルタイムの助言を利用しないよう呼びかけています。[フェアプレーのお願い](https://github.com/nanomena/mikiri/releases/tag/v2613)と [Miai Model License 1.0](https://github.com/Sunalamye/MiaiCoreML/blob/main/licenses/MODEL-LICENSE.txt) を確認してください。[Core ML 変換と配布](https://github.com/Sunalamye/MiaiCoreML)は独立したプロジェクトで管理しています。

## クラウドと対局データ

**クラウド推論は初期設定でオフです。** 有効にすると、推論を依頼するたびに、その局の開始から現在までの対局データが指定のサービスに送られます。**自分の手牌も含まれます**。プレイヤー名は仮名に置き換えられます。API キーはシステムのキーチェーンに保存されます。

<details>
<summary>クラウド推論の設定と使用中のモデルの確認</summary>

1. 「設定 → 開発者 → クラウド API」を開きます。iPhone と iPad では先に「開発者」を展開してください。
2. サーバー URL を確認してからキーを入力し、「接続テスト」を押します。既定の接続先は Akagi の `https://mjapi.shinkuan.me` です。自分で用意した互換サーバーにも接続できます。雀魂のゲーム URL は入力しないでください。
3. 「設定 → AI → クラウド推論」でモデルを選び、クラウド推論を有効にします。サイドバーに送信先と各手の推論に使ったモデルが表示されます。
4. タイムアウトや利用制限が発生した場合、利用可能な端末内モデルに切り替わり、通知が表示されます。ツールバーのクラウドボタンでも切り替えられます。

<p align="center">
  <img src="docs/images/settings-developer.png" width="48%" alt="Mac の開発者設定にあるクラウド API、キー、接続テスト">
  <img src="docs/images/settings-ai.png" width="48%" alt="Mac の AI 設定でクラウドモデルを選択">
</p>

![iPhone のクラウド推論設定](docs/images/ios-settings-cloud.png)

誤った接続先にキーを送った場合は、発行元でキーを失効させて再発行してください。URL を変更しても送信済みのキーは回収できません。

</details>

**端末内の記録。** Mac では `~/Library/Logs/Naki/` に直近 8 回の起動分のログが残ります。対局の終了通知を受け取ると、再生用の記録を `games/` に保存します。切断で局の終了を確認できなかった場合は、その局が記録から外れることがあります。古いログが削除された後も記録は残る場合があります。不具合の報告前に、キー、ログイン情報、アカウント ID、手牌などの個人データを削除してください。

## プラグイン

ツールバーのパズルピースから管理画面を開きます。HTTPS の `plugin.json` の URL を指定するか、Mac では `~/Library/Application Support/Naki/Plugins/<id>/` に配置します。おすすめの牌の強調表示やプレイヤー名の非表示などに利用できます。

通常のプラグインはその場で切り替えられます。**再読み込みが必要なプラグイン**は、有効化、更新、設定の変更が次にゲーム画面を読み込んだときに反映されます。無効にすると動作はすぐに止まりますが、すでに有効になった送信保護は再読み込みまで続きます。再読み込みは対局が終わってから行ってください。

**信頼できるプラグインだけを導入してください。** ゲームと同じ JavaScript 環境で動作するため、ページ内のデータにアクセスできます。L1 はイベントの観測、L2 は端末内の表示変更、L3 はアカウントからの操作の送信が可能です。L3 は初期設定でオフになっており、有効にするには別途確認が必要です。この権限設定では悪意のあるコードを隔離できません。

<details>
<summary>プラグイン管理画面と一般設定</summary>

![プラグインの一覧とインポート画面](docs/images/plugins.png)

<p align="center">
  <img src="docs/images/settings.png" width="48%" alt="Mac の言語、画面、更新の設定">
  <img src="docs/images/settings-connection.png" width="48%" alt="Mac の接続とサーバーの設定">
</p>

![iPhone の一般設定](docs/images/ios-settings-general.png)

</details>

## 開発者向け

配布版ごとの修正内容は[リリースノート](https://github.com/Sunalamye/Naki/releases)をご確認ください。[検証記録](AUDIT.md)にはソースコードのテスト結果と、再接続、実際の対局、実機での未検証項目をまとめています。

| 項目 | ドキュメント |
| --- | --- |
| 候補が出るまで | [構成とデータの流れ](docs/architecture-deep-dive.md) · [Unity と Liqi](docs/majsoul-unity-protocol.md) |
| 局面と記録の再生 | [MCP ツール](docs/mcp-server-guide.md) · [HTTP API](docs/debug-api-help-endpoint.md) |
| プラグイン開発 | [プラグイン API](docs/plugin-api-v1.md) · [設計と権限](docs/plugin-system-design.md) |
| モデルと画面 | [クラウド推論 API](docs/reference/akagi-inference-api.md) · [ドキュメント一覧](docs/README.md) |

<details>
<summary>macOS 版のビルドとテスト</summary>

Apple シリコン搭載 Mac と Xcode 26 以降を使用します。テストでアプリが二重起動しないよう、先に Naki を終了してください。一部のテストには `python3` が必要です。

```sh
git clone https://github.com/Sunalamye/Naki.git
cd Naki
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Release build
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Debug -parallel-testing-enabled NO -only-testing:NakiTests test
```

iOS 版のスキームは `Naki-M` です。同じ対局記録を使って判断を比較する方法は[リプレイの回帰テスト](NakiTests/ReplayFingerprintTests.swift)で確認できます。

</details>

<details>
<summary>ローカルサービスの確認と MCP クライアントの接続</summary>

「設定 → 開発者 → MCP Server」で起動状態とポート番号を確認します。HTTP と MCP はループバック接続を共有し、標準のポートは `8765` です。以下のコマンドは状態を読み取るだけです。

```sh
curl http://127.0.0.1:8765/status
curl http://127.0.0.1:8765/bot/status
curl http://127.0.0.1:8765/game/ops
```

HTTP 対応の MCP クライアントに `http://127.0.0.1:8765/mcp` を設定します。ツール一覧は `tools/list` で確認できます。打牌やマッチングを実行できるツールもあるため、信頼できるクライアントだけを接続してください。

</details>

## ライセンスと謝辞

Naki のライセンスは [AGPL-3.0 と Commons Clause](LICENSE) です。追加条項により販売が制限されます。利用や再配布の前に全文をご確認ください。

- [Mortal](https://github.com/Equim-chan/Mortal) と [MortalSwift](https://github.com/Sunalamye/MortalSwift) を四麻のモデルと Swift での推論に使用しています。
- 三麻モデル（Apache 2.0）とクラウド推論プロトコルは [Akagi](https://github.com/shinkuan/Akagi) に基づきます。三麻のルール実装では [RiichiEnv](https://github.com/smly/RiichiEnv) を参照しています。ライセンス表記は MortalSwift の `Sources/AkagiSanma/LICENSE-Akagi.txt` をご覧ください。
- サイドバーの牌画像は FluffyStuff の [riichi-mahjong-tiles](https://github.com/FluffyStuff/riichi-mahjong-tiles)（CC0 1.0）です。[牌画像の対応表](docs/third-party/riichi-mahjong-tiles.md)

Naki は独立した研究プロジェクトで、雀魂、キャットフードスタジオ、Yostar との提携や公認はありません。第三者の名称や素材は各権利者に帰属します。本ソフトウェアは現状のまま無保証で提供されます。どのモードでもアカウントの安全は保証されません。ゲームの規約と地域の法令をご確認のうえ、自己責任でご利用ください。

[不具合を報告](https://github.com/Sunalamye/Naki/issues) · [Star History](https://star-history.com/#Sunalamye/Naki&Date)
