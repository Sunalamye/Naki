# 發布 Naki

發布使用 [release.sh](.claude/skills/release-manager/scripts/release.sh)。從專案根目錄執行，使用 `main` 分支。**腳本會提交版本變更、建立標籤、推送到 GitHub 並公開發布檔案。** 只要驗證修正或建置本機版本時，請依 [README 的開發者說明](README.md#給開發者) 執行測試和建置。

## 發布前檢查

- 確認要發布的變更已在 `main`，工作樹與暫存區乾淨。先核對遠端分支及標籤，若有分歧先檢查雙方提交，保留尚未整合的工作。
- 檢查 `Package.resolved` 鎖定的 MortalSwift、MCPKit 和 MiaiCoreML 提交，確認遠端可取得預期的版本。腳本只列出 MortalSwift 的版本摘要，不能代替核對。
- 需要 Xcode、macOS 與 iOS SDK、可用的 GitHub CLI，以及對目標專案的發布權限。確認此版需要的模型、測試與發行說明均已備妥。
- 腳本會清空 `build-test`、`build`、`build-ios`、`dist`，並使用固定的 `/tmp/naki_dmg` 和 `/tmp/naki_ipa`。先確定這些路徑沒有待保留資料，也沒有另一份建置或發布在使用。
- 發布說明檔可放在工作樹以外，避免未追蹤檔案造成前置檢查失敗。版本號用 `X.Y.Z`，不加 `v`。

## 本機模型變更

在隔離的 Naki 副本把 `MIAI_SDK_ROOT` 指向鎖檔對應的 MiaiCoreML 原始碼，執行 `python3 -B scripts/test_miai_mutations.py`。判讀異變時，等待逾時與斷言失敗同時出現的案例仍需重測。

1. 依 [MiaiCoreML 驗收指南](https://github.com/Sunalamye/MiaiCoreML/blob/v0.2.0/docs/VALIDATION.md) 準備隔離測試目錄、三份已驗證的 FP32 模型與確切套件提交。先跑正常基準及完整異變測試。測試前後都要核對清單、版本與檔案摘要。缺少測試模型時 XCTest 會跳過部分測試，不能當成發行驗收。
2. 先發布有變更的伴生套件。由 GitHub 重新解析三個套件，核對鎖檔及實際 checkout，不沿用本機映射。若清單有變更，核對正式網址上的簽章、版本和模型契約，逐項下載、安裝並在斷網下重用。模型與 SDK 的標籤獨立。
3. 在測試 scheme 指定 `NAKI_MIAI_FIXTURE_DIR`、`NAKI_TEST_RUN_ID`（獨立 UUID）、測試用鑰匙圈與暫存家目錄，使用正式依賴跑整套 `NakiTests`。確認無跳過、無失敗，再核對異變證據與最終版本。JavaScript 回歸需同時將 `NAKI_PLUGINS_DIR` 指向 naki-plugins，並將此目錄傳入 `plugin-regression.cjs`。
4. 正式建置使用原始 scheme。在打包副本中確認 macOS、iOS 套件都保留 Mortal 與 AkagiSanma，且不含 Miai 模型檔、清單或簽署私鑰。比對 DMG、ZIP 和 IPA 內容與 SHA-256，最後才發布主程式。

## 正式發布

將 `VERSION` 設為本次版本號，`NOTES_FILE` 設為已審閱的發行說明檔路徑。下列命令會進入正式發布流程。

```bash
bash .claude/skills/release-manager/scripts/release.sh "${VERSION:?}" --notes-file "${NOTES_FILE:?}"
```

1. 腳本檢查工作樹、本機標籤和 GitHub CLI 授權，接著執行 `NakiTests`。指定 `--yes` 會略過互動確認。
2. 更新 Xcode 的 `MARKETING_VERSION`、README 版本徽章和 `CLAUDE.md` 的 App 版本。重新建置 macOS Release，封存未簽名的 iOS Release，核對兩個 App 的 `CFBundleShortVersionString`。
3. 產生 `dist/Naki.dmg`、`dist/Naki.zip` 和 `dist/Naki-M.ipa`。需要時建立版本提交，再建立附註標籤 `vX.Y.Z`，推送 `main` 及標籤，最後建立 GitHub Release 並上傳三份產物。

## 核對與失敗處理

- 核對遠端 `main`、標籤指向的提交、GitHub Release 的版本及三份下載檔。只推送分支不會建立發行版。
- 版本更新後、建立標籤前的失敗會嘗試還原版本檔。這個動作無法撤銷已建立的提交，也不保證清掉已暫存的內容。先檢查 `git status`、暫存差異、最新提交和標籤。
- 分支推送、標籤推送及公開發布是分開的步驟。中斷時先確認遠端已完成哪幾步，再從缺少的步驟恢復。不要用舊產物覆蓋其他版本，也不要改寫已公開的歷史。

## 版本號規則

目前採用 [Semantic Versioning](https://semver.org/)。

| 版本 | 說明 |
|-----|------|
| MAJOR (X) | 不相容的 API 變更 |
| MINOR (Y) | 向下相容的功能新增 |
| PATCH (Z) | 向下相容的問題修復 |

- `1.0.0` → `1.0.1`：Bug 修復
- `1.0.1` → `1.1.0`：新增功能
- `1.1.0` → `2.0.0`：重大變更

## Commit Message 規範

```
<type>: <description>

[optional body]
```

| Type | 說明 |
|------|------|
| `feat` | 新功能 |
| `fix` | Bug 修復 |
| `docs` | 文件更新 |
| `refactor` | 重構 |
| `ci` | CI/CD 相關 |
| `chore` | 其他雜項 |
