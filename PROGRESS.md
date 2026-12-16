# 進度紀錄

最後更新:2026-12-16

> 接手的人先看 [docs/HANDOFF.md](docs/HANDOFF.md):目前狀態、進行中的工作、環境注意事項。

## 進行中:一鍵安裝 (Linux 先做) (2026-12-14)

目標:非本科系的人從瀏覽器下載**一個檔案、點兩下**就裝好,不用開終端機、不用 clone 專案、不用跑 `deploy/spoonfull.py`。相機驅動也要在畫面上自動裝,有進度條與白話的錯誤說明。

### 已確定
- 平台順序:先做 Linux (Jetson、Pi 5 為主,Ubuntu 桌機也要);Windows、Mac 之後再做,兩者也都要接相機與秤。
- 使用者從瀏覽器下載 GitHub 上的檔案,安裝時有網路。
- 相機驅動由 GitHub 先準備好,機台下載就能用,不在機台上編 librealsense (`build-librealsense.sh` 留作特殊機器的備案)。
- 機台都是新系統:Pi OS Trixie、JetPack 7、Ubuntu 24.04 (glibc 2.38 以上)。

### 實驗 1:點兩下 `.deb` (分支 `spike/deb-test`,pre-release `deb-test`)
- 已測:Ubuntu 24.04 **KDE** x64。點兩下由 QApt (`qaptworker3`) 安裝,跳圖形化密碼視窗,成功。
- `.deb` 的 control 欄位要用英文:中文 Description 在 QApt 被當成 Latin-1 顯示成亂碼 (0.0.1 → 0.0.2 修正)。
- postinst 拿不到 `DISPLAY` / `SUDO_USER` (QApt 安裝時是空的),要用 `loginctl` 找登入中的桌面使用者;這樣放桌面圖示、標記信任都成功。
- **裝完自動開視窗失敗**:zenity 報 `This option is not available`。推測是 QApt 環境沒有語系 (C locale) 讓中文參數解析失敗;終端機 `sudo apt install` 時正常。待驗證 (0.0.3 加讀 `/etc/default/locale`,尚未推)。
- 還沒測:GNOME 版 Ubuntu、Pi 5、Jetson 的點兩下行為。

### 實驗 2:GitHub 準備好的 arm64 相機套件 (分支 `spike/realsense-arm64`,pre-release `rs-test`)
- PyPI 現在有官方 aarch64 `pyrealsense2` (2.59.2),librealsense 已靜態連在裡面 (RSUSB,只依賴系統 libusb / libudev),**不用編譯**。
- 套件:可攜式 CPython 3.12.16 (python-build-standalone) + pyrealsense2 2.59.2.11152 + numpy 2.5.5 + opencv-python 4.14.0.94 + `realsense_bridge.py` / `realsense_tool.py` + librealsense v2.59.2 udev 規則。組裝 18 秒,下載 125 MB,解開 378 MB。
- **限制**:aarch64 wheel 雖標 manylinux2014,實際需要 GLIBC 2.38 / GLIBCXX 3.4.32 → Pi OS Bookworm、JetPack 6 不能用。CI 改用 `ubuntu-24.04-arm`。
- App 不用改架構:`SPOONFULL_PYTHON` / `SPOONFULL_REALSENSE_BRIDGE` 已能指到套件內的 Python 與 bridge。
- CI smoke test (無相機:載入、ldd、`--mock` probe / 拍照格式) 通過;release 說明不論成敗都附上輸出 (公開 API 讀得到,不用登入看 Actions log)。
- 實機 (Ubuntu 24.04 x64 伺服器,同版本 x64 套件):smoke test 通過;沒接相機時 `--probe` 正確回 `found: false` / 結束碼 2;和系統原本的 pyrealsense2 2.56.3 互不干擾。
- 還沒測:**接上 D435f 的真實偵測與拍照** (Pi 5 / Jetson / 伺服器都還沒接相機)。

### 第 1 塊:每次啟動自動安裝相機元件 (2026-12-16,分支 `feature/camera-runtime`,**未合併**)

設計:[docs/superpowers/specs/2026-12-14-one-click-install-design.md](docs/superpowers/specs/2026-12-14-one-click-install-design.md) §7;計畫:[docs/superpowers/plans/2026-12-16-camera-runtime-auto-install.md](docs/superpowers/plans/2026-12-16-camera-runtime-auto-install.md)。

