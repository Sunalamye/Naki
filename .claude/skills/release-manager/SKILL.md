---
name: release-manager
description: Build, verify, package and release the macOS and iOS versions of Naki. Use when preparing a candidate, DMG, ZIP, IPA, version upgrade or GitHub release.
allowed-tools: Read, Glob, Grep, Write, Edit, Bash
---

# 發布 Naki

只在使用者授權的範圍內執行。製作安裝包和公開發布是兩個分開的動作。使用者只要試包時，停在 `--prepare`。`--yes` 只略過終端確認。

## 先決定範圍

1. 從 `git status --short --branch`、`git log`、上一版 Release 和本版開發記錄確認實際差異。修正錯誤使用 patch 版，新增使用者功能使用 minor 版。影響相容性的變更先說明升級方法。
2. 逐項查看專案與 `Package.resolved`。目前包含 MortalSwift、MCPKit、MiaiCoreML。需要連動的套件先在開發副本用候選提交驗證，再獨立完成套件驗收和發布。確認公開標籤能解析，才鎖定主程式的版本與提交。模型 2613 有獨立的發行版本與遠端清單。
3. 在私有副本一起更新所有 `MARKETING_VERSION`、README 版本徽章與 CLAUDE.md 的 App version。MCP 讀取 App 的實際版本。正式驗收前提交並核對作者與提交者的 GitHub noreply 身分，不更改全域 Git 設定。
4. 檢查狀態轉換表、回歸測試、異變矩陣及未驗證範圍。開發期間先跑受影響案例，固定候選提交後依[驗收指引](references/reference.md)完整重跑。

## 打包與發布

`EVIDENCE`、`DIST` 是原始碼外的私有目錄，`VERSION` 不帶 v。依[驗收指引](references/reference.md)設定 SDK、套件路徑、模型及外掛副本。先解析公開依賴。

```sh
RUN=.claude/skills/release-manager/scripts/release.sh
bash "$RUN" "$VERSION" --prepare --evidence "$EVIDENCE" --out "$DIST"
bash "$RUN" "$VERSION" --verify --evidence "$EVIDENCE" --out "$DIST"
```

`--prepare` 在全新目錄中建置兩個平台。掛載唯讀 DMG、解開 ZIP 和 IPA，核對版本、最低系統、arm64、簽署狀態、可執行檔與 App 內容。內建模型須與鎖定的 MortalSwift 相符。成功的安裝包位於 `$DIST/artifacts`。

`--verify` 重讀原始日誌和清單，檢查提交、套件、測試名單、隔離與清理紀錄、異變前後基準、逐項斷言、組件雜湊和三份安裝包。失敗就保留證據、修正原因。來源異動後使用新候選提交重新驗收。

## 發行說明與對外操作

用同專案的 `release-notes` 技能起稿，先說這版對使用者最重要的改變，再列實際新增、修正和行為變更。逐條對照提交、實作紀錄與產物。保留確實存在的限制，禁止自動生成提交清單充當發行說明。

正式發布只在乾淨的 main、來源與驗收提交一致、已確認目標為 Sunalamye/Naki 時執行。

```sh
bash "$RUN" "$VERSION" --publish --evidence "$EVIDENCE" --out "$DIST" --notes-file "$NOTES"
```

腳本重新驗收、在暫存副本檢查發行說明與相鄰標籤，再一次推送 main 和新標籤。核對 GitHub 草稿的內文、資產名和 SHA-256 後公開，最後從公開連結重新下載三份檔案並比對。回報提交、Release 網址、安裝包摘要、未驗證範圍及仍存在的問題。

## 中斷與恢復

- 本機建置或驗證失敗時，不清空現有 build、dist，不還原他人的工作樹。先確認失敗步驟、日誌和私有輸出目錄。新一輪使用新目錄。
- 推送後失敗時，先查看遠端 main、標籤解參照、GitHub 草稿和資產。只有同一提交、相同文字、相同資產才可重試發布步驟。部分上傳先確認草稿，再補齊缺檔並驗證摘要。
- 已公開的標籤與二進位檔不改寫。需要更正程式時，使用新版本重新驗收。只有說明文字錯誤時，依授權範圍使用發行說明流程修正。
- App 啟動問題要另查 Release 版本和實際依賴。曾有僅在 Release 發生的問題。能編譯和封裝無法代替實機啟動紀錄。
