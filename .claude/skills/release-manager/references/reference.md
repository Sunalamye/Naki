# Naki 驗收與發行指引

在 macOS、Xcode 26 或以上、Python 3.13、Node 22、Git 與 GitHub CLI 環境執行。從 Naki 根目錄開始。正式驗收在全新副本進行，檔案路徑使用絕對路徑。禁止使用個人模型目錄、鑰匙圈項目或真實遊戲資料當測試夾具。

## 準備來源

```sh
set -euo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
git status --short --branch
git log -1 --format='%H %ae %ce'
git var GIT_AUTHOR_IDENT
git var GIT_COMMITTER_IDENT
VERSION=2.22.1
PREV_TAG=v2.22.0
APP="$PWD"
RUN="$(mktemp -d)"
DIST="$RUN/distribution"
EVIDENCE="$RUN/evidence"
NOTES="$RUN/notes.md"
mkdir "$EVIDENCE"
export NAKI_PLUGINS_DIR="$RUN/naki-plugins"
git clone --no-checkout https://github.com/Sunalamye/naki-plugins "$NAKI_PLUGINS_DIR"
git -C "$NAKI_PLUGINS_DIR" checkout --detach "$(python3.13 -c 'import json; print(json.load(open("scripts/quality/javascript.json"))["plugins"])')"
```