- 使用者決定:相機驅動不等精靈,App **每次啟動**都檢查,沒有就自己裝,全程在畫面上顯示。
- CI:`deploy/camera-runtime/assemble.sh` 組裝 (可攜式 Python + 固定版本 wheel),`smoke_test.sh` 不接相機檢查;發佈成**不再修改**的 pre-release `camera-runtime-v<N>` (N 在 `deploy/camera-runtime/VERSION`,要等於 `AppConstants.cameraRuntimeVersion`,有測試檢查)。`latest` 要等它發佈成功才發佈。
- App:啟動時 `CameraRuntimeGate` 擋在歡迎畫面前:
  - 已裝好 → 直接進 App;
  - 沒裝、也沒有可用的驅動 → 全螢幕安裝 (進度條、MB),裝好後自動偵測相機;
  - 沒裝、但原本 (`spoonfull.py` 編的) 驅動能用 → 背景安裝,下次啟動才換;
  - glibc < 2.38 → 有原本驅動就照用,沒有就顯示一次「這版系統不支援」。
  - 沒網路自動等網路、檔案驗證失敗自動重下 3 次、空間不足顯示還差多少;一直有「先進入 App (相機暫時不能用)」。
- 相機元件放在 App 資料資料夾 `~/.local/share/<app id>/camera-runtime/`,不需要 root;先解到 `.partial`、自我測試 (`import pyrealsense2, numpy, cv2`) 通過才換上,斷電換到一半下次啟動會復原。
- bridge 改用 `camera-runtime/python/bin/python3 -s -E` (`SPOONFULL_PYTHON` 仍優先)。
- 原本驅動能用、背景裝好的機台:換用後第一次啟動用真相機確認;只有原本驅動找得到相機時,這次改回原本驅動、下次再確認 (避免某些板子上 PyPI 版驅動開不了相機時把能用的機台弄壞)。
- 「先進入 App」會停掉進行中的下載;TLS 錯誤 (SSL proxy、開機時鐘還沒同步) 算網路問題,自動等網路。
- 系統狀態對話框多一列「相機元件」。
- 本機驗證:x64 組裝 + smoke test 通過 (壓縮 166 MB、解開 516 MB);`flutter test` 全過、`flutter analyze` 無問題、`tools/l10n.py check` 555/555。
- 還沒做的小問題 (審查列出、先不修):失敗畫面沒有錯誤代碼;換上前沒有 `sync`;125 MB 的 SHA-256 與刪資料夾在 UI isolate 上做 (背景安裝時可能卡頓);下載超過預期大小不會提早停;檢查系統驅動用 `python3 -s` 和實際執行不同 (`pip --user` 裝的會被當成沒有驅動)。
- **還沒做 / 合併前要做**:在 Pi 5 或 Jetson 接 D435f 實機測 (清單見計畫 Task 7);合併到 main 會讓所有機台自動更新,實機沒過不合併。

### 下一步
1. 接相機測實驗 2;Pi 5、Jetson 測實驗 1。
2. 寫正式設計文件 (安裝精靈的畫面流程、`.deb` 內容、相機套件下載與驗證、kiosk 設定、已安裝時的檢查 / 修復)。

## 已完成

### 「檢查更新 / 立即更新」按鈕 (2026-12-14,feature/update-now)

- 問題:新版只能等自動檢查 (每 10 分鐘、啟動、網路恢復時) 並在閒置 60 秒後才裝,現場等不了。
- 做法:自動檢查與閒置自動安裝**保留不變**,另外加手動路徑。
  - 設定 → 系統狀態的「版本」下面:「檢查更新」馬上查 `version.json`,有新版就下載並驗證 (不安裝),按鈕換成「立即更新」;失敗分成連不到伺服器 / 檔案驗證失敗 / 其他,各有白話說明。
  - 新版下載好時 (手動或自動檢查都算),整個 App 右上角出現「有新版本 (build N) [立即更新]」。
  - 「立即更新」不等閒置、馬上安裝並重新啟動;正在拍照、上傳或確認照片時不裝,提示「完成後再按」。安裝失敗一樣換回舊檔。
  - `UpdateService.checkNow()` / `installNow()` / `availableBuild`;和自動檢查互斥,不會下載兩份。開發版 (build 0) 不顯示按鈕。
- 限制:已經裝在機台上的舊版沒有這個按鈕,要先靠自動更新換到這一版。
- 審查後修正:手動「檢查 / 立即更新」同時在等自動檢查結束時,兩個可能一起拿到執行權 (會在安裝途中再裝一次)。改成等待與佔用在同一段同步程式 (`_acquireRun`),並加測試重現。失敗訊息拿掉「稍後會自動再試」(手動失敗 3 次後自動重試會停)。
- 審查提到、**沒修**的既有問題 (不是這次造成):重新啟動失敗時 `status` 停在 installing,更新畫面會一直蓋著;`tar` 解壓縮沒有 timeout,卡住時檢查會一直顯示「檢查中…」;自動安裝在「正在更新」那 3 秒內失敗時,同時按的「立即更新」會顯示「沒有可安裝的新版本」而不是失敗。
- 驗證:`update_test.dart` 新增 11 個 (含網路失敗、驗證失敗、忙碌中、安裝失敗換回、同時按的互斥);`update_controls_test.dart` 9 個 widget 測試。`flutter analyze` 無問題,Flutter 486 個通過 (4 個 e2e 預設跳過),deploy 208 個通過,翻譯 526 句 × 5 語言。未在實機上驗證。

