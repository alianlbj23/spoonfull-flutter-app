# 交接:App 多國語言 (i18n)

> 寫於 2026-11-25,分支 `feature/realsense-protocol`。給接手的 agent (Codex),假設你沒看過之前的對話。
> 專案整體的交接在 [HANDOFF.md](HANDOFF.md),進度在 [../PROGRESS.md](../PROGRESS.md)。這份只講多語這件事。

## 1. 需求

使用者要 App「有地方可以設定多國語言」。已確認的範圍:

- 語言:繁體中文 (原文、預設) + 英文、印尼文、菲律賓文、越南文、泰文。
- 範圍:**全部畫面**,包含管理員用的設定與校正頁、所有錯誤訊息。
- 翻譯由 AI 產生,使用者知道非中文的部分之後要找母語者看過。

## 2. 現在做到哪裡

程式與翻譯都寫完了,**最後一次完整驗證被中斷,結果不明**。接手後第一件事是跑第 4 節的指令。

| 項目 | 狀態 |
|---|---|
| 多語架構 `tr()`、語言列舉、查表 | 完成 |
| 語言儲存 (偏好設定 `app.language`)、開機套用 | 完成 |
| 語言入口:側邊選單「語言」項目 → 語言選單對話框 | 完成 |
| 全 App 字串接上 `tr()` (約 45 個檔案、484 句) | 完成 |
| 五種語言翻譯 (各 484 句) | 完成,`tools/l10n.py check` 全數通過 |
| 產生的翻譯表 `lib/l10n/translations.g.dart` | 已產生 (484 句 × 5 語言) |
| 語言測試 `test/widget/language_test.dart` | 寫好;最後一次修改後**還沒跑完** |
| 完整 `flutter test` | 接字串之後跑過一次 421 個通過 (那時還沒有翻譯表與語言測試);**之後沒有再完整跑過** |
| 各語言實際畫面的版面 | **沒驗過** (見第 5 節) |
| 文件 (PROGRESS.md、ARCHITECTURE.md、README) | **還沒更新** |

全部改動都**沒有 commit** (這個分支原本就有約 80 個未 commit 的檔案)。使用者沒有要求 commit,要 commit 前先問。

## 3. 架構 (改之前先看)

- [lib/l10n/l10n.dart](../lib/l10n/l10n.dart):`AppLanguage` 列舉、`L10n.language` (`ValueNotifier`)、`tr()`。
- **繁體中文原文就是翻譯表的鍵**。`tr('拍照')`、`tr('標記 {seen}/4', {'seen': n})`。中文時 `tr` 原樣回傳,所以既有測試找中文字仍然會過。沒有翻譯時退回中文。
- 翻譯來源是 `l10n/<語言>.json` (`{"原文": "譯文"}`),`l10n/keys.json` 是抽出來的原文清單。
- [tools/l10n.py](../tools/l10n.py):
  - `extract`:用正規表示式掃 `lib/` 的 `tr('…')`,寫 `l10n/keys.json`。
  - `build`:`l10n/*.json` → `lib/l10n/translations.g.dart` (產生檔,不要手改)。
  - `check`:每個語言都要翻到每一句、`{佔位符}` 要一致,有問題回 1。
- 換語言時的重畫:[lib/app.dart](../lib/app.dart) 的 `LanguageScope` 監聽 `L10n.language`,把底下所有 element 標成要重建 (畫面上的字是 build 時查的,不依賴 InheritedWidget)。**不能在 build 期間做這件事**,先前放在 `didUpdateWidget` 會丟「markNeedsBuild called during build」,已改成由 listener 觸發。
- 語言選單:[lib/ui/widgets/language_dialog.dart](../lib/ui/widgets/language_dialog.dart);入口在 [app_drawer.dart](../lib/ui/widgets/app_drawer.dart) 的 `menu-language`,由 [main_shell.dart](../lib/ui/screens/main_shell.dart) 的 `_chooseLanguage` 開啟。選項一律用該語言自己的名稱顯示。

### 寫 `tr()` 的規則 (抽取腳本靠這些)

1. 第一個參數必須是**單一個字串常值**,不能是變數、相鄰字串串接或 `+`。
2. 鍵裡不能有 `$` 內插,變動的部分用 `{名稱}` 佔位。
3. `tr` 不是 const。enum 的標籤、`static const` 表格要改成 getter,在 `switch` 裡每個 case 各寫一個 `tr('…')`。
4. 不要包:註解、`Log` 訊息、`Key('…')`、送給 server 或存到磁碟 / 資料庫的值、拿來比對資料的字串。server 給的文字 (菜名、住民、房號) 不翻。
5. 新增或改了任何 `tr()` 字串之後:`extract` → 補五個 `l10n/*.json` → `build` → `check`。

## 4. 接手後先跑

Flutter 不在 PATH:

```
export PATH=$HOME/flutter/bin:$PATH
cd /home/user/workspace/spoonfull-flutter-app
python3 tools/l10n.py check          # 預期五個語言都是 484/484、0 mismatches
flutter analyze                       # 預期 No issues found
flutter test test/widget/language_test.dart
flutter test                          # 完整測試;4 個上傳 e2e 預設跳過
python3 -m unittest discover -s deploy/tests   # 預期 208 個通過
```

`language_test.dart` 上一次跑的結果:切換語言、開機套用語言、查表都通過;六個「各語言主要畫面不溢出」的測試裡只剩印尼文在語言選單溢出 26 px。之後我把語言選單的標題改成 `FittedBox`、清單改成可捲動,**這個修正還沒驗證**。

## 5. 還沒做的事 (依優先順序)

