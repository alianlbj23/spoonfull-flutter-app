# 交接:RealSense 便當攝食量測 — 機台 (client) 端

> 寫於 2026-11-18,分支 `feature/realsense-protocol`。給接手的人 / agent 看,假設你沒看過之前的對話。
> **進行中的工作:App 多國語言,見 [HANDOFF_I18N.md](HANDOFF_I18N.md) (2026-11-25,程式與翻譯寫完、最後的驗證還沒跑完)。**
> **2026-12-14 起進行中:一鍵安裝 (非本科系的人點兩下就裝好,含相機驅動),目前在實驗階段,見 [../PROGRESS.md](../PROGRESS.md)「進行中:一鍵安裝」。** 本文件第 2 節以後是 2026-11-18 的狀態,部分已過時。
> 詳細紀錄在 [../PROGRESS.md](../PROGRESS.md);機台送什麼、收什麼在 [REALSENSE_CLIENT_SPEC.md](REALSENSE_CLIENT_SPEC.md)。

## 1. 這是在做什麼

依 [《RealSense 便當攝食量測實驗流程》](RealSense%20便當攝食量測實驗流程.pdf)(以下稱 PDF)做**機台端**:
Raspberry Pi 5 + RealSense 相機 + (還沒到貨的) ESP32 秤 + Flutter App。機台只拍攝與上傳,
所有計算在 server。PDF 第 3 頁「client 要做的」1–8 與「資料上傳規格」U1–U5 是需求來源。

## 2. 現在的狀態

**全部改動都還沒 commit**(約 58 個修改檔、19 個新檔)。使用者沒有要求 commit,要 commit 前先問。

最後一次完整驗證(在第 4 節那件進行中的工作開始之前):

- `flutter analyze` 無錯;`flutter test` 366 個通過、4 個 e2e 預設跳過。
- `python3 -m unittest discover -s deploy/tests` 208 個通過。

**接手後第一件事:重跑上面三個指令**,因為第 4 節的工作是在這之後改的,交接當下可能改到一半。

### 已完成(細節見 PROGRESS.md 2026-11-16 與 2026-11-18 兩節)

| 項目 | 在哪裡 |
|---|---|
| 上傳格式 U1–U5:彩色 PNG 原檔 + 原始深度 16-bit PNG + `capture_meta` 文字欄位 | `lib/services/hardware/capture_meta.dart`、`lib/data/api/api_repository.dart`、`deploy/realsense_bridge.py` |
| 空秤校正 / 每日檢查(`POST api/machine/calibrations/`) | `lib/services/calibration_service.dart`、`lib/ui/screens/calibration_check_screen.dart` |
| 校正頁可填操作人員、溫度、濕度(只寫本機校正紀錄,不上傳) | 同上 |
| 拍照預覽的 ArUco 提示(「標記 4/4」/「ID 0、2 被擋住」) | `lib/services/hardware/bridge_protocol.dart`、`lib/ui/screens/camera_preview_screen.dart` |
| 「缺餐後」標記(只存機台,server 契約未定,不上傳) | `lib/data/models/missing_after_mark.dart`、`lib/services/record_service.dart`(`markMissingAfter`)、`lib/ui/screens/meal_record_screen.dart`;DB v6 |
| 秤校正精靈、ESP32 韌體 | 前幾個 commit 已完成 |
| `deploy/realsense_tool.py` 最上層選單:1) 校正 2) 看相機畫面(顯示深度圖正中心點的深度) | `run_live_view`、`main_menu`、`calibration_menu` |
| 模擬 server(PDF S1 收件 + S2 校正,每日檢查為簡化版) | `tools/mock_vision_server.py` |
| 用 App 真正的上傳程式打一台 server 的端對端測試(預設跳過) | `test/e2e/real_upload_test.dart` |

### 實機驗證過的(Pi 5 + D435,桌面上貼 4 個 ArUco + 一張食物照片)