### 資料庫搬出安裝資料夾（2026-12-07）

- 問題：sqflite FFI 預設把 `spoonfull.db` 放在「執行時工作目錄」下的 `.dart_tool/…`，也就是安裝資料夾裡。重跑 `install-desktop.sh` 會把拍攝紀錄和還沒上傳的佇列一起換掉；從不同資料夾啟動還會各用各的資料庫。
- 修正：桌面平台改放 `~/.local/share/com.example.spoonfull_flutter_app/spoonfull.db`（`AppDatabase.defaultPath`）。新位置沒有檔案、舊位置有時，第一次啟動把舊檔（含 `-wal` / `-shm`）複製過去，舊檔不刪；複製失敗就繼續用舊位置。
- 正式機台的自動更新是逐檔替換、不動 `.dart_tool`，原本不會掉資料；會掉的是重新安裝這條路。
- 驗證：新增 [database_path_test.dart](test/unit/database_path_test.dart) 4 個測試（新安裝、搬移一次、失敗退回、真的資料庫搬過去還讀得到）。未在實機上驗證搬移。

### server 對不帶 meal_id 與重拍規則的回覆（2026-12-07）

- 機台不用改：沒帶 `meal_id` 照常收件並自行判定膳食；配對條件是住民 + 時段 + 同一天（和機台一致）；重拍餐前後舊餐後自動不納入計算，不用另外送欄位；用餐照片最少 0 個標記（建議至少露 1 個）。
- 限制：不帶 `meal_id` 時 `meal_time_slot` 必須是 `lunch` 或 `dinner`，否則回 `SLOT_INVALID`。demo 場域同步到的時段就是這兩個；之後若加早餐要 server 先放行。
- 發版時機：同一餐的餐前餐後要用同一版 App（帶 / 不帶 `meal_id` 會被當成不同組），所以要在兩餐之間發佈。
- 回給 server 的決定：舊餐後改顯示「已作廢」；刪掉重拍的新餐前時不自動退回舊的那張。

### 重拍規則改掉：重拍餐前會作廢餐後（2026-12-07）

- 使用者指定的新規則，取代實驗流程 6-4.6「拍過餐後就不能重拍餐前」：重拍餐後直接取代；已經有餐後還重拍餐前，那張餐後作廢、要重拍。
- 機台的做法：餐前/餐後選擇畫面先提醒，確認畫面顯示提醒並在按「上傳」時再確認一次（[photo_confirm_screen.dart](lib/ui/screens/photo_confirm_screen.dart) 的 `VoidAfterDialog`）。餐前收下（已上傳或進佇列）之後，同一餐的餐後從本機刪掉，還在佇列的不再送（`RecordService.voidAfterRecords`）。「同一餐」= 同住民、同時段、同一天。
- **server 要配合**：已經上傳的餐後機台刪不到。server 需要把「`capture_time` 早於同一餐最新餐前的餐後」視為作廢（寫在 [docs/API.md](docs/API.md) §4.6）。server 沒做的話，會拿新的餐前配舊的餐後算攝食量。
- 沒處理的情況：別台機器拍的餐後這台不知道，不會提醒；確認畫面選錯時段的重拍會變成另一餐，不會取代原本那筆。
- 驗證：`flutter analyze` 無問題，Flutter 461 個通過（4 個上傳 e2e 預設跳過），翻譯 511 句 × 5 語言。未在實機上驗證。

### 實機試用後的五項調整（2026-12-07）

在 Raspberry Pi 5 + D435 實機試用後，使用者提出的五項：

- **進場太慢**：開 App 的標記比對改成歡迎畫面一出現就在背景先做，按「開始使用」時直接用結果。比對維持連拍 15 幀：實機試過 5 幀，標記深度雜訊到 3.7 mm，離 5 mm 門檻太近。放行條件改成「4 個標記都偵測到、位置沒偏，且至少 3 個有深度可比」（原本要 4 個都有深度，實機上參考標記少一個深度就永遠過不了）。實機 log 的雜訊約深度 1.0–1.4 mm、位移 0.6–0.8 px，遠低於門檻 5 mm / 12 px。
- **設定頁可以換語言**：伺服器設定畫面右上角加語言按鈕（未配對、進不了主選單時也能換）。
- **校正進度條**：開機校正、空秤校正、每日檢查的等待畫面改成進度條（拍攝段依預估時間、上傳段依實際送出的位元組、最後等 server 回應）。共用元件 [work_progress.dart](lib/ui/widgets/work_progress.dart)，進度來源是 `api_client.dart` 的 `uploadProgress`。
- **上傳餐點進度條**：確認畫面按「上傳」後顯示同一個進度條。
- **不再選膳食**：確認畫面拿掉「膳食」區塊（豬肉 / 牛肉…），上傳一律不帶 `meal_id`，由 server 依當天菜單判定。實機上兩筆紀錄都被 server 標 `assignment_mismatch`，就是預選的膳食不對。**這改了送給 server 的內容**，server 端要能處理有菜單但沒帶 `meal_id` 的紀錄。
- 驗證：`flutter analyze` 無問題，Flutter 459 個通過（4 個上傳 e2e 預設跳過），deploy 測試 208 個通過，翻譯 509 句 × 5 語言。這一輪的改動還沒在實機上跑過；進度條的拍攝段是預估時間（8 秒 / 5 秒），USB 2 上相機只有 6 fps，可能會先走完再等。