### 5.1 讓測試全過

跑第 4 節,修掉失敗的。注意測試環境用 Ahem 字型 (每個字都是正方形),拉丁字母會比實機寬很多,所以測試裡的溢出比實機嚴格。兩個**中文也會溢出、原本就有**的地方我已經從語言測試拿掉,不是多語造成的:

- 伺服器設定頁的「系統狀態」對話框:底部溢出 156 px。
- 硬體設定頁:右側溢出 26 px。

### 5.2 版面:長字串放不下固定寬度的元件

畫面是固定尺寸的設計稿 (`DesignCanvas`),很多元件寬度寫死、照 2–6 個中文字設計。已經處理的:`PrimaryButton`、`GradientTile`、對話框氣泡原本就有 `FittedBox` 會自動縮小;側邊選單項目我加了 `FittedBox`;餐券標題 ([meal_ticket.dart](../lib/ui/widgets/meal_ticket.dart)) 非中文時改成整句轉 90 度。

還沒處理、轉換時被點名有風險的地方:

- **沒有 `FittedBox` 的單行標題** (多半還帶 `letterSpacing` 4–6,拉丁字母和泰文看起來很怪):確認頁「確認照片與餐別」、硬體設定、秤校正、空秤校正 / 每日檢查頁的標題。
- **餐別選擇頁** `_PhaseOption` 標題 (字級 52、寬 380)、底下的提示文字。
- **配對頁** ([device_pairing_screen.dart](../lib/ui/screens/device_pairing_screen.dart)):全部絕對定位,標題或提示一換行就會疊到下面的元件。
- **固定寬度的標籤欄**:紀錄詳情 `_kv` (110 px)、`_Meter` (80 px)、系統狀態 (170 px)、秤校正 `_SummaryLine` (120 px) 與表格欄。
- **伺服器設定頁**的欄位標籤 (字級 40,`Positioned`、沒有寬度限制)。
- **歡迎畫面**右下的狀態燈文字、更新提示列、啟動失敗頁的單行句子。
- 相機預覽右側面板寬 220 px。

建議做法:擴充 `language_test.dart` 多走幾個畫面 (用 `Key` 導航,不要用文字找),每種語言都檢查 `tester.takeException()`;修法優先用 `FittedBox(fit: BoxFit.scaleDown)` 或允許換行,**不要改中文版面** (中文時要和原本一模一樣)。

### 5.3 翻譯上的已知問題

- 換語言後不會跟著變的文字:`AppException` 的訊息是丟出當下翻的;紀錄的 `error_message` 會存進資料庫;確認頁的 `_weightNote` / `_weightDoubt` / `_error` 是設定當下翻的。目前接受這個行為,如要改就得存代碼、顯示時再翻。
- `CalibrationService.offline` 仍是 `static const` (測試用 `same()` 比對),另外有 `offlineMessage` 走 `tr`;兩處的中文常值要保持一致。
- `camera_service.dart` 的 `UnsupportedError('$description 不支援即時預覽')` 沒包,屬於程式錯誤而非使用者訊息。
- `{meal}前` / `{meal}後`、`{name}請輸入數字 (可不填)` 這類把已翻譯的詞塞進另一句的鍵,在某些語言讀起來可能不自然。
- 各語言譯者自己標記不確定的詞:`膳食`、`資料庫` (歡迎畫面狀態燈)、`伺服器編號`、`換算`、`早/午/晚/點` 的縮寫、校正術語 (殘差、漂移、重複性)。為了塞進按鈕,`缺餐後` 相關按鈕在印尼文、菲律賓文、越南文、泰文都縮短過,語意比原文鬆。
- `lib/data/api/mock_api_repository.dart` 是假 server 的資料,刻意不翻。
- 日期格式 (`intl` 的 `DateFormat`) 沒有跟著語言換。

### 5.4 字型

泰文需要系統有泰文字型。我在 [deploy/spoonfull.py](../deploy/spoonfull.py) 的 `APT_PACKAGES` 與 `APT_FALLBACK` 都加了 `fonts-thai-tlwg`,**沒有在機台上實際安裝或看過泰文顯示**。這台開發用的 Pi 目前只有 FreeSerif 能顯示泰文。App 主題的字型備援清單 (`kSerifFallback`) 只列中文襯線字型,其他語言靠系統 fontconfig 的備援。

### 5.5 文件

還沒寫進文件:PROGRESS.md 要加一節;ARCHITECTURE.md 要說明 `lib/l10n/`、`tools/l10n.py` 與新增字串的流程;README / deploy/README 要提語言設定入口與泰文字型套件。使用者的習慣是文件跟著程式一起更新。

### 5.6 實機

沒有在螢幕上實際看過任何一種非中文語言。至少要每種語言走一次:歡迎 → 病房 → 床位 → 拍照 → 確認 → 上傳結果,以及設定頁。

## 6. 同一段工作裡另外改的東西 (已完成,供對照)

多語之前,同一批未 commit 的改動還包含「照片一定連同當次深度圖送出」:RealSense 拍攝深度不能用就要求重拍 (`DEPTH_FAILED`),確認頁上傳或離線佇列重送時深度遺失就不送出 (`DEPTH_MISSING`)。這部分已驗證 (當時 Flutter 421 個通過),細節在 PROGRESS.md 最上面一節與 REALSENSE_CLIENT_SPEC.md §2.1。這些錯誤訊息現在也走 `tr()`。

## 7. 使用者的偏好

- 用繁體中文溝通,先講結論。
- 改完要實際跑測試;沒驗過的要明講。
- 文件跟著程式更新。
- 沒有要求就不要 commit 或 push。