- bridge `--once --frames 15`:彩色 PNG 1.66 MB、深度有效 79%、4 個標記都偵測到、中心深度 410 mm。
- bridge `--preview`:有送影格與 `aruco` 訊息。
- `realsense_tool.py` 看相機畫面:中心深度 409.7 mm。
- 實拍檔案 → App 的上傳程式 → 模擬 server:用餐紀錄 `depth_status: ok`、重送判重複、只有照片 `missing`、
  空秤校正 `ok`(內點 100%、RMS 0.42 mm、傾斜 0.52°、高度 410.8 mm)、每日檢查 `ok`。

### 還沒驗證的

- **App 的畫面流程沒有在實機上點過**(預覽 → 快門 → 確認頁 → 上傳),只驗了 bridge 與上傳程式兩端。
- 真正的 server(見第 5 節)一次都還沒打通。
- 秤還沒到貨:App 的秤選「模擬」,`weight_source` 會是 `dummy`。

## 3. 環境與容易踩到的地方

- Flutter 不在 PATH:`export PATH=$HOME/flutter/bin:$PATH`。
- 相機:目前接的是 **D435**(序號 244622070362,不是 D435f),接在 **USB 2.1**,只開得起 6 fps,
  15 幀要拍約 15 秒。先跑 `python3 deploy/realsense_bridge.py --probe` 確認還接著。
- 這台 Pi 的電源只回報 3000 mA(`realsense_tool.py` 會警告);PDF 要求官方 27W 電源。
- **相機設定一定要在開串流之前套用**(`apply_device_settings`)。實機量到:串流中才設 visual preset 會失敗,
  而且緊接著改 `depth_units` 之後,影格標示 0.0001 m、內容卻是 0.001 m 的值,深度整張差 10 倍。
  已修並有回歸測試(`SettingsBeforeStreamingTest`),不要改回去。
- 在 shell 裡用 `pkill -f <字串>` 會連自己那個 shell 一起殺掉(指令列裡也有那個字串),要用 PID。
- 沒有相機時:`SPOONFULL_REALSENSE_MOCK=1`(bridge 走合成影像)+ `USE_MOCK_API=true`(App 內建的假 server)。
- (2026-12-14) 開發用的 WSL 裝了 `gh` v2.107.0(`~/.local/bin/gh`)並已登入,可以自己開 / 合併 PR、讀 Actions log(`gh run view <id> --log-failed`)。只有 SSH 金鑰時讀不到 log、也開不了 PR。
- (2026-12-14) WSL 可以用 SSH 連到一台測試用 Ubuntu 24.04 x64 KDE 桌機 (位址在開發者本機的 SSH 設定,不寫進 repo)。那台裝過 pyrealsense2 2.56.3 與 udev 規則,目前**沒接相機**。
- WSL 沒有 arm64 模擬,arm64 的東西只能在 GitHub 的 `ubuntu-24.04-arm` runner 或實機上測。
- 合併到 main 就會發佈 Release、所有機台自動更新(連只改文件也會);不想讓機台更新時先別合併。

## 4. 已完成實作：偵測平面變動、自動重新校正

**需求(使用者 2026-11-18)**:相機或秤盤被動過(例如之後秤到貨、標記改貼到秤盤上)舊的空秤校正就不能用了。
要每次拍攝都檢查平面跟上次校正時差多少,差太多就自己重新校正,不要靠人記得。

**限制**:重新校正需要空的秤盤,所以拍便當當下沒辦法做。設計是「每次都偵測,盤子是空的時候才自動校正」。

**已完成(bridge,實機驗過)**:每次拍攝的 bridge meta 多一個頂層鍵 `markers`:

```json
[{"id": 0, "center_px": [387.0, 258.5], "depth_m": 0.41038, "points": 427}, …]
```

- 看得到的標記(ID 0–3)各一筆;`depth_m` 可能是 null(深度點太少);OpenCV 沒有 aruco 模組時整個鍵是 null。
- 實機連拍兩次,深度差不到 0.1 mm、位置差不到 0.1 px。
- 只給機台自己比對,**不放進上傳的 `capture_meta`**。
- 程式:`deploy/realsense_bridge.py` 的 `marker_depths`、`take_capture`;測試 `MarkerDepthTest`。