### 開 App 先比對標記，偏移才校正（2026-12-07）

- 改掉「每次開 App 無條件校正」：按「開始使用」時機台先拍一張，把 4 個 ArUco 標記和上次合格空秤校正的參考比（深度差 5 mm、位移 12 px）。沒偏移就直接進病房列表；有偏移才進下面的開機校正，第 1 步會說明原因。
- 一律要校正的情況：沒有合格的校正或參考標記、之前已記下要重新校正、沒有 4 個標記都比到（被擋住或相機不回報標記）、拍攝失敗。
- 比對只在機台上做，不上傳、不需要連線；所以沒偏移時離線也能開始使用。要校正時仍需要 server。
- 程式：`CalibrationService.checkStartupPlane`、[welcome_screen.dart](lib/ui/screens/welcome_screen.dart) 的 `_start`（比對時「開始使用」顯示轉圈）。新增 4 句翻譯（508 句 × 5 語言）。
- 驗證：`flutter analyze` 無問題，Flutter 456 個通過（4 個上傳 e2e 預設跳過）；新測試涵蓋沒偏移直接放行、離線放行、偏移 30 px 進校正。未在實機上驗證，門檻在真實相機雜訊下會不會誤判還不知道。
- 限制：門檻內的小移動不會被發現；按「開始使用」時秤盤上有東西擋住標記會被當成比不出來而要求校正。

### 每次開 App 都要先通過空秤校正（2026-12-07）

- RealSense 機台每次開 App 第一次按「開始使用」，都要先走完開機校正才能進病房列表；沒通過或中途返回就留在歡迎畫面，沒有略過。同一次開 App 內登出再進來不用重做。沒有深度相機的機台不受影響。
- 引導畫面 [startup_calibration_screen.dart](lib/ui/screens/startup_calibration_screen.dart) 三步：清空秤盤 → 看著相機畫面確認 4 個 ArUco 標記（少一個就說出哪幾個 ID 被擋住，「開始校正」不能按；標記回報中斷 3 秒也會鎖回去）→ 拍 30 幀空秤校正，server 判定合格才算完成。不合格或離線只能重試。
- 相機不會即時回報標記時（沒有預覽，或有畫面但 5 秒都沒有標記資訊），改請使用者自己確認後繼續，由 server 把關。
- 「這次開 App 校正過了沒」只記在記憶體（`CalibrationService.startupCalibrationDue`）。每日檢查自動補做的空秤校正合格也算數。
- 順手修掉先前多語工作留下的三個問題：日期格式沒有先載入語言資料（測試與部分畫面會丟例外）、確認頁重量列的按鈕在較長的語言把讀數擠出框外、備註對話框在印尼文與菲律賓文太高導致「取消 / 確定」被擠到螢幕外。
- 驗證：`flutter analyze` 無問題，Flutter 453 個通過（4 個上傳 e2e 預設跳過）。新測試 [startup_calibration_test.dart](test/widget/startup_calibration_test.dart) 涵蓋關卡、標記不足、不合格重試、離線、六種語言的版面。沒有接相機，這個流程未在實機畫面上點過。
- 要注意：開機校正需要連得到 server，要校正時 server 連不上機台就無法開始使用（離線仍可補傳的只有已經在佇列裡的紀錄）。

### 照片一定連同當次深度圖送出（2026-11-23）

- 原本深度不能用時 App 不提示、只送照片。改成 RealSense 拍攝深度不能用就整次作廢並要求重拍 (`DEPTH_FAILED`)；確認頁上傳時深度檔或 `capture_meta` 遺失則拒絕上傳並要求重拍 (`DEPTH_MISSING`)。
- 離線佇列重送時深度不見或 meta 是舊格式，同樣不送出，紀錄標成失敗並提示重拍 (不再重試)。只送照片的情況只剩「選擇檔案」。規則見 [REALSENSE_CLIENT_SPEC.md](docs/REALSENSE_CLIENT_SPEC.md) §2.1。
- 新增 [test/e2e/bridge_capture_test.dart](test/e2e/bridge_capture_test.dart)：真的 bridge (`--mock`) 經 `--once` 與預覽串流拍攝，確認深度與 `capture_meta` 留到上傳。
- 驗證：`flutter analyze` 無問題，Flutter 421 個通過 (4 個上傳 e2e 預設跳過)，Deploy 208 個通過。當天沒有接相機，新的重拍提示未在實機畫面上點過。

### 無菜單的用餐紀錄上傳（2026-11-18）

