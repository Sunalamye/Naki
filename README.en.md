<h1 align="center">
  <img src="command/Resources/Assets.xcassets/AppIcon.appiconset/Generated%20Image%20November%2030%2C%202025%20-%202_32PM%202.jpeg" width="52" height="52" align="middle" alt="">
  Naki（鳴き）
</h1>

<p align="center">
  <strong>Compare AI recommendations alongside your Mahjong Soul table.</strong><br>
  Local AI for three or four players on Mac, iPhone and iPad.
</p>

<p align="center">
  <a href="README.md">繁體中文</a> · <strong>English</strong> · <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <a href="https://github.com/Sunalamye/Naki/releases/latest"><img src="https://img.shields.io/github/v/release/Sunalamye/Naki?label=version&amp;color=green" alt="Latest release"></a>
  <a href="#quick-start"><img src="https://img.shields.io/badge/macOS-26%2B-255D91" alt="macOS 26 or later"></a>
  <a href="#quick-start"><img src="https://img.shields.io/badge/iOS-17%2B-255D91" alt="iOS or iPadOS 17 or later"></a>
</p>

<p align="center">
  <a href="#quick-start"><b>Download</b></a> · <a href="#play-modes">Modes</a> · <a href="#reading-the-sidebar">Sidebar</a> · <a href="#cloud-and-data">Cloud</a> · <a href="#for-developers">Docs</a>
</p>

> [!WARNING]
> **Choose Recommend before you start if you want to play manually.** On supported devices, a fresh install defaults to Auto and plays for you.<br>
> For research and learning only. Using Naki may violate Mahjong Soul’s terms and lead to a ban. Use only your own test account, never your main account.

<p align="center">
  <img src="docs/images/macos-decision.png" width="820" alt="East 2 on Mac. The sidebar recommends discarding East, followed by the One of Bamboo.">
</p>

**East 2, sitting South. Discard East or the One of Bamboo?** In the screenshot, the model ranks East first (61.8%) and the One of Bamboo second (20.5%). These percentages express the model’s preference for each move. They don’t predict your chance of winning. Check the available actions above them to see whether you can call a tile or declare riichi.

## Quick start

Naki puts Mahjong Soul and the decision sidebar in one window. The game needs an internet connection. AI runs on your device by default, without an API key, Python, Docker, browser extensions or a proxy.

