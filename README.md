# agy-account-swap（`agy-swap`）

> ## ⚠️ 風險聲明（請先讀完再使用）／ Read this first
>
> **Google 官方的 Antigravity FAQ 明確寫著，原文如下：**
>
> > "Wrapping agy inside third-party coding agents or applications, or automating account rotation, is not supported under consumer plans"
>
> 這個工具做的事，正好就是「自動輪替帳號（automating account rotation）」，而且通常會被包進其他程式或腳本裡使用。依上面這句話，這**不受官方支援**；使用第三方工具、或自動輪替帳號，**可能導致你的 Google／Antigravity 帳號被限制或停權**，而且停權可能同時影響你名下其他 Google 服務的使用體驗。
>
> - **一切風險由使用者自行承擔。** 本倉庫的作者與貢獻者不對帳號被停權、資料遺失、額度損失或其他任何後果負責（見 `LICENSE` 的免責條款）。
> - 請先用**不重要的帳號**試，不要拿你的主要帳號冒險。
> - 條款可能隨時改變；使用前請自行重新查閱 Google 目前的條款與 FAQ，確認你的方案與用法。
> - 這份文件描述的是工具「怎麼運作」，不是在鼓勵或保證它可以繞過任何限制。
>
> **English summary:** Google's official Antigravity FAQ states that wrapping `agy` inside third-party coding agents or applications, or automating account rotation, is **not supported under consumer plans**. This tool automates exactly that kind of account rotation, so using it may get your account restricted or suspended. **You use it entirely at your own risk**; the authors accept no liability. Try it with throwaway accounts first, and re-read Google's current terms before using it.

---

`agy-swap` 用於在單一 macOS 鑰匙圈活躍格（service `gemini`／account `antigravity`）與 `agy-swap/<帳號>` 備份格之間安全切換 `agy` 登入帳號。

- 平台：macOS 13+（直接操作 macOS 鑰匙圈與程序列表）。
- 語言與相依：Swift 5.9、不使用第三方套件。
- 不會把任何憑證內容寫進紀錄檔；切換過程有交易日誌（`journal.json`），中斷後可自動復原。

## 快速開始

```bash
# 1. 編譯正式版（不要帶 --product，會連測試版一起編）
swift build -c release

# 2. 簽章並安裝（見下面「固定 Code Signing Identifier」；必須由本人在終端機執行）
SIGN_IDENTITY="Apple Development: Your Name (ABCDE12345)" BUNDLE_ID=com.example.agy-swap ./sign-install.sh

# 3. 第一次使用：對每個帳號各登入一次 agy，登入完成後立刻存成備份（必須手動，一個帳號一次）
#    （先確認沒有 agy 在跑）
agy-swap save <帳號名稱>      # 帳號名稱限 [A-Za-z0-9_-]，最長 32 字元

# 4. 看狀態
agy-swap status
```

之後要手動切換就用 `agy-swap use <帳號>`；要讓程式自動切換，見下一節。

## 怎麼接（讓你的包裝程式自動輪替）

`agy-swap` 本身不去判斷「額度用完了沒」，它只提供**記帳與切換**的指令；判斷與重試由你的包裝腳本負責。流程是：

1. **問要不要換（`need`）**：呼叫前先問目前的帳號在某個池（`gemini`／`claude-gpt`／`argon`）還有沒有額度：
   ```bash
   agy-swap need gemini
   ```
   只讀、不改任何東西，輸出一行（空白分隔）：
   - `ok <帳號> <gen>`：目前帳號可用，直接跑。
   - `switch <目標帳號> <gen>`：目前帳號在這個池已被標記用完，建議切到 `<目標帳號>`。
   - `none <最早可用 ISO 時間|invalid>`：所有帳號這個池都用完（或都失效），最早會在該時間恢復；包裝腳本應放棄或等待。
   - `unknown <gen>`：現用格對不上任何已存備份（不知道現在是誰）——建議直接跑，並**停用**這次的自動輪替（因為無法歸因）。
   - `mismatch <gen>`：記錄的帳號和實際登入不一致，視同可跑，但歸因時以 `run` 的 `--an-file` 為準。
   `gen` 是世代計數，每次切換都會加 1，後面的 `mark`／`switch-for` 都要帶回它，用來避免「別的程序已經換過帳號」造成誤標。