- 確認頁依住民和時段選擇有效菜單。沒有可選菜單時仍可上傳餐前、餐後，multipart 和佇列資料均省略 `meal_id`。server 的 `menu_status: pending` 是成功收件，App 標記已同步。
- 正式站以 RealSense 實拍驗證無菜單的餐前及餐後配對、深度收件與餐後重送去重。當天缺有效測試菜單，有菜單的正式站情境待測。詳細結果見 [HANDOFF.md](docs/HANDOFF.md) §5。
- 驗證：`flutter analyze` 無問題，Flutter 417 個通過（4 個上傳 e2e 另以本機模擬 server 跑過），Deploy 208 個通過。

### 偵測平面變動與自動重新校正（2026-11-18）

- 合格的空秤校正會儲存本機 ArUco 基準。用餐及每日檢查拍攝按共同標記比對深度與像素位移，門檻分別為超過 5 mm 或 12 px。標記資料留在本機。
- 用餐拍攝偵測到移動時，確認頁顯示警告、病房列表提示重新校正，用餐資料仍可上傳。每日檢查偵測到移動，或收到指定的 server 原因時，自動重拍 30 幀校正一次，合併顯示結果。
- Pi 5 + D435、USB 2.1，以 App 校正服務連本機模擬 server，實拍空秤校正與未移動時的每日檢查均回 `ok`。移動標記後的實拍驗收待完成。契約見 [REALSENSE_CLIENT_SPEC.md](docs/REALSENSE_CLIENT_SPEC.md) §1.2、§4。
- 用實拍檔重跑 4 個上傳 e2e，RGB-D、重送判重、純照片、空秤校正與每日檢查均通過。實拍校正與每日檢查的上傳內容確認未含 `markers`。
- 完整驗證：`flutter analyze` 無問題，Flutter 412 個通過（另 4 個 e2e 預設跳過），Deploy 208 個通過。

### 伺服器位址允許 Tailscale / CGNAT (100.64.0.0/10)
- 問題:設定頁輸入 `http://100.110.50.9:8000` 被判成公開網址,要求 https 而無法儲存。
- 原因:`ServerAddress.isPrivateHost` 只認 10/8、172.16/12、192.168/16、loopback、link-local。
- 修法:[lib/core/utils/server_address.dart](lib/core/utils/server_address.dart) 加入 100.64/10 (RFC 6598,Tailscale 節點 IP 範圍)。
- 測試:[test/unit/validators_test.dart](test/unit/validators_test.dart) 新增正常路徑 (100.64.0.0、100.110.50.9、100.127.255.255) 與邊界外 (100.63.255.255、100.128.0.0 仍視為公開)。
- 已知與此無關的測試失敗:`test/unit/update_test.dart` 的「newer build is downloaded…」在 Windows 上失敗 (檢查檔案執行位元,Windows 沒有權限模型),改動前就如此。

## 相機改為 RealSense D435f (RGB-D) — App 端已完成 (2026-10-27)

> 這一節是當時的紀錄。其中的上傳格式 (深度對齊到彩色、單位 mm、`depth_meta`、`depth_unit_m`、RGB 轉 JPEG) **已被下面 2026-11-16 的版本取代**,現行格式以 [docs/REALSENSE_CLIENT_SPEC.md](docs/REALSENSE_CLIENT_SPEC.md) 為準。

### 需求 (已確認)
- 相機來源只保留兩種:**選擇圖片** (picker) 與 **RealSense D435f**。
- 要同時擷取 **RGB 與深度** (RGB-D)。
- 舊機台已存的 `auto` / `v4l2` / `nvargus` / `libcamera` / `folder` / `mock` 設定一律轉成 RealSense。