| Device | Download and install |
| --- | --- |
| **Mac**<br>Apple silicon<br>macOS 26+ | [Naki.dmg](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.dmg) · [Naki.zip](https://github.com/Sunalamye/Naki/releases/latest/download/Naki.zip)<br>Open the DMG or unzip the ZIP, then drag Naki into Applications. |
| **iPhone / iPad**<br>iOS / iPadOS 17+<br>A12 chip or later | [Naki-M.ipa](https://github.com/Sunalamye/Naki/releases/latest/download/Naki-M.ipa)<br>Sign the file yourself and sideload it. |

The Mac app is not notarized by Apple. The IPA is unsigned. Check the [release notes and download source](https://github.com/Sunalamye/Naki/releases/latest) before installing.

1. **Choose a server.** Open Naki and select the CN, JP or International server for your account. Naki asks at launch by default. Change the server or clear a saved choice under **Settings → Connection**.
2. **Check the mode.** Choose **Recommend** in the toolbar to play manually. Naki remembers the setting across launches.
3. **Sign in with a test account.** During a game, the sidebar shows the top choice and alternatives when you have a decision to make. On an iPhone in landscape, look to the right of the table.

<details>
<summary>Server selection on Mac and iPhone</summary>

<p align="center">
  <img src="docs/images/server-picker-macos.png" width="48%" alt="Selecting a Mahjong Soul server on Mac">
  <img src="docs/images/server-picker-ios.png" width="48%" alt="Selecting a Mahjong Soul server on iPhone">
</p>

The interface supports Traditional Chinese, Simplified Chinese, English, Japanese and Korean. On Mac, use **Settings → General → Language**. On iPhone and iPad, choose the app language in system settings.

</details>

## Play modes

<table>
<thead>
  <tr><th align="left" width="132">Mode</th><th align="left">What happens</th></tr>
</thead>
<tbody>
  <tr><td><strong>Off</strong></td><td>You play. Suggestions are hidden.</td></tr>
  <tr><td><strong>Recommend</strong></td><td>You play. Naki shows suggestions.</td></tr>
  <tr><td><strong>Auto</strong></td><td>Naki shows suggestions, makes moves and confirms the next hand.</td></tr>
  <tr><td><strong>Full Auto</strong></td><td>Naki plays as in Auto and tries to queue again after the game.</td></tr>
</tbody>
</table>

- **iOS / iPadOS 17–25** offers Off and Recommend. All four modes are available on macOS 26+ and iOS / iPadOS 26+.
- **Full Auto can enter matchmaking immediately.** Pressing **Start** in the lobby can put you in the queue. Naki uses your matchmaking history, rank and preferences. It may select a room you haven’t played in before. Switch modes to stop future automatic queues.
- **Off hides recommendations and stops automatic play.** The model still runs in the background. To stop uploading game data to an inference service, also turn off **Cloud inference**.

## Reading the sidebar

<p align="center">
  <img src="docs/images/ios-decision.png" width="740" alt="Landscape iPhone with available actions, the top choice and alternatives beside the Mahjong Soul table">
</p>

- **Check the available actions.** Mahjong Soul determines which moves are legal. During automatic play, Naki checks the current options and prioritizes a win when the server allows it.
- **Compare the choices.** Percentages show how strongly the current model favors each move in this position. They do not measure the relative strength of different models.
- **Cancel during the countdown.** Next to **Best choice**, check the planned move, time remaining and progress bar. **Cancel** leaves this move to you. Automatic play resumes on the next decision. A tight server deadline can shorten or skip the wait. Sent moves cannot be recalled.
- **Expand the round summary.** Check scores, dora indicators, game format, the loaded model and version, compute setting and the source of the current suggestion.

Naki displays recommendations in the sidebar. The green tile highlights and hidden names in these older screenshots are now available through [plugins](#plugins).

<details>
<summary>Expanded round and model information</summary>

![Scores, dora indicators and model details on Mac](docs/images/macos-details.png)

![Expanded round summary on iPhone](docs/images/ios-details.png)

</details>

## Local models and game review

Naki offers multiple on-device models through a common inference interface. You can download, choose and manage models independently. Check each model’s source, license and usage guidance on the management screen and follow the rules of your game service.

Under **Settings → AI → Local models**, use the four-player and three-player menus to choose a built-in model or a compatible installed model for each table.

| Table | Default on device | Optional downloads |
| --- | --- | --- |
| Four players | Mortal | Miai 4p, 4p-H |
| Three players | AkagiSanma | Miai 3p |

1. Open **Manage models**. Naki shows local entries first and checks GitHub for a signed catalog. **Download model** fetches one FP32 file, about 46–47 MB. The manager shows each version, source and license. You can update, cancel a download, download again or remove a model. A failed or cancelled update keeps the previous working version.
2. After verification, compilation and a test prediction, return to **Local models** to select the model. Miai defaults to automatic device selection. CPU only and CPU and GPU use the same weights. Changes apply at the start of the next full hand or review. If you enable cloud inference, it takes priority during play.
3. In **Review a game**, select a recent recording or a complete `.mjai.jsonl` file. Naki detects the East-only or South format and saves it in the recording. When the format is unknown or missing in older files, Miai asks you to choose it just for that game. Select a seat first if the file has no `id`. Installed models work offline for reviews.

The creator of [Miai Mahjong by nanomena](https://riichi.miai.moe/) asks players to avoid real-time assistance in online games against other people. See the [fair-play guidance](https://github.com/nanomena/mikiri/releases/tag/v2613) and [Miai Model License 1.0](https://github.com/Sunalamye/MiaiCoreML/blob/main/licenses/MODEL-LICENSE.txt). The [Core ML conversion and downloads](https://github.com/Sunalamye/MiaiCoreML) are maintained separately.

## Cloud and data

**Cloud inference is off by default.** When you enable it, each request sends the events of the current hand so far, **including your concealed tiles**, to the inference service you choose. Player names are replaced with placeholders. Naki stores the API key in the system Keychain.

<details>
<summary>Set up cloud inference and check which model is active</summary>

1. Open **Settings → Developer → Cloud API**. On iPhone and iPad, expand **Developer** first.
2. Verify the server URL, enter the key and select **Test Connection**. The default is Akagi’s `https://mjapi.shinkuan.me`. You can also use a compatible service you host. Do not enter the Mahjong Soul game URL here.
3. Under **Settings → AI → Cloud inference**, select a model and enable the service. The sidebar shows the destination host and the source of the current suggestion.
4. If the service times out or rate-limits a request, Naki falls back to a local model when available and shows a notice. You can also switch back using the cloud control in the toolbar.

<p align="center">
  <img src="docs/images/settings-developer.png" width="48%" alt="Cloud API, key and connection test in Developer settings on Mac">
  <img src="docs/images/settings-ai.png" width="48%" alt="Cloud model selection in AI settings on Mac">
</p>

![Cloud inference settings on iPhone](docs/images/ios-settings-cloud.png)

If a key went to the wrong host, revoke it and get a replacement from the issuer. Changing the URL cannot recall a key already sent.

</details>

**Local records.** On Mac, `~/Library/Logs/Naki/` holds full logs for the last eight launches. When the match ends, Naki saves replay events in `games/`. A hand with a missing ending after a disconnect may be omitted. Replays can outlast the logs. Remove keys, sign-in details, account identifiers and private game data before sharing a report.

## Plugins

Select the puzzle-piece icon in the toolbar to manage plugins. Import a `plugin.json` URL over HTTPS, or place a plugin in `~/Library/Application Support/Naki/Plugins/<id>/` on Mac. Plugins can highlight recommended tiles and hide player names.

Most plugins can be turned on and off immediately. For plugins marked **reload required**, enabling, updating and changing settings take effect the next time the game page loads. Disabling stops the plugin immediately. Any active protection against outgoing requests stays in place until reload. Wait until your match ends before reloading.

**Install only plugins you trust.** Plugins share the game’s JavaScript environment and can access page data. L1 can observe events, L2 can change what you see locally and L3 can submit actions on your account. L3 is off by default and requires separate confirmation. These permissions cannot isolate malicious code.

<details>
<summary>Plugin manager and general settings</summary>

![Installed plugins and import controls](docs/images/plugins.png)

<p align="center">
  <img src="docs/images/settings.png" width="48%" alt="Language, appearance and update settings on Mac">
  <img src="docs/images/settings-connection.png" width="48%" alt="Connection and server settings on Mac">
</p>

![General settings on iPhone](docs/images/ios-settings-general.png)

</details>

## For developers

Check the [release notes](https://github.com/Sunalamye/Naki/releases) for fixes in a specific download. The [verification record](AUDIT.md) tracks tests on the source tree and identifies gaps in reconnection, live play and device coverage.

| Topic | Guides |
| --- | --- |
| Event flow | [Architecture and data flow](docs/architecture-deep-dive.md) · [Unity and Liqi](docs/majsoul-unity-protocol.md) |
| State and replay | [MCP tools](docs/mcp-server-guide.md) · [HTTP API](docs/debug-api-help-endpoint.md) |
| Plugins | [Plugin API](docs/plugin-api-v1.md) · [Design and permissions](docs/plugin-system-design.md) |
| Models and UI | [Cloud inference API](docs/reference/akagi-inference-api.md) · [Documentation index](docs/README.md) |

<details>
<summary>Build and test the macOS app from source</summary>

Use Xcode 26 or later on an Apple silicon Mac. Quit Naki before running tests to avoid a second instance. Some tests require `python3`.

```sh
git clone https://github.com/Sunalamye/Naki.git
cd Naki
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Release build
xcodebuild -project Naki.xcodeproj -scheme Naki -destination 'platform=macOS,arch=arm64' -configuration Debug -parallel-testing-enabled NO -only-testing:NakiTests test
```

The iOS scheme is `Naki-M`. The [replay regression test](NakiTests/ReplayFingerprintTests.swift) shows how to compare decisions on a recorded game.

</details>

<details>
<summary>Inspect the local service and connect an MCP client</summary>

Check the service status and port under **Settings → Developer → MCP Server**. HTTP and MCP share the loopback interface. The default port is `8765`. These requests only read state.

```sh
curl http://127.0.0.1:8765/status
curl http://127.0.0.1:8765/bot/status
curl http://127.0.0.1:8765/game/ops
```

Use `http://127.0.0.1:8765/mcp` with an HTTP MCP client. Discover tools with `tools/list`. Connect only trusted clients. Some tools can make game moves or start matchmaking.

</details>

## License and credits

Naki uses [AGPL-3.0 with the Commons Clause](LICENSE). The additional condition restricts sales. Review the full terms before using or redistributing the software.

- [Mortal](https://github.com/Equim-chan/Mortal) and [MortalSwift](https://github.com/Sunalamye/MortalSwift) supply the four-player model and Swift inference.
- [Akagi](https://github.com/shinkuan/Akagi) supplies the three-player model (Apache 2.0) and cloud protocol. [RiichiEnv](https://github.com/smly/RiichiEnv) is the reference for three-player rules. See `Sources/AkagiSanma/LICENSE-Akagi.txt` in MortalSwift for notices.
- The sidebar uses FluffyStuff’s [riichi-mahjong-tiles](https://github.com/FluffyStuff/riichi-mahjong-tiles) (CC0 1.0). [Tile reference](docs/third-party/riichi-mahjong-tiles.md)

Naki is an independent research project with no affiliation with or endorsement by Mahjong Soul, Catfood Studio or Yostar. Third-party names and assets belong to their owners. The software comes as is, without warranty. No mode guarantees account safety. Check the game rules and applicable local laws. You assume the risks of use.

[Report an issue](https://github.com/Sunalamye/Naki/issues) · [Star History](https://star-history.com/#Sunalamye/Naki&Date)