2. **需要換就換（`switch-for`）**：
   ```bash
   agy-swap switch-for gemini --from-gen <need 印出來的 gen> [--wait 15m]
   ```
   成功回 `0`。常見失敗碼：`75` 所有帳號用完、`3` 拿不到鎖、`4` 切換當下還有 agy 在跑（請先讓它結束）、`13` 切換後驗證失敗（已自動回切）。

3. **用 `run` 啟動 agy（不要直接執行 agy）**：
   ```bash
   agy-swap run --an-file /tmp/an.$$ [--expect-account <帳號>] -- <agy 的參數…>
   # 互動式前景使用：run --foreground -- <agy 的參數…>（不需要 --an-file）
   ```
   `run` 會登記這個 agy 程序（切換會等它結束，或拒絕在它執行期間切換），並把「**這次呼叫實際用的是哪個帳號、第幾世代**」寫進 `--an-file`，格式 `<帳號> <gen>\n`（對不上時寫 `unknown <gen>`）。`--expect-account X` 會在啟動前原子核對現用帳號，不是 X 就不啟動、回碼 `12`（用於「接續某個既有對話，必須用同一個帳號」）。
   - 要用 `--an-file` 的值（而不是 `need` 的值）來歸因，因為從 `need` 到真的啟動之間，別的程序可能已經切換過帳號。

4. **歸因與標記（你的包裝腳本判斷之後呼叫）**：
   - agy 的輸出看起來是**額度用完**（例如含 `RESOURCE_EXHAUSTED`／`quota` 字樣；實際字串請依你的 agy 版本自己調整）：
     ```bash
     agy-swap mark gemini --account <an-file 的帳號> --gen <an-file 的 gen> [--until <ISO 時間>]
     ```
     `--until` 預設 1 小時後；建議你的包裝腳本自己給一個上限（例如不超過 6 小時），避免 agy 回報的重置時間異常時把帳號鎖太久。
   - agy 的輸出看起來是**登入失效**（例如 `UNAUTHENTICATED`／`invalid_grant`）：
     ```bash
     agy-swap mark-invalid --account <帳號> --gen <gen>
     ```
   - 標記後再回到第 2 步（`switch-for … --from-gen <剛才的 gen>`）換帳號重試，通常設一個最大重試次數（例如帳號數）。
   - `an-file` 為 `unknown` 時，不要 `mark`／`mark-invalid`／`switch-for`（沒有可歸因的帳號）。

5. **第一次要先手動 `save` 每個帳號**（上面快速開始的第 3 步）。沒有至少兩個備份帳號，`switch-for` 會回 `76`（帳號不足）。

結束碼速查：`0` 成功、`2` 參數錯誤、`3` 鎖逾時、`4` 有 agy 在跑、`5` 等待逾時、`6` 身分不符、`7` 寫現用格失敗（會回滾；若連回滾都失敗會保留 `journal.json`）、`8` 寫備份格失敗、`9` 帳號重複、`10` 帳號不存在、`11` 現用憑證無效、`12` 現用帳號不是預期帳號、`13` 切換後驗證失敗、`75` 所有帳號用完、`76` 備份帳號不足、`127` 找不到 agy。

> 本倉庫沒有附完整的包裝腳本範例（沒有經過測試版加假 agy 實際驗證的版本，就不放進來，避免你照抄到沒驗過的東西）。上面五步是照一支實際使用中的包裝腳本整理出來的流程；想驗證自己寫的包裝腳本，請用 `agy-swap-test --test-dir <暫存目錄> --agy-bin <假 agy>`，不要直接拿真帳號試。

## 建置產物

`Package.swift` 定義兩個可執行產物與對應測試目標：

- `agy-swap`（正式版）：連結 `Security.framework`（僅用於備份格 `agy-swap/<帳號>`），現用格（`gemini/antigravity`）改經寫死的 `/usr/bin/security` 讀寫，`libproc` 程序列舉（`SystemProcessInspector`）與 `~/.local/state/agy-swap` 狀態目錄。拒絕 `--test-dir`、`--lock-wait`、`--agy-bin`、`--verify-retry-delay`、`--security-bin`、`--security-timeout`（結束碼 `2`）。
- `agy-swap-test`（測試版，編譯旗標 `AGY_SWAP_TEST`）：不連結 `Security.framework`、不含真實鑰匙圈實作與真實 `agy` 路徑；必須帶 `--test-dir <dir>`（否則結束碼 `2`），預設鑰匙圈改用 `<dir>/keychain/<service>/<account>`，若額外傳入 `--security-bin <路徑>`（可選 `--security-timeout <秒|時間>`）則現用格改走指定的假 `security` 執行檔、備份格仍走 `FileKeychainStore`；程序列舉改讀 `<dir>/procs`，狀態放在 `<dir>/state`。`SystemKeychainStore` 在測試建置中為替身型別，若被建立會寫入 `<test-dir>/real-keychain-touched` 並拋錯失敗。