### 已做 (dev 分支,2026-10-27)
- **bridge** [deploy/realsense_bridge.py](deploy/realsense_bridge.py):`--probe` 偵測 (JSON:序號 / 韌體 / USB 版本,找不到回 2);`--once RGB DEPTH META` 拍一組 RGB-D (暖機 15 張、對齊到 color、深度轉 mm 寫 16-bit PNG、meta 含內參與 `depth_unit_m`);USB 2 時自動降 fps;`--mock` 沒相機也能跑 (已在 PC 驗證輸出格式)。寫檔優先 OpenCV,沒有就用 Pillow。
- **Dart**:
  - `CameraSource` 只剩 `realsense` / `picker`;舊值 `parse()` 轉 RealSense,`device` 改存序號 (舊的 `/dev/video0` 等自動清掉);沒存過設定時 Linux 預設 RealSense、桌面預設選擇圖片。
  - `RealSenseCameraService`:外部程序 + 逾時 + 檢查三個輸出檔 (PNG 表頭 16-bit 灰階、尺寸對 meta);結束碼 2 → `CAMERA_NOT_FOUND`、1 → `CAMERA_UNAVAILABLE`。bridge 位置:`SPOONFULL_REALSENSE_BRIDGE` → bundle 內 `data/flutter_assets/deploy/` (pubspec assets,隨自動更新) → `./deploy/` → `/opt/spoonfull/`。`SPOONFULL_REALSENSE_MOCK=1` 走 mock。
  - `HardwareService.capture`:深度圖搬到 `<uuid>_depth.png` / `_depth.json`,算 `DepthStats` (有效比例、中央中位距離) 寫進 meta `stats`;RGB 若被縮放 (尺寸不符) 就丟掉深度並記 log。
  - 上傳:multipart 多 `depth` (image/png) 與 `depth_meta` (JSON 字串),`edge_result.depth_attached`;深度檔不見只送 RGB。`ApiClient.postMultipart` 改成多檔。
  - 本機:`meal_records` v4 加 `depth_path` / `depth_meta_path`;佇列 request_data 帶兩個路徑;`discardImage` / `purgeExpired` / 孤兒清理都連深度檔一起處理。
  - 硬體設定頁:來源兩個選項、序號欄、「偵測相機」按鈕顯示摘要 (USB 2 會提示換埠);測試拍照對話框多一行深度統計。移除解析度 / MJPEG 選項。
  - 測試:`test/unit/realsense_camera_test.dart` (成功 / 找不到相機 / 沒裝 / 逾時 / 缺檔 / 尺寸不符 / probe / 舊值遷移)、`capture_test.dart` RGB-D 群組 (搬檔、上傳欄位、佇列還原、丟棄、清理、參考照)、`api_client_test.dart` multipart 含 depth。全部 185 個測試通過 (Flutter 3.47.6)。
- **拍照畫面 (2026-10-28)**:按「拍照」不再直接拍,先開 [lib/ui/screens/camera_preview_screen.dart](lib/ui/screens/camera_preview_screen.dart):bridge 以 `--preview` 一直開著 (stdout 送 640 寬 JPEG 每秒 10 張,stdin 收 `{"cmd":"capture",...}` / `{"cmd":"quit"}`,格式見 bridge 開頭),`RealSensePreview` 解析訊息 ([bridge_protocol.dart](lib/services/hardware/bridge_protocol.dart)) 餵 `Image.memory`;快門從同一條串流拍 (`HardwareService.capture(via:)`),品質不佳的重拍不用重開相機。啟動失敗 / 串流中斷顯示原因與「重試」。`MockCameraService` 也有預覽 (widget 測試用);「選擇檔案」與沒有預覽能力的相機走原本的流程。測試 200 個。 (Pi 5 原生編 librealsense v2.56.3 + pyrealsense2,裝 udev 規則,cpack 出 .deb);`install-device.sh` 改裝 numpy / OpenCV、檢查 pyrealsense2、放 bridge 到 `/opt/spoonfull`;udev 規則加 RealSense USB (8086:0bxx)。
- 文件:README §1 / §2.2 / §4.6 (`depth`、`depth_meta` 欄位與範例) / §6、deploy/README §1 / §3 / §4 / §6、ARCHITECTURE §5.1。

### 當時的待辦
已併入下一節的待辦 (實機驗證、server 契約、測試腳本帶深度)。

## 依《RealSense 便當攝食量測實驗流程》改上傳格式、加空秤校正與每日檢查 (2026-11-16,feature/realsense-protocol)

依據 [docs/RealSense 便當攝食量測實驗流程.pdf](docs/RealSense%20便當攝食量測實驗流程.pdf) (2026-11-03) 的「client 要做的」1–8 與「資料上傳規格」U1–U5。
機台規格:[docs/REALSENSE_CLIENT_SPEC.md](docs/REALSENSE_CLIENT_SPEC.md) (含 PDF 要求 → 實作的對照表、未實作清單、與 PDF 不一致的地方)。