**App 已完成**。行為與測試如下。

1. 空秤校正回 `ok` 時,把那次的 `markers` 存成基準(偏好設定);不合格不能蓋掉基準。
2. 比對(純函式):共同有深度的標記裡,深度差最大值 > 5 mm **或** 中心偏移最大值 > 12 px → 「被移動過」。
   沒有基準、沒有 `markers`、沒有共同標記 → 「未知」,不可以當成被移動。門檻放 `lib/config/app_constants.dart`。
3. 每次用餐拍攝都比。被移動過:確認頁顯示不擋上傳的警告,並存一個「需要重新校正」旗標,
   讓病房列表頂端的提醒改成重新校正的提示(點進去一鍵開始空秤校正)。空秤校正 `ok` 後清掉旗標。
4. 每日檢查流程(這時盤子是空的):本機判定被移動過,或 server 回 `no_calibration` / `marker_shift` / `plate_height`
   → 不問人,直接自動做一次空秤校正(30 幀),顯示合併結果。一次為限、不重試;
   `plate_not_empty`、`markers_missing` 不觸發。
5. 測試:比對函式、基準只在 `ok` 時儲存、每個自動觸發路徑、確認頁警告與列表提示的 widget 測試。

單元測試涵蓋基準存取、共同標記比對、旗標、自動校正觸發與一次上限。Widget 測試涵蓋確認頁警告與可上傳、病房列表提醒與空秤校正入口，以及每日檢查的合併結果。對外契約見 REALSENSE_CLIENT_SPEC.md §1.2、§4。

收尾驗證：`flutter analyze` 無問題，`flutter test` 412 個通過、4 個 e2e 預設跳過，Deploy 208 個通過。4 個 e2e 另用實拍檔與本機模擬 server 跑過。

實機驗收進度：Pi 5 + D435 已用 App 校正服務與本機模擬 server 驗證 30 幀空秤校正及未移動時的 15 幀每日檢查。空秤校正回 `ok`，內點 100%、RMS 0.47 mm、傾斜 0.51°。每日檢查回 `ok`，本機比對四個標記，最大深度差約 0.03 mm、中心位移約 0.5 px。移動標記後的實拍驗收待完成。

## 5. server 測試站

測試站在 `http://100.110.50.9:8100`。2026-11-18 已從這台 Pi 經 Tailscale 確認健康檢查回 HTTP 200、`status: ok`。