## 建置與單元測試

```bash
# 編譯正式版與測試版
swift build -c release
swift build

# 執行 XCTest 單元測試（全程使用測試實作，不碰真鑰匙圈）
swift test
```

測試用的假 `security` 在 `Tests/fixtures/fake-security`（Python 3，只在測試目錄裡運作，不碰真鑰匙圈）。

## 現用格改走 `/usr/bin/security` 的原因與升級重驗前提

macOS 鑰匙圈項目的允許名單（ACL）會被「最後寫入者」覆寫為只剩自己：

- 現用格 `gemini/antigravity`：`agy`（Go 的 `zalando/go-keyring` macOS 實作）是透過啟動 `/usr/bin/security` 子程序讀寫（讀：`security find-generic-password -s gemini -a antigravity -w`；寫：`security -i` 經 stdin 下 `add-generic-password -U …`）。若 `agy-swap` 直接呼叫 `Security.framework` 的 `SecItemUpdate` 寫入，會把允許名單洗成只剩 `agy-swap`，下一次 `agy` 寫入又洗成只剩 `security`，導致兩邊輪流互踢、每次都跳鑰匙圈授權視窗。因此正式版 `agy-swap` 把現用格的所有讀寫改走寫死的 `/usr/bin/security`（密碼只經 `security -i` 的 stdin 傳入，不進 argv、環境變數、暫存檔或任何紀錄檔，並對錯誤訊息做值清理），讓現用格的寫入者永遠是 `security`。為防範 `security` 的行為限制：寫入值限可印 ASCII（`0x20`～`0x7E`，因真 `security find-generic-password -w` 對非 ASCII／不可印內容會改印十六進位而讀不回來，`agy` 真實值為 `go-keyring-base64:` 純 ASCII 不受影響）、`security -i` 命令列上限 `4000` bytes，且每次寫入退出 `0` 後都會再讀回逐位元比對，不一致或讀回失敗即視為寫入失敗。
- 備份格 `agy-swap/<帳號>`：僅由 `agy-swap` 自己讀寫，維持 `Security.framework` 直接存取不動。

**前提與升級後重新驗證步驟**：
此做法依賴 `agy` 目前自己也經 `/usr/bin/security` 讀寫 `gemini/antigravity`（`zalando/go-keyring`，值為 `go-keyring-base64:` 前綴純文字，寫入用 `security -i … add-generic-password -U`）。**`agy` 升級後若改了鑰匙圈寫法（例如改用 `Security.framework` 直接寫、或換值格式），必須重新驗證**：

1. 用 `strings` 檢查新版 `agy` 二進位檔是否仍含 `go_keyring`／`macOSXKeychain`（不讀取任何憑證內容）。
2. 在你本人在場時做實機確認：對 `security` 按「永遠允許」一次後，以 `agy-swap use` 往返切換 3 次，且每次切換之間跑 `agy -p /usage`，確認全程跳出 **0 個**鑰匙圈授權視窗。

## 固定 Code Signing Identifier 做法

正式版重新編譯後若要讓 macOS 鑰匙圈的「永遠允許」繼續有效，需使用**固定的** Code Signing Identifier 與**同一張**簽章憑證簽章；不要在沒有固定 `--identifier` 的情況下以 ad-hoc 重新簽章（每次簽章身分不同，鑰匙圈授權就失效，會一直跳視窗）。`sign-install.sh` 把這件事包起來，用環境變數指定你自己的值：

| 變數 | 必填 | 說明 |
| --- | --- | --- |
| `SIGN_IDENTITY` | 是 | 簽章憑證名稱，`security find-identity -v -p codesigning` 查得到，例如 `Apple Development: Your Name (ABCDE12345)` |
| `BUNDLE_ID` | 是 | 固定的 identifier，例如 `com.example.agy-swap`；之後每次重新簽章都要用同一個 |
| `TEAM_ID` | 否 | 若設定，簽完會檢查 `TeamIdentifier` 是否等於它 |
| `INSTALL_DIR` | 否 | 安裝目錄，預設 `$HOME/.local/bin` |