### 已做
- **bridge 0.2.0** [deploy/realsense_bridge.py](deploy/realsense_bridge.py):彩色 1280×720 無損 PNG + **原始**深度 848×480 16-bit PNG (不對齊、不換算) + meta `spoonfull-rgbd/2` (兩組內參、外參、實際套用的相機設定);`--frames N` 逐像素非 0 中位數;相機設定檔 `camera_settings.json` (High Accuracy、深度單位 0.0001、投射器開、RGB 手動曝光 / 白平衡、不開濾波)。
- **用餐紀錄 (U1、U3、U4)**:有秤時**先等秤穩定再拍** (逾時照拍、標不穩定);15 幀深度中位數;彩色 PNG 原檔上傳 (不縮放、不轉 JPEG);bridge meta 組成 `capture_meta` schema 1.0 ([capture_meta.dart](lib/services/hardware/capture_meta.dart)) 以**文字欄位**送出;`depth_meta` 欄位移除。`edge_result` 一定帶,`weight_source` 多了 `dummy` (模擬秤 = 秤到貨前的假值);`capture_meta.scale` 帶穩定資訊 (筆數、標準差)。深度或 meta 不能用時只送照片;佇列裡舊格式的深度不會被當成原始深度送出。
- **空秤校正與每日檢查 (U2、3-4)**:`POST api/machine/calibrations/` (`kind` = `calibration` 30 幀 / `daily_check` 15 幀);[calibration_service.dart](lib/services/calibration_service.dart) 拍空秤盤上傳、把 server 的 `status` / `reason` 翻成操作提示、存上次結果、寫本機校正紀錄 (`world_calibration` / `daily_check`)。需要連線,不進離線佇列。畫面:硬體設定「空秤校正與每日檢查」、病房列表的每日提醒 ([calibration_check_screen.dart](lib/ui/screens/calibration_check_screen.dart);暖機 15 分鐘提醒、拍前歸零)。假 server (`USE_MOCK_API=true`) 有這個端點。
- **照服員流程 (6-4)**:確認頁備註 (六個快速選項 + 自由文字 → `edge_result.note_tags` / `note`);同一餐已有餐後紀錄時不能再拍餐前。
- **秤 (3-3)**:ESP32 + HX711 韌體 [firmware/esp32_hx711/](firmware/esp32_hx711/)、App 的秤校正精靈 (多點線性回歸、重複性、漂移)、歸零按鈕 — 前幾個 commit 已完成。
- **測試腳本** [tools/send_test_records.py](tools/send_test_records.py):加命令列參數 (不帶參數仍是互動選單)。`--image` / `--depth` / `--meta` 送新格式的用餐紀錄 (bridge meta 自動轉 `capture_meta`,鍵的挑選同 `CaptureMeta.fromBridge`);`--weight-source scale|manual|dummy|none`;`--calibration calibration|daily_check` 打 `calibrations/`;`--dry-run` 不連線只印 multipart 欄位名稱與大小;`--repeat-last` 驗證去重。已用 bridge `--mock` 產生的檔案對本機的假接收器跑過。
- **文件**:REALSENSE_CLIENT_SPEC.md 依 PDF 與程式重寫 (拿掉舊草稿的 `depth_raw`、`meta` 檔案欄位、`upload_type`、`captures/`、R 編號、sha256、`GET calibration/`、`missing-after`、實驗模式);docs/API.md §4.6 改新格式、新增 §4.8 `calibrations/`;ARCHITECTURE.md §5 / §6.4 / §6.5、docs/SERVER_PROMPT.md、README.md (架設步驟加空秤校正與每日檢查)。

### 沒做 (PDF 有提到)
- 「缺餐後」標記 (6-4.8):PDF 沒有定義端點,等 server 契約。
- 階段 4 / 5 的實驗模式畫面:PDF 只要求機台拍攝,紀錄用試算表;現在用一般拍照流程。
- 溫濕度紀錄、QR code / RFID 選住民、校正紀錄的操作人員、預覽時的 ArUco 數量提示 (bridge 有送,App 沒顯示)。

### 待辦 (需要機台或 server)
1. **Server**:`records/` 收 `depth` + `capture_meta` (PDF S1);新端點 `calibrations/` (PDF S2,回 `calibration_id` / `status` / `reason` / `stats`);重拍以 `capture_time` 最新為準。現在的 server 會忽略 `records/` 多出來的欄位,`calibrations/` 會 404。做好後用 `tools/send_test_records.py` 驗證。
2. **實機 (Pi 5 + D435f + ESP32 秤) 走一次**,目前只在 bridge `--mock` 與假 server 上跑過:
   - 相機設定真的套得上 (High Accuracy、`depth_units` 0.0001、手動曝光);`capture_meta` 的內參 / 外參 / 韌體 / librealsense 版本有值。
   - 15 / 30 幀的拍攝時間在逾時內 (USB 2 降 fps 時特別注意);彩色 PNG 的實際大小 (PDF 估 2–3 MB,上限 5 MB)。
   - 秤:等穩定的手感 (6 秒逾時夠不夠)、`capture_meta.scale` 的 `samples` / `std_g`、校正拍攝前的歸零。
   - 空秤校正 → 每日檢查 → 餐前 → 餐後 → 重拍,server 端確認 `rotation` 的 column-major 轉置與色彩內參的選擇 (PDF S11 列為未驗證:把深度點投到 RGB 上疊圖)。
   - 暖機提醒讀的是 `/proc/uptime` (機台開機時間),相機或秤中途重新插電時不準。
3. 鏡頭到秤盤高度:PDF 是約 40 cm,README 的架設說明仍寫 40–60 cm;盒子改好後依實測更新 (4 個 ArUco 要都在 RGB 視野內)。
5. Jetson 若之後要用:程式相同,只有 pyrealsense2 安裝方式不同 (JetPack 可用 pip wheel 或同一支 build 腳本)。

## 補齊 PDF client 端缺口、realsense_tool 看畫面、實機第一次拍攝 (2026-11-18,feature/realsense-protocol)