- 配對 API 已確認能發配對碼。管理員可從 [測試站管理後台](http://100.110.50.9:8100/django-admin/) 核准配對，之後機台可輪詢取得 device token。
- 用餐上傳需有有效的 `bed_id`、`patient_id`、`meal_time_slot`。僅在有對應菜單時帶 `meal_id`。

對方要我們照順序測並回貼每一步的回應:

1. `GET /api/machine/health/` → 200。
2. 空秤校正(真相機、4 個 ArUco 入鏡)→ `status: ok`,回報 `stats` 的內點比例、RMS、傾斜角。
3. 隔幾分鐘做每日檢查(盤子空的)→ `ok`。
4. 每日檢查時故意放一個東西(高過 4 mm、大於 4 cm²)→ `failed` + `plate_not_empty`。**要請使用者放東西。**
5. 帶 `depth` 與 `capture_meta` 的用餐紀錄 → 200、`depth_status: ok`。
6. 只有照片的舊格式 → 200、`depth_status: missing`。

收到不認得的 `reason`(例如 `meta_missing:…`、`depth_size`、`too_few_valid`、`processing_error`)要把完整回應貼給對方。

2026-11-18 依使用者指示改以正式站 `https://foodintakesystem.com` 的獨立測試機台驗證。健康檢查、配對、實拍空秤校正與空盤每日檢查皆通過。空秤校正內點比例 99.11%、RMS 0.458 mm、傾斜 0.77°。

正式站 `demo` 無菜單的午餐已用 D435 實拍驗證。省略 `meal_id` 後，餐前 1185、餐後 1186 都回 HTTP 200，`depth_status: ok`、`menu_status: pending`，餐後的 `before_record_id` 為 1185。重送餐後回 1186、`duplicate: true`。當天沒有有效的測試菜單，有菜單的正式站情境待測。

2026-11-23 server 端回覆(正式站 dev 8714a2d):

- 上面兩筆的餐別事後在 server 端更正過,現在 **1186 是餐前、1185 是餐後**(和當初上傳時相反)。
- 深度對到 SAM 3 遮罩由 server 做:深度像素反投影成 3D → 外參轉到彩色鏡頭 → 投影到 1280×720 原圖查遮罩。`rotation` 有轉置、`depth_scale_m` 讀 `capture_meta`。
- **機台維持送原始深度**,不要另外送對齊到彩色的深度圖。
- server 還沒處理遮擋(沒有 z-buffer)與遮罩邊緣的飛點;投影只用 1186 做過初步檢查(深度邊緣到彩色邊緣中位數 3.8 px),正式驗證等階段 4 的標準物。
- 還沒上線:量測範圍改由 ArUco 標記決定;`records/` 回應會多一個 `placement` 欄位(便當有沒有超出量測範圍)。對方給 API 說明後,機台要接這個欄位。

第 2、3、5、6 步可以用端對端測試一次打完(先各拍一組 15 幀與 30 幀,檔名見測試檔開頭):

```
SPOONFULL_E2E_SERVER=http://<位址>:8100/ SPOONFULL_E2E_DIR=<拍攝資料夾> SPOONFULL_E2E_TOKEN=<device token> \
SPOONFULL_E2E_BED=… SPOONFULL_E2E_PATIENT=… SPOONFULL_E2E_MEAL=… SPOONFULL_E2E_SLOT=… \
flutter test test/e2e/real_upload_test.dart
```

## 6. 和 PDF 不一致、要讓相關的人知道的事

- **ArUco 標記不限定貼的順序**(使用者要求)。PDF S2-9 用 ID 0→1 當 X 軸、順序錯回 `marker_order_wrong`;
  現在的約定是 X = 相機 x 軸投影到秤盤、Y = Z × X,編號只用來逐個比位移。模擬 server 已照這樣做,
  server 那邊回覆說也照做了。PDF 本身還沒改。
- 標記邊長用平面反推是 28.5–28.8 mm,列印規格 30 mm。還不知道是列印比例不對,還是深度 / 內參有 4–5% 的誤差
  (這台相機沒做過自我校正)。請使用者用尺量黑框。
- 其餘不一致見 REALSENSE_CLIENT_SPEC.md §8。

## 7. 還沒做的(PDF 有提到)

- 「缺餐後」上傳給 server(沒有契約);攝影紀錄頁與紀錄詳情還沒顯示這個標籤;只能標記今天的餐。
- QR code / RFID 選住民、階段 4 / 5 的實驗專用畫面、相機校正的 UV map(3-2 f)。
- `realsense_tool.py` 寫的校正紀錄沒有操作人員。
- README 的架設說明仍寫鏡頭高度 40–60 cm,PDF 是約 40 cm;盒子改好後依實測更新。

## 8. 使用者的偏好

- 用繁體中文溝通,回覆要直接、先講結論。
- 文件(PROGRESS.md、REALSENSE_CLIENT_SPEC.md)要跟著程式一起更新。
- 改完要實際跑測試;有實機就用實機驗,沒驗過的要明講。
- (2026-12-14) 安裝要給非本科系的人用:一個檔案點兩下、畫面自動偵測與設定、要有防呆,不要叫使用者開終端機或跑 `spoonfull.py`。
- (2026-12-14) CI 失敗要自己讀 log,不要請使用者複製貼上。