確認上一步的工作樹、作者與提交者，再換成當版版本號與上一版標籤。設定 `MIAI_SDK_ROOT` 為從公開 tag 簽出的 MiaiCoreML 原始碼根目錄。需與 `Package.resolved` 的提交一致，目前為 [v0.2.1](https://github.com/Sunalamye/MiaiCoreML/tree/v0.2.1)。用該版本的[驗收指南](https://github.com/Sunalamye/MiaiCoreML/blob/v0.2.1/docs/VALIDATION.md)建立模型儲存庫和 SDK 原始驗收紀錄。將 `MIAI_SEED` 指向含簽署快取、三個已安裝版本且沒有個人偏好的測試儲存庫，`SDK_PROOF` 指向五組 SDK 原始證據。三個變數都要用絕對路徑。只需跑資源檢查或無介面的快速測試時，不必準備模型。

```sh
export MIAI_SDK_ROOT MIAI_SEED
python3.13 -m unittest discover -s scripts -p 'test_*.py'
python3.13 -m unittest discover -s scripts/experiments -p 'test_*.py'
python3.13 scripts/qa.py resolve "$EVIDENCE/resolve"
export NAKI_QA_PACKAGES="$EVIDENCE/resolve/SourcePackages"
```

這一步檢查專案的全部遠端來源及版本條件、鎖檔、公開 tag 對應的提交、SwiftPM 下載目錄與檔案樹。每次建置只調整副本內的本機 Git 物件參照及二進位依賴路徑。原始工作樹和快取均保留。設定 `insteadOf`、本機鏡像或未發布候選只能用於開發，不可用於正式解析。

## 開發期間

```sh
python3.13 scripts/quick_rules.py "$RUN/rules" --probe
python3.13 scripts/qa.py test "$RUN/related" --only MiaiIntegrationTests/testBridgeRuleResetsAndReconnect
python3.13 scripts/miai_mutations.py "$RUN/delta" --only '^reconnect-'
python3.13 scripts/mutate.py --diff "$PREV_TAG" --files LiqiParser --list
```

`quick_rules.py` 取用原始規則解碼器和同一個 XCTest，以 SwiftPM 檢查正常、故障注入和還原後結果。不建置 GUI。適合快速確認規則。跨元件行為仍要跑完整 App。舊的 `mutate.py` 在移除 `--list` 後也使用臨時目錄，請用 `--tests 類別/test方法`、`--limit` 和 `--out` 明確控制範圍。增量異變不合併到正式數字。

[加速實測與重現指令](../../../../docs/archive/notes/mutation-acceleration-implementation-notes.md)記錄七個代表案例。開發期間可使用 `scripts/experiments/benchmark.py dev`，每次指定新的證據目錄，用 `--reuse` 指向已完成的 `entries` 目錄。舊結果與新執行分開列示。異變配方可用 `scripts/experiments/relocate.py` 比對新版語法位置，找不到或位置不唯一的項目須重新審閱。

## 候選版

同時只啟動一個測試宿主。啟動 UI 測試前確認 Naki 與 8765 沒有被使用，保留桌面供測試操作。不要關閉使用者的程式來清場。執行器使用獨立 App ID、一次性偏好、專用鑰匙圈服務和模型副本。每個 UI 案例都有單獨的偏好檔並登記識別碼，避免上次切換語言或雲端設定影響下一次啟動。結束後保存屬於本次執行的新測試檔，再檢查延後寫入。若 macOS 要求本人驗證 XCTest，須待系統授權後重新執行，建置成功不能代替 UI 操作。

```sh
python3.13 scripts/qa.py resources "$EVIDENCE/resources" --release
python3.13 scripts/qa.py test "$EVIDENCE/test" --release
python3.13 scripts/qa.py ui "$EVIDENCE/ui" --release
mutantkit plan --project-root "$PWD" --config scripts/quality/mutantkit.yml --output "$RUN/plan.json"
python3.13 "$MIAI_SDK_ROOT/scripts/quality/mutantkit.py" . "$RUN/plan.json" scripts/quality/mutantkit.json
cp -cR "$SDK_PROOF" "$EVIDENCE/mutations"
python3.13 scripts/miai_mutations.py "$EVIDENCE/mutations/naki" --release
python3.13 "$MIAI_SDK_ROOT/scripts/quality/results.py" "$EVIDENCE/mutations" --app "$APP"
```

使用 MutantKit 1.4.0 時，先核對其產生的完整清單與本版審過的範圍和測試對應。修改 Swift 檔後如需更新範圍，檢查 `scripts/quality/mutantkit.json` 的 `scope`，將新對應另存成 JSON。用上面的匯入器加 `--scope 新對應.json` 並指定全新的輸出檔案，審閱後再替換清單。比較異變後完整檔案內容來去重。

UI 和單元測試須開始及通過所有預期案例。增量或完整異變都先後檢查基準，只採計指定測試完整執行後的斷言失敗。逾時、跳過、漏跑、崩潰、未處理錯誤及編譯失敗都需要排查並重驗。存活項先補邊界案例再重跑，任何等價結論都需附可審閱的來源、測試和檔案摘要，不加入檢出數。

正式驗收的每個異變都在單一隔離宿主逐項修改原碼並執行。只對個別異變使用 `-collect-test-diagnostics never`，保留原始測試輸出。前後基準、完整回歸與 UI 使用 Xcode 預設診斷。禁止以實驗快取、測試分支切換或純 Swift 結果抵扣正式項目。

## 封裝與公開

```sh
SCRIPT=.claude/skills/release-manager/scripts/release.sh
bash "$SCRIPT" "$VERSION" --prepare --evidence "$EVIDENCE" --out "$DIST"
bash "$SCRIPT" "$VERSION" --verify --evidence "$EVIDENCE" --out "$DIST"
bash .claude/skills/release-notes/scripts/draft-notes.sh "$PREV_TAG" HEAD > "$NOTES"
```

依 release-notes 技能人工整理說明。確認完整驗收通過後，將 main 快轉到同一個提交，保留相同的 SDK、模型及證據路徑。經授權再執行下方指令。

```sh
bash "$SCRIPT" "$VERSION" --publish --evidence "$EVIDENCE" --out "$DIST" --notes-file "$NOTES"
gh release view "v$VERSION" --repo Sunalamye/Naki --json name,url,assets,isDraft,isPrerelease
git status --short --branch
```

保留對應提交、完整輸出摘要、公開檔案校驗碼及未驗證範圍。測試機的偏好檔、完整日誌與下載網址中的臨時簽名留在私人紀錄。重新驗收要換新的輸出目錄，避免混用兩次結果。