### 已做
- **預覽的 ArUco 提示**:bridge 的 `aruco` 訊息 → `ArucoMarkers` → 拍照預覽左上角「標記 4/4」/「標記 2/4:ID 0、2 被擋住,請把手移開」;3 秒沒訊息隱藏,不擋快門。
- **操作人員與溫濕度**:空秤校正 / 每日檢查的確認頁可填 (都可不填),寫進本機校正紀錄 (`operator`、`result.environment`),不上傳;秤校正精靈也可填操作人員。
- **「缺餐後」標記 (6-4.8)**:床位的餐前 / 餐後選擇頁底部標記 / 取消;標記後不能拍餐後。DB v6 `missing_after_marks`。只存在機台,server 契約未定。
- **`deploy/realsense_tool.py`**:最上層選單改成 1) 校正 (原本 15 項,編號不變) 2) 看相機畫面 0) 離開。看相機畫面 = 彩色 + 深度並排,持續顯示深度圖正中心 (424, 240) 的深度與周圍 5x5 中位數,空白鍵留下讀數。
- **bridge 修正 (實機發現)**:相機設定改成**開串流之前**套用。原本串流中套用時,D435 (韌體 5.17.3.10、USB 2.1) 的 High Accuracy 預設套不上,而且相機從 1 mm 單位切到 0.1 mm 的那一次拍攝,深度值差 10 倍 (meta 寫 0.0001、內容是 1 mm 的值)。修正後兩種起始狀態都量到 0.410 m、preset = high_accuracy。
- **實機 (Pi 5 + D435,序號 244622070362,USB 2.1,桌上貼 4 個 ArUco + 食物照片)**:`--once --frames 15` 約 15 秒 (6 fps)、彩色 PNG 1.66 MB、深度有效比例約 79%、4 個 ArUco (ID 0–3) 都偵測到、中心深度 410 mm;`--preview` 有送影格與 `aruco` 訊息;realsense_tool 看相機畫面讀到 409.7 mm。App 的畫面流程與 server 上傳還沒在實機走過。
- **模擬 server 端對端** (2026-11-18):[tools/mock_vision_server.py](tools/mock_vision_server.py) 照 PDF S1 (收件檢查、去重) 與 S2 (ArUco + RANSAC 平面 + 世界座標;每日檢查為簡化版) 回應;[test/e2e/real_upload_test.dart](test/e2e/real_upload_test.dart) 用 App 真正的 `CaptureMeta.fromBridge` + `HttpApiRepository` 把實機拍的檔案送過去 (預設跳過,要給 `SPOONFULL_E2E_SERVER` / `SPOONFULL_E2E_DIR`)。結果:用餐紀錄含深度 → `depth_status: ok` (image/png 1.66 MB、depth 0.1 MB、`capture_meta` 文字欄位、深度有效 79%);同一個 `client_record_id` 重送 → duplicate;只有照片 → `missing`;空秤校正 → server 算得出平面 (內點 100%、RMS 0.42 mm、傾斜 0.52°、高度 410.8 mm),但回 `marker_order_wrong`:桌上 4 個標記是順時針 (影像中 0 左上、1 右上、2 右下、3 左下),PDF 的擺法俯視是逆時針。標記邊長量到 28.5～28.8 mm (應為 30 mm),要用尺確認列印比例。
- **標記順序不限** (2026-11-18,使用者要求):模擬 server 的世界座標改成 X = 影像右方投影到秤盤、Y = 影像上方,不再看 ID 0→1 的方向,`marker_order_wrong` 不會出現;編號只用來逐個比位移。同一組檔案重跑:空秤校正 `ok`,另一次拍攝當每日檢查 `ok` (標記位移 0.03～0.19 mm、秤盤高度中位數 0.03 mm、95 百分位 0.83 mm)。**這和 PDF S2-9 不同,真正的 server 要採用同樣的規則才會一致**;App 的預覽提示也改用 ID 稱呼。
- 測試:Flutter 366 個 (另 4 個 e2e 預設跳過)、deploy 206 個全過,analyze 無錯。

### 注意
- 現在接的是 **D435 (0B07)**,不是 D435f;接在 USB 2.1,只開得起 6 fps,15 幀要約 15 秒。換到藍色 USB 3 孔應該會快很多 (未驗證)。
- 這台 Pi 的電源只回報 3000 mA (realsense_tool 會警告),PDF 要求官方 27W 電源。
- 「缺餐後」標記:攝影紀錄頁與紀錄詳情還沒顯示標籤;只能標記今天的餐;擋餐後只做在畫面層。

## 其他筆記
- 已加 `.gitattributes` 固定 `.cc` / `.h` / `.cmake` / `.swift` 為 LF;`flutter pub get` 重寫 generated plugin 檔案後不會再因 `core.autocrlf=true` 出現幻影修改。
- `[ERROR:flutter/shell/platform/common/accessibility_bridge.cc(114)] Failed to update ui::AXTree` 為 Flutter 桌面引擎已知的無障礙層訊息,系統有 UIA 用戶端連上視窗時會出現,無害可忽略。