```bash
swift build -c release
SIGN_IDENTITY="…" BUNDLE_ID="com.example.agy-swap" TEAM_ID="ABCDE12345" ./sign-install.sh
```

腳本會：簽章 → 檢查 identifier（與可選的 Team）→ 若目的地已有舊版，檢查簽章憑證是否相同（不同就拒絕安裝，因為鑰匙圈授權不會延續）→ 以原子取代安裝。你也可以自己手動做：

```bash
codesign --force --sign "<你的憑證名稱>" --identifier "<固定 identifier>" --options runtime .build/release/agy-swap
codesign -dv --requirements - .build/release/agy-swap   # 確認 Identifier 與 TeamIdentifier
```

`agy-swap-test` 為測試隔離產物，不應使用此簽章或存取真鑰匙圈。

## 子指令一覽

- `status [--json]`：顯示目前狀態、`gen`、`switching`、`live_matches`、`last_switch` 與各帳號各池狀態。`--json` 欄位為 `{active, gen, switching, live_matches, last_switch, accounts:[{name, invalid, exhausted, verify_failures, verify_failed_at?}], recovery_pending?, accounts_error?}`（各帳號含 `verify_failures` 預設 `0`、`verify_failed_at` 僅 `verify_failures > 0` 時輸出；`recovery_pending` 僅 `true` 時輸出，代表殘留 `journal.json` 因鑰匙圈讀取失敗而未完成復原；`accounts_error` 僅讀取備份帳號清單失敗時輸出 `true`）。若偵測到殘留 `journal.json`，先嘗試拿 `lock`（最多 20 秒）完成中斷復原（遇鑰匙圈讀取失敗時保留 `journal.json`、照常回碼 `0` 並在輸出標註復原未完成）；若讀取備份清單遇鑰匙圈失敗，純文字顯示 `accounts: (讀取失敗，鑰匙圈暫時不可用)`、`--json` 加印 `accounts_error: true` 並保留既有欄位格式。
- `save <帳號>`：拿 `lock`，檢查無 agy/App 執行後，將現用格存成備份 `agy-swap/<帳號>`（不得與其他帳號重複），並清掉該帳號的 `invalid` 與 `verify_failures` 計數。
- `use <帳號> [--wait <時間>] [--no-verify]`：手動切換到指定已存帳號（步驟 1～9）。當記錄的 `active` 等於目標時會先核對現用格（`live_matches`）：與目標一致則碼 `0` 不動；若對得上別的備份帳號則走完整切換流程從該帳號切回目標，成功後 stderr 印「`記錄與實際登入不符，已重新切到 <帳號>`」；現用格讀不到或對不上任何備份時維持碼 `0` 不動，stderr 印警告「`無法確認實際登入帳號`」並於 `swap.log` 記 `unverified-live`。未帶 `--no-verify` 時，第 8 步成功後、放鎖前執行 4.12 切換後驗證（`agy -p=/usage --print-timeout 60s`）；認證失敗等 10 秒重驗一次，仍失敗則原地回切來源帳號、讀回核對、`gen+1`、目標 `verify_failures+1`、`swap.log` 記 `verify-failed` 並回結束碼 `13`（連續 2 次視為 `invalid=true` 且 `need` 排除；回切失敗沿用碼 `7` 並保留 `journal.json`）；無法判定則不回切、stderr 警告並回 `0`。
- `need <池>`：只讀判斷（殘留 `journal.json` 時亦先嘗試拿 `lock` 最多 20 秒復原），印出 `ok <帳號> <gen>`、`switch <目標> <gen>`、`none <最早ISO|invalid>`、`unknown <gen>` 或 `mismatch <gen>`；排除 `invalid` 與 `verify_failures >= 2` 的帳號。
- `mark <池> --account <A> --gen <N> [--until <ISO>]`：標記帳號某池用完（預設 1 小時後，取與既有記錄較晚者）。
- `mark-invalid --account <A> --gen <N>`：標記帳號登入失效。
- `switch-for <池> --from-gen <N> [--wait <時間>]`：自動切換帳號（預設 `--wait 15m`），第 8 步成功後一律執行 4.12 切換後驗證（不支援 `--no-verify`）。
- `run [--foreground] [--an-file <路徑>] [--expect-account <帳號>] [--agy-bin <假 agy>] -- <agy 參數…>`：啟動並登記 `agy`，透過 `spawn.lock` 共享鎖與切換協調（啟動前與取得 `spawn.lock` 後若見殘留 `journal.json` 先嘗試復原；取得 `spawn.lock` 後若非阻塞拿 `lock` 失敗，於自 `run` 開始計總計不超過 20 秒的剩餘時間內輪詢重試拿 `lock`，拿到即復原，仍拿不到則不啟動 `agy`、stderr 印「`殘留切換紀錄尚未復原且狀態鎖被占用`」、回碼 `3` 並釋放持有的鎖；復原遇鑰匙圈讀取失敗時保留 `journal.json`、stderr 印「`殘留切換紀錄無法復原（鑰匙圈讀取失敗）`」並回碼 `1` 不啟動 `agy`）。
  - `--an-file` 寫入現用格實際對得上的備份帳號（`live_matches`），對不上寫 `unknown <gen>\n`；非 `--foreground` 必填，`--foreground` 時可省略。
  - `--expect-account <帳號>`：拿到 `spawn.lock` 共享鎖後比對 `live_matches`，不符時不啟動子程序、stderr 印「`現用帳號是 <Y>，不是 <X>`」並回結束碼 `12`。
  - `--foreground`：不呼叫 `setpgid`（留在呼叫者的前景行程群組）；啟動子程序後忽略 `SIGINT`（讓子程序自行處理 Ctrl-C），`SIGTERM`／`SIGHUP` 仍轉給子程序並於 4 秒後 `SIGKILL`。
- `register <pid>` / `unregister <pid>`：原子建立／刪除 `<state>/running/<pid>`（不拿 `lock`）。

## 測試模式檔案格式（`--test-dir <dir>`）

- `<dir>/keychain/<service>/<account>`：假鑰匙圈槽位原位元檔。
- `<dir>/procs`：假程序清單，支援 JSON 陣列（`[{"pid": 123, "path": "/tmp/fake-agy", "start_time": "2026-11-19T12:00:00Z"}]`、`{"processes": [...]}`）或純文字逐行 `<pid>\t<path>\t<start_time>`。
- `<dir>/inject.json`：錯誤與卡住注入，所有欄位皆可選：
  - `backup_write_fail` (`Bool`)：第 6 步寫備份格失敗（觸發碼 `8`）
  - `backup_list_fail` (`Bool`)：`listBackupAccounts` 失敗（`status` 測試用）
  - `live_write_fail` (`Bool`)：第 7 步寫現用格失敗（觸發回滾與碼 `7`）
  - `live_read_fail` (`Bool`)：讀取現用格失敗
  - `live_readback_mismatch` (`Bool`)：寫現用格後讀回比對回傳不同內容（觸發回滾與碼 `7`）
  - `live_rollback_fail` (`Bool`)：回寫原內容失敗（保留 `journal.json`，碼 `7`）
  - `live_rollback_readback_mismatch` (`Bool`)：切換後驗證回切讀回不一致（保留 `journal.json`，碼 `7`）
  - `run_hang_seconds` (`Double`)：`run` 持有 `spawn.lock` 共享鎖期間卡住的秒數
  - `register_wait_file` (`String`)：`run` 在呼叫 `register` 前等待該檔案建立（供測試同步子程序存活）
  - `verify_timeout_seconds` (`Double`)：覆寫切換後驗證的逾時秒數
- 環境變數 `AGY_SWAP_TEST_NOW`：在 `agy-swap-test` 注入目前 ISO 8601 時間（不影響真實等待逾時 `--wait` / `--lock-wait`）。
- CLI 旗標 `--lock-wait <duration>` 與 `--verify-retry-delay <duration>`：僅測試版可用，縮短等待鎖與認證失敗重驗延遲（支援 `ms`、`s`、`m`、`h`；`--verify-retry-delay` 亦接受 `0`/`0s`/`0ms`）。

## 授權

MIT，見 `LICENSE`。再次提醒：使用風險（包含帳號被限制或停權）由你自行承擔，見檔案最上方的風險聲明。
