# RealSense 便當攝食量測:機台 (client) 實作規格

> 依據:[《RealSense 便當攝食量測實驗流程》](RealSense%20便當攝食量測實驗流程.pdf) (2026-11-03,以下稱 PDF)。
> 本文件只寫**機台 (client)** 做了什麼、送什麼、期待 server 回什麼;server (vision-worker) 的計算見 PDF 的 S0–S11。
> 欄位名稱以程式為準 (每節標了對應的檔案);HTTP 細節 (信封、狀態碼、重試) 見 [API.md](API.md) §3、§4.6、§4.8。

## 0. 範圍

PDF「client 要做的」1–8 與本 repo 的對應:

| # | PDF 要求 | 落在哪裡 | 狀態 |
|---|---|---|---|
| 1 | 相機校正,結果寫進相機 (3-2) | `deploy/realsense_tool.py` (維護選單「相機 → 相機校正」);每項結果寫本機校正紀錄 (§6) | 已有。UV map (3-2 f) 未實作,見 [DEPLOY_NOTES.md](DEPLOY_NOTES.md) |
| 2 | 秤校正 (3-3) | 硬體設定 → 秤校正精靈 `lib/ui/screens/scale_calibration_screen.dart`、`lib/services/hardware/scale_calibration.dart`;韌體 `firmware/esp32_hx711/` (§5) | 已實作 |
| 3 | 載入相機設定預設檔 (2-2、2-3) | `deploy/realsense_bridge.py` 每次啟動載入 `camera_settings.json` (§1.3) | 已實作 |
| 4 | 空秤校正:拍 30 幀取中位數,上傳 `api/machine/calibrations/` (3-4、U2) | 硬體設定 →「空秤校正與每日檢查」→ `calibration_check_screen.dart` → `CalibrationService.run(calibration)` (§4) | 已實作;server 端待做 |
| 5 | 每天開機:拍空秤,上傳每日檢查,照 server 回應提示 (U2) | 病房列表頂端的提醒 → 同一個畫面 → `CalibrationService.run(dailyCheck)` (§4) | 已實作;server 端待做 |
| 6 | 每餐:等秤穩定 → 15 幀深度中位數 + RGB → 組 `capture_meta` → 上傳 `api/machine/records/` (U1、U3、6-4) | `HardwareService.capture` → `CaptureMeta.fromBridge` → `HttpApiRepository.uploadMealRecord` (§2.1、§3) | 已實作 |
| 7 | 斷網時先存在機台,連上後自動重傳 | 既有離線佇列 (`offline_queue_service.dart`);`depth` 與 `capture_meta` 跟著同一筆重送 (§2.4) | 已實作 (用餐紀錄)。校正 / 每日檢查不進佇列,見 §8 |
| 8 | 照服員在 App 選住民與這餐的菜;拍錯就重拍 | 病房 → 床位 → 確認頁選時段 (膳食不選,server 依當天菜單判定);重拍 = 再拍一次 (§3.2);備註 (6-4.7) 在確認頁 | 已實作 |

client **不做** (PDF「client 不做」):深度對齊、濾波、補洞、分割、體積計算。唯一的深度處理是多幀逐像素中位數 (多幀只有機台拿得到)。

---

## 1. 相機橋接程式 `deploy/realsense_bridge.py` (版本 `0.2.0`)

### 1.1 串流

| 串流 | 解析度 | 格式 |
|---|---|---|
| 彩色 | 1280×720 @30 (`--width/--height`) | rgb8 |
| 深度 | 848×480 @30 (`--depth-width/--depth-height`) | z16,**不對齊、不換算** |

USB 2 時照舊往下試 15 / 6 fps。

### 1.2 輸出 (一次拍攝三個檔)

| 檔案 | 內容 |
|---|---|
| color PNG | 1280×720 RGB,**無損 PNG,不裁切不縮放** |
| depth PNG | 848×480 16-bit 單通道 PNG,**相機原始值**;公尺 = 值 × `depth_scale_m`;0 = 量不到 |
| bridge meta JSON | 相機參數 (下方格式),App 再挑出需要的鍵組成上傳用的 `capture_meta` (§2.3) |

`--frames N` (預設 1):連拍 N 組,深度**每個像素取有效值 (≠0) 的中位數**,有效樣本少於 N/2 的像素填 0;
彩色取最後一張 (PDF U3 第 4、5 步)。App 的用法:用餐紀錄與每日檢查 15、空秤校正 30。
逾時時至少要收到一半才算成功,`frames_merged` 是實際合併的張數。
`--once` 開串流後先丟掉 `--warmup` 張 (預設 15,App 的硬體設定可改;PDF U3 第 2 步寫 5 張);`--preview` 的串流一直開著,快門直接用接下來的 N 組。

bridge meta (`format: "spoonfull-rgbd/2"`):

```json
{
  "format": "spoonfull-rgbd/2", "bridge_version": "0.2.0", "librealsense": "2.56.3", "mock": false,
  "camera": {
    "model": "D435f", "name": "Intel RealSense D435f", "serial": "123456789012",
    "firmware": "5.16.0.1", "usb_type": "3.2",
    "preset": "high_accuracy", "disparity_shift": 0, "emitter_enabled": true,
    "color_auto_exposure": false, "color_exposure": 166, "color_white_balance": 4600,
    "advanced_preset_file": null,
    "health_check": { "value": 0.12, "checked_at": "2026-11-10" }
  },
  "depth": {
    "width": 848, "height": 480, "fps": 30, "depth_scale_m": 0.0001,
    "frames_requested": 15, "frames_merged": 15, "merge": "median_valid",
    "intrinsics": { "fx": 425.1, "fy": 425.1, "ppx": 423.6, "ppy": 238.9, "model": "brown_conrady", "coeffs": [0,0,0,0,0] }
  },
  "color": {
    "width": 1280, "height": 720, "fps": 30,
    "intrinsics": { "fx": 908.3, "fy": 907.9, "ppx": 641.2, "ppy": 362.5, "model": "inverse_brown_conrady", "coeffs": [0,0,0,0,0] },
    "opencv_intrinsics": { "camera_matrix": [906.8,0,639.7,0,906.2,361.1,0,0,1], "dist_coeffs": [0.11,-0.23,0.0004,-0.0002,0.09], "rms_px": 0.21, "calibrated_at": "2026-11-10" }
  },
  "depth_to_color": { "rotation": [1,0,0,0,1,0,0,0,1], "translation_m": [0.0148,0.0001,0.0003] },
  "captured_at": "2026-11-16T12:05:31.512+08:00",
  "markers": [
    { "id": 0, "center_px": [387.0, 258.5], "depth_m": 0.41038, "points": 427 }
  ],
  "stats": { "depth_valid_ratio": 0.97, "center_median_m": 0.402 }
}
```

- `health_check`:讀 `~/.config/spoonfull/calibration_log.jsonl` 裡**同序號**最近一筆 `item == "health_check"`;沒有就 `null`。
- `opencv_intrinsics`:讀 `~/.config/spoonfull/rgb_intrinsics.json` (realsense_tool 產生),**序號與解析度都相符**才帶,否則 `null`。`camera_matrix` 攤平成 9 個數。
- `captured_at`:機台本地時間,**帶時區** (`+08:00`)。只留在 bridge meta;上傳的拍攝時間走表單欄位 `capture_time`。
- `markers`：看得到的 ArUco 標記（ID 0–3）各一筆。`center_px` 是彩色影像中標記中心的像素座標，`depth_m` 是公尺，`points` 是用於該標記深度的有效點數。點數不足時 `depth_m` 為 `null`，OpenCV 沒有 ArUco 模組時整個鍵為 `null`。App 只在本機比對，**不放進用餐紀錄或校正上傳的 `capture_meta`**。
- `stats`、`fps`、`usb_type`、`emitter_enabled`、RGB 曝光等其餘鍵只給機台自己看 (測試拍照、log),不上傳。

### 1.3 相機設定 (每次啟動都載入同一份)

設定檔 `~/.config/spoonfull/camera_settings.json` (環境變數 `SPOONFULL_CAMERA_SETTINGS` 可改路徑);不存在時用預設值:

```json
{ "preset": "high_accuracy", "depth_units": 0.0001, "emitter_enabled": true,
  "color_auto_exposure": false, "color_exposure": 166, "color_gain": 64,
  "color_auto_white_balance": false, "color_white_balance": 4600,
  "disparity_shift": 0, "advanced_preset_file": null }
```

**開串流之前**依序套用 (`apply_device_settings`):`advanced_preset_file` (RealSense Viewer 匯出的 Advanced Mode JSON) 有就 `load_json` →
visual preset → `depth_units` → 投射器 → RGB 曝光 / 白平衡 → disparity shift (advanced mode)。
任一項相機不支援就記 log 跳過,實際套用的值寫進 meta。
一定要在開串流之前:實機 (D435、韌體 5.17.3.10、USB 2.1) 量到串流中設 visual preset 會失敗,而且緊接著改 `depth_units` 後影格標示 0.0001 m、內容卻還是 0.001 m 的值 (深度差 10 倍)。**不開任何後處理濾波 (含補洞)。**
`--write-default-settings` 把預設值寫成設定檔 (已存在不覆蓋)。

與 PDF 2-2 的對應:深度 848×480@30、RGB 1280×720@30、High Accuracy、深度單位 0.0001、投射器開、RGB 曝光與白平衡手動固定、補洞濾波關閉、時間濾波 = `--frames` 的逐像素中位數。2-2 表格的「對齊:深度對齊到 RGB」**不在機台做** (2-4、U1:機台不對齊,server 用 `depth_to_color` 對齊)。
PDF 2-3 的 Advanced Mode JSON 預設檔 = `advanced_preset_file`。

### 1.4 CLI

```
realsense_bridge.py --probe
realsense_bridge.py --once COLOR.png DEPTH.png META.json [--frames N] [--warmup 15] [--serial S] [--timeout SEC]
realsense_bridge.py --preview [--preview-fps 10] [--preview-width 640]
realsense_bridge.py --mock (--probe | --once ... | --preview)
realsense_bridge.py --write-default-settings
```

`--timeout` 預設 10 秒,`--frames` > 1 時自動延長 (每幀 0.2 秒)。結束碼不變 (0 / 1 / 2 / 3)。

`--preview` 協定 (沿用,新增欄位):
- stdin 拍照指令:`{"cmd":"capture","color":"x.png","depth":"x_depth.png","meta":"x_meta.json","frames":1}`
  (舊鍵 `rgb` 視同 `color`)。
- stdout 新訊息 `aruco` (JSON),約每秒 2 次:`{"ids":[0,1,2,3],"count":4}`;OpenCV 沒有 aruco 模組時不送。
  字典 `DICT_4X4_50`,只在預覽影格上偵測 (機台只拿來提示「標記被擋 / 手還在畫面」,世界座標仍由 server 算)。
- `captured` 訊息的 JSON 加 `frames_merged`、`depth_valid_ratio`。

`--mock`:合成 1280×720 彩色 + 848×480 原始深度 (秤盤 400 mm、`depth_scale_m` 0.0001),meta 格式同上,`mock: true`。

---

## 2. 上傳格式 (機台 → server,PDF「資料上傳規格」U1–U5)

沿用既有的上傳 API。沒有 RealSense 的機台可照常上傳彩色照片。

### 2.1 U1 用餐紀錄:`POST api/machine/records/` (multipart)

程式:`MealRecordUpload.fields` (`lib/data/models/api_models.dart`)、`HttpApiRepository.uploadMealRecord` (`lib/data/api/api_repository.dart`)、
`RecordService._toUpload` (`lib/services/record_service.dart`)。

| 欄位 | 狀態 | 型別 | client 怎麼填 |
|---|---|---|---|
| `image` | 既有 | 檔案 | RealSense:相機的彩色 PNG **原檔** (`{uuid}.png`,`image/png`,1280×720),不裁切、不縮放、不旋轉、不重新編碼 (尺寸一變內參就對不上)。「選擇圖片」的開發流程照舊縮成 JPEG,沒有深度 |
| `bed_id`、`patient_id`、`meal_time_slot`、`before_after`、`capture_time`、`device_id`、`client_record_id` | 既有 | 文字 | `capture_time` = 快門時間 (Unix 秒) |
| `meal_id` | 選填 | 文字 | **2026-12-07 起 App 一律不帶** (確認頁不再選膳食，由 server 依當天菜單判定)；API 仍接受這個欄位。server 回 `menu_status: pending` 且已收件時，App 標記已同步。 |
| `weight_g` | 既有 | 文字 (1 位小數) | 秤讀數 (公克)。秤到貨前用模擬秤的假值;沒有重量 (`weight_source: none`) 時**不帶** |
| `edge_result` | 既有 | 文字 (JSON) | **一定帶**。內容見下表 |
| `depth` | **新增** | 檔案 | 原始深度 PNG (`{uuid}_depth.png`,`image/png`,848×480,16-bit 單通道,相機原始值,未對齊;公尺 = 值 × `capture_meta.depth.depth_scale_m`;0 = 量不到)。15 幀逐像素中位數 (§3.1) |
| `capture_meta` | **新增** | **文字** (JSON,不是檔案) | 相機參數,內容見 §2.3。與 `depth` 一起出現或一起不出現 |

`edge_result` 的鍵:

| 鍵 | 值 |
|---|---|
| `weight_source` | `scale` (秤的真實讀數) / `manual` (人工輸入) / `dummy` (秤到貨前的假值:硬體設定的秤選「模擬」時) / `none` (沒有重量,不帶 `weight_g`;既有的值,PDF 沒列) |
| `depth_attached` | `true` = 這筆有 `depth` 檔 (本機紀錄有深度圖) |
| `quality_check` | 拍照品質檢查 (有做才帶;格式見 API.md §4.6) |
| `note_tags` | 照服員勾的備註代碼陣列 (PDF 6-4.7;沒勾不帶):`hard_to_chew` 咬不動、`unwell` 身體不適、`left_early` 提早離席、`takeaway` 帶走留著吃、`spilled` 打翻或灑出、`extra_or_shared` 另外加菜或分給別人 (`MealNoteTag`) |
| `note` | 自由文字備註 (沒填不帶) |

RealSense 拍的照片**一定連同那一次拍攝的深度圖送出** (2026-11-23 起;之前是靜默只送照片):

- 拍攝時深度不能用 → 整次拍攝作廢、照片刪掉,畫面顯示「這次拍攝的深度資料不完整,請重拍」(`DEPTH_FAILED`)。
  條件:bridge meta 缺欄位 (`CaptureMeta.problem`)、照片尺寸 ≠ `color.width × height`、深度 PNG 尺寸 ≠ `depth.width × height`。
- 確認頁按上傳時深度檔或 meta 檔不見、meta 不是可上傳的 `capture_meta` → 不上傳、不進佇列,顯示「這張照片的深度資料遺失,請重拍」(`DEPTH_MISSING`)。
- 離線佇列重送時也一樣:深度檔不見,或 meta 是舊版 App 的「對齊到彩色、單位 mm」格式 (沒有 `schema_version`) → 不送出,
  這筆紀錄標成失敗 (`DEPTH_MISSING`,不再重試),紀錄頁顯示「這張照片的深度資料遺失,請重拍」。
- 只有「選擇檔案」的照片 (本來就沒有深度) 會只送照片。

舊的 `depth_meta` 欄位已移除。回應格式不變 (`record_id`、`duplicate`、`ai_status`…)。

### 2.2 U2 空秤校正與每日檢查:`POST api/machine/calibrations/` (multipart,新端點)

沒有住民、沒有菜,不放進用餐紀錄;server 當場算完,結果直接放在回應裡。
程式:`CalibrationUpload.fields`、`CalibrationResult` (`api_models.dart`)、`HttpApiRepository.uploadCalibration`、`CalibrationService` (`lib/services/calibration_service.dart`)。

| 欄位 | 型別 | 內容 |
|---|---|---|
| `kind` | 文字 | `calibration` (空秤校正) 或 `daily_check` (每日檢查) |
| `image` | 檔案 | 同 U1 (彩色 PNG 原檔,`image/png`) |
| `depth` | 檔案 | 同 U1;`calibration` 用 **30 幀**中位數,`daily_check` 15 幀 |
| `capture_meta` | 文字 (JSON) | 同 §2.3;`scale` 為 `null` (這個拍攝不讀秤) |
| `device_id` | 文字 | 同 U1 |
| `capture_time` | 文字 (數字) | 快門時間,Unix 秒 |
| `client_record_id` | 文字 | UUID,去重鍵 (每按一次產生一個新的) |

三樣 (`image`、`depth`、`capture_meta`) 缺一就不送,本機直接報「校正照片不完整,請重拍」。

成功回應的 `data`:

```json
{ "calibration_id": "…", "status": "ok", "reason": null,
  "stats": { "…": "內點比例、殘差、傾斜角、標記位移等,原樣保存" } }
```

| 欄位 | client 怎麼用 |
|---|---|
| `calibration_id` | 只存起來顯示、寫進校正紀錄;之後的上傳**不帶**這個編號 (server 自己找這台機台最新一筆合格的校正,PDF 3-4 第 5 點) |
| `status` | `ok` / `failed`;缺這個欄位視為 `failed`。**不合格是正常回應 (HTTP 200),不是錯誤** |
| `reason` | 不合格的原因代碼,翻成給操作的人看的一句話 (下表,`CalibrationService.describe`) |
| `stats` | 不解讀,原樣存進「上次結果」與校正紀錄 |

| `reason` | 畫面訊息 | 建議 |
|---|---|---|
| `markers_missing` | 有 ArUco 標記沒被拍到 (要 4 個都看得到)。請把手和雜物移開、擦乾淨標記後重拍 | 重拍 |
| `too_few_points` | 秤盤量到的深度點太少。請清空秤盤、確認相機高度與照明後重拍 | 重拍 |
| `marker_order_wrong` | ArUco 標記貼錯位置。俯視時 ID 0 左前、1 右前、2 右後、3 左後,貼好後重拍 | 重貼後重拍 |
| `plane_quality` | 秤盤平面量得不夠平整。請清空秤盤、確認秤盤沒有反光或翹起後重拍 | 重拍 |
| `plate_not_empty` | 秤盤上有東西,請清空秤盤重拍 | 重拍 |
| `no_calibration` | 這台機器還沒有合格的空秤校正,請先做空秤校正 | 每日檢查自動做空秤校正 |
| `marker_shift` | 相機或秤盤被移動過,請重做空秤校正 | 每日檢查自動重做空秤校正 |
| `plate_height` | 空秤盤的高度偏離校正值,相機或秤盤可能被碰到,請重做空秤校正 | 每日檢查自動重做空秤校正 |
| 其他 / 沒給 | 不合格 (`<reason>`),請清空秤盤重拍 | 重拍 |

合格時顯示「空秤校正合格,世界座標已建立」/「每日檢查合格,可以開始拍攝」。

### 2.3 U4 `capture_meta` (schema 1.0)

程式:`CaptureMeta.fromBridge` (`lib/services/hardware/capture_meta.dart`)。由 bridge meta 挑鍵 + App 版本 + 秤的穩定資訊組成,
存成本機檔 `{uuid}_depth.json`,上傳時整個檔案內容當文字欄位送出。相機參數**只搬不算**,每次都是 bridge 從當下串流讀出來的值。

```json
{
  "schema_version": "1.0",
  "software": { "app": "1.0.123", "realsense_bridge": "0.2.0", "librealsense": "2.56.3" },
  "camera": {
    "model": "D435f", "serial": "123456789012", "firmware": "5.16.0.1",
    "preset": "high_accuracy", "disparity_shift": 0,
    "health_check": { "value": 0.12, "checked_at": "2026-11-10" }
  },
  "depth": {
    "width": 848, "height": 480, "depth_scale_m": 0.0001, "frames_merged": 15,
    "intrinsics": { "fx": 425.1, "fy": 425.1, "ppx": 423.6, "ppy": 238.9, "model": "brown_conrady", "coeffs": [0, 0, 0, 0, 0] }
  },
  "color": {
    "width": 1280, "height": 720,
    "intrinsics": { "fx": 908.3, "fy": 907.9, "ppx": 641.2, "ppy": 362.5, "model": "inverse_brown_conrady", "coeffs": [0, 0, 0, 0, 0] },
    "opencv_intrinsics": { "camera_matrix": [906.8, 0, 639.7, 0, 906.2, 361.1, 0, 0, 1],
                           "dist_coeffs": [0.11, -0.23, 0.0004, -0.0002, 0.09],
                           "rms_px": 0.21, "calibrated_at": "2026-11-10" }
  },
  "depth_to_color": { "rotation": [1, 0, 0, 0, 1, 0, 0, 0, 1], "translation_m": [0.0148, 0.0001, 0.0003] },
  "scale": { "stable": true, "samples": 20, "std_g": 0.3 }
}
```

| 鍵 | 來源 (bridge meta 的鍵) / 規則 |
|---|---|
| `schema_version` | 固定 `"1.0"` |
| `software.app` | App 版本 (`AppConfig.appVersion`) |
| `software.realsense_bridge` / `librealsense` | `bridge_version` / `librealsense` |
| `camera.*` | `camera` 裡的 `model`、`serial`、`firmware`、`preset`、`disparity_shift`、`health_check` (其餘鍵不上傳)。`health_check` 沒有紀錄時為 `null` |
| `depth.*` | `depth` 裡的 `width`、`height`、`depth_scale_m`、`frames_merged`、`intrinsics` (`rs2_intrinsics` 原樣) |
| `color.*` | `color` 裡的 `width`、`height`、`intrinsics`、`opencv_intrinsics` (3-2 的 ChArUco 校正有採用、序號與解析度相符才有,否則 `null`;`camera_matrix` 3×3 row-major,`dist_coeffs` = k1、k2、p1、p2、k3) |
| `depth_to_color` | 深度串流對彩色串流的 `get_extrinsics_to()` 原樣:`rotation` 9 個數 (column-major)、`translation_m` 公尺 |
| `scale` | 秤的穩定資訊 `{stable, samples, std_g}`:`samples` / `std_g` 是判定穩定那段讀數的筆數與母體標準差 (取 2 位小數;秤自己回報穩定而沒有那段讀數時這兩個是 `null`)。**只有 `weight_source: scale` 才有**;手動輸入、假值 (`dummy`)、沒有秤、校正拍攝都是 `null`。確認頁重新秤重或改手動輸入時會改寫成最後採用的那個 (`HardwareService.rewriteScaleInfo`) |

身分與時間 (住民、菜、餐前餐後、拍攝時間、機台) 用表單欄位,不重複放進 JSON。

機台在拍攝當下先檢查 server 判定「有深度」需要的欄位 (PDF S1 第 3 步,`CaptureMeta.problem`):`depth.intrinsics`、`depth.depth_scale_m` (> 0)、
`color.intrinsics` (各要有 `fx` `fy` `ppx` `ppy`)、`depth_to_color.rotation` (9 個數)、`translation_m` (3 個數)、`camera.serial`、兩組 `width` / `height`。
「深度圖非 0 像素超過 30%」機台不檢查 (server 的門檻)。

### 2.4 U5 上傳規則

| PDF | client 的做法 |
|---|---|
| 1. 離線佇列、重試、去重沿用既有機制 | 不變 (API.md §3.4、§4.6)。佇列項目記著 `depth_path` / `depth_meta_path`,`depth` 與 `capture_meta` 跟著同一筆、同一個 `client_record_id` 重送 |
| 2. 重拍:server 以 `capture_time` 最新的一筆為準 | 重拍 = 同一位住民、同一餐、同一時段、同一天、同樣餐前 (或餐後) 再拍一次 → 新的 `client_record_id`;機台不標記舊的那筆,照常上傳,由 server 標「已取代」。**2026-12-07 起 (使用者指定,取代 6-4.6 的「有餐後就不能重拍餐前」)**:重拍餐後 = 直接取代;**已經有餐後還重拍餐前 → 那張餐後作廢,要重拍餐後**。機台在拍之前與按上傳時各提醒 / 確認一次,餐前收下後把同一餐 (同住民、同時段、同一天) 的餐後從本機刪掉、還在佇列的不再送 (`RecordService.voidAfterRecords`)。已經上傳的那張機台刪不到,**server 要自己作廢:同一餐裡 `capture_time` 早於最新餐前的餐後不算數** |
| 3. server 不因深度或 JSON 有問題拒收照片 | 機台較嚴格:RealSense 拍攝深度有問題就要求重拍,不送沒有深度的照片 (§2.1) |
| 4. 單次上傳約 2–3 MB,在既有 5 MB 限制內,`depth` 另計 | 5 MB 檢查只算 `image` (`Validators.image`);1280×720 無損 PNG 不會超過約 2.8 MB (mock 影像 1.4 MB)。`depth` 約 0.3 MB,不檢查大小 |

---

## 3. 拍攝與每餐流程 (U3、6-4)

### 3.1 一次拍攝 (U3) — `HardwareService.capture`

| PDF U3 | client 的做法 |
|---|---|
| 1. 用餐紀錄:等秤讀數穩定才拍 | 有秤時先等穩定再按快門:連續 5 筆差距 ≤ 2 g 或秤自己回報穩定,最多等 6 秒。**逾時沒穩定照樣拍** (現場照片不能因為秤晃就拍不了),`capture_meta.scale.stable = false`,確認頁會提醒。選擇圖片的流程沒有快門,照舊同時讀 |
| 2. 串流開啟後先丟掉 5 幀 | bridge `--once` 丟 `--warmup` 張,預設 15;預覽串流一直開著,不用丟 |
| 3. 連續取 15 幀深度 (空秤校正 30 幀) | `AppConstants.mealDepthFrames = 15` (用餐、每日檢查)、`calibrationDepthFrames = 30` |
| 4. 逐像素取非 0 值的中位數;非 0 幀數不到一半 (15 幀時少於 8 幀) 填 0 | bridge `merge_depth_frames`:有效幀數 × 2 ≥ 幀數才保留 |
| 5. RGB 取最後一幀 | bridge |
| 6. 內參、外參、depth scale 每次從目前串流設定讀出 | bridge 每次拍攝都重讀,App 不快取、不寫死 |
| 7. 組成 `capture_meta`,連同 `image`、`depth` 上傳 | §2.3;照片只做品質檢查 (`ImagePipeline.inspect`),不動檔案 |

### 3.2 照服員流程 (6-4)

| PDF 6-4 | App |
|---|---|
| 1. 選擇受試者 (掃 QR code 或在螢幕上選) | 在螢幕上選:病房 → 床位。QR code 未實作 |
| 2. 托盤放進定位框,手離開畫面後按「餐前拍攝」;等畫面顯示上傳成功才算完成 | 床位頁選餐前 → 拍照畫面 (即時預覽) 按快門 → 確認頁按上傳;離線時顯示已存在機台、連線後自動上傳 |
| 3. 確認系統列出的菜名,必要時修改 | 2026-12-07 起確認頁只選時段,不列菜名、不選膳食;上傳不帶 `meal_id`,由 server 依當天菜單判定 |
| 5. 餐後拍攝 | 同第 2 步,選餐後 |
| 6. 拍錯重拍;餐前只能在餐後拍攝之前重拍 | 再拍一次即可 (§2.4 第 2 點);已有餐後時確認頁擋下餐前並說明 |
| 7. 備註 | 確認頁「備註」:六個快速選項 + 自由文字 → `edge_result.note_tags` / `note` |
| 8. 來不及拍餐後:在 App 標記「缺餐後」 | 床位的餐前 / 餐後選擇頁底部:今天有餐前、沒有餐後的時段可按「標記缺餐後」(確認後顯示「缺餐後」標籤,可「取消缺餐後」)。標記後這一餐不能拍餐後 (要先取消),餐前仍可重拍。**只存在機台** (`missing_after_marks` 表,`RecordService.markMissingAfter`),server 契約未定,不上傳 (§7) |
| 9. 湯汁灑到秤盤:擦乾後才進行下一位 | 操作守則,App 沒有對應功能 |

## 4. 空秤校正與每日檢查 (3-1、3-4、每天開機檢查)

只有相機來源是 RealSense 的機台有這兩個功能 (`HardwareService.capturesDepth`)。世界座標由 server 計算與保管,機台只拍空秤盤上傳。

| 入口 | 畫面 |
|---|---|
| 設定 → 硬體設定 →「空秤校正與每日檢查」 | 兩個按鈕各自顯示上次的時間與結果 |
| 病房列表 (拍攝) 頂端的提醒 | 需要重新校正時優先顯示「重新校正」，按下直達空秤校正的拍攝前確認。否則在今天還沒有合格的檢查或校正時提示每日檢查。用餐紀錄照常開放。 |

流程（`lib/ui/screens/calibration_check_screen.dart` → `CalibrationService.run` / `runDailyCheck`）

1. 拍攝前確認:相機與秤已通電暖機 15 分鐘 (讀 `/proc/uptime`,不足時顯示還要幾分鐘,可繼續)、秤盤清空只留底墊與 4 個 ArUco、手離開畫面。同一頁可填 (都可不填) 操作人員、當天溫度 °C (−10～60)、濕度 % (0～100);格式不對會擋下。操作人員會記住下次帶入,溫濕度不會。
2. 秤能歸零時 (序列埠 / TCP 且做過秤校正) 先歸零;失敗只顯示備註,不擋。
3. 先看機台有沒有網路 (網路介面狀態,不另外打 server);**離線直接說明,不拍、不進離線佇列** (結果要 server 當場算)。有網路但 server 沒回應時,拍完上傳失敗才顯示錯誤。
4. 空秤校正拍 30 幀後上傳。每日檢查拍 15 幀後先在本機比對。若偵測到移動，直接捨棄該組檔案並重拍 30 幀做空秤校正。若未偵測到移動，照常上傳每日檢查（§2.2）。
5. 每日檢查收到 `no_calibration`、`marker_shift` 或 `plate_height` 時，也會直接重拍 30 幀做空秤校正。`plate_not_empty` 和 `markers_missing` 會顯示不合格原因，請操作人員處理後重拍。每次每日檢查最多自動校正一次，畫面合併顯示觸發原因和校正結果。
6. 收到的 server 結果存成「上次結果」並寫入本機校正紀錄（§6）。`item` 為 `world_calibration` 或 `daily_check`，`result` 含 `calibration_id`、`status`、`reason`、`stats`。操作人員（`operator`）與溫濕度（`environment`）只留本機。
7. 上傳作業結束後，機台刪除該次照片、深度和 meta。

### 4.1 本機平面比對

- 空秤校正回 `ok` 時，將該次標記存入偏好設定作為新基準，並清除「需要重新校正」旗標。不合格保留上次基準。合格但沒有標記資料時，清除舊基準。
- 按 ID 比對兩次拍攝中都有有效深度的標記。最大深度差超過 **5 mm**，或最大中心位移超過 **12 px**，即判定移動。沒有基準、沒有標記資料或沒有可比的共同標記時，結果為未知。
- 每次用餐拍攝都比對。偵測到移動時，照片確認頁顯示警告且仍可上傳，機台保存旗標並在拍攝病房列表提示重新校正。

什麼時候做空秤校正 (PDF U2):安裝完成、相機或秤被移動或撞到、換秤盤、重做相機校正、更新相機韌體之後。每日檢查:每天開機後一次。

**每次開 App 先比對,偏移才校正** (2026-12-07,使用者要求):RealSense 機台每次開 App 第一次按「開始使用」,在機台上拍一張 (15 幀,不上傳、不需要連線),把 ArUco 標記和上次合格空秤校正存下來的參考比 (`CalibrationService.checkStartupPlane`,門檻同 `PlaneDrift`:深度差 5 mm、位移 12 px)。放行條件:4 個標記都偵測到、畫面位置都沒超過門檻,而且至少 3 個有深度可比、深度也沒超過門檻 (靠畫面邊緣的標記常量不到深度) → 直接進病房列表。為了不讓使用者等相機,歡迎畫面一出現 (已配對) 就先在背景比一次,按「開始使用」時直接用結果;背景那次比不出來才重拍。以下情況才進開機校正 (`StartupCalibrationScreen`),第 1 步會顯示原因:超過門檻、沒有合格的校正或參考標記、之前已經記下要重新校正、有標記沒偵測到或有深度的不到 3 個 (被擋住、相機不回報標記)、拍攝失敗。開機校正沒有略過,三步:清空秤盤 → 看相機畫面確認 4 個 ArUco 標記都看得到 (少一個「開始校正」就不能按,畫面列出沒看到的 ID) → 拍 30 幀上傳,server 回 `ok` 才算完成。不合格、離線或相機出錯只能重試或返回歡迎畫面。同一次開 App 內確認過就不用重做 (只記在記憶體);每日檢查自動補做的空秤校正合格也算。相機不會即時回報標記時 (沒有預覽,或有畫面但 5 秒沒有標記資訊) 改由使用者自己確認,server 的 `markers_missing` 把關。比對不需要 server;**要校正時才需要 server 當場回應,這時 server 連不上機台就無法開始使用**。比對的對象是機台存的參考,門檻內的小移動不會被發現。

## 5. 秤 (3-3)

### 5.1 ESP32 + HX711 韌體 `firmware/esp32_hx711/esp32_hx711.ino`

USB 序列埠 115200,約 10 Hz 每行一筆:`RAW,<int32 counts>`;收到 `T\n` 回 `OK,TARE`(韌體不做換算,換算在 App)。

### 5.2 App 端換算

`ScaleSettings` 新增 `calibration`:`{ "slope_g_per_count": …, "offset_counts": …, "calibrated_at": …, "points": [...] }`。
有校正時序列埠 / TCP 的數值視為**原始 counts**:`g = (counts − offset) × slope`;歸零只改 `offset`。
沒校正時維持舊行為 (數值就是公克)。

### 5.3 秤校正精靈 (硬體設定 → 秤校正)

1. 空秤歸零。
2. 依序放 100 g、500 g、1 kg、2 kg、5 kg,每個 3 次 (可增減砝碼清單),每次取穩定讀數的原始值。
3. 最小平方法求 `slope` / `offset`,列出每點殘差 (g) 與 R²;最大殘差 > 2 g 顯示警告。
4. 重複性:500 g 放上拿下 10 次 → 標準差。
5. 漂移 (選做):1 kg 放 30 分鐘,每分鐘一筆 → 最大變化量 (可中途停止)。
6. 儲存係數 + 本機校正紀錄 (§6);每天開機只需歸零。

## 6. 本機校正紀錄

`~/.config/spoonfull/calibration_log.jsonl`,一行一筆 (App 與 realsense_tool 共用):

```json
{ "at": "2026-11-16T10:02:11+08:00", "item": "health_check", "camera_serial": "…", "result": { "value": 0.12 }, "operator": "" }
```

`item`:`health_check`、`on_chip`、`focal_length`、`tare`、`rgb_intrinsics`、`scale`、`world_calibration`、`daily_check`。
`operator`:空秤校正 / 每日檢查 / 秤校正精靈填的操作人員 (沒填是空字串;realsense_tool 寫的項目仍是空字串)。

---

## 7. 未實作 / 待 server 契約

| 項目 | 現況 |
|---|---|
| server 端的 `POST api/machine/calibrations/` 與 `records/` 收 `depth`、`capture_meta` | 機台已照 PDF 送出,server 還沒有;`USE_MOCK_API=true` 的假 server 有實作可以走流程。舊 server 收到 `records/` 多出來的欄位會忽略,`calibrations/` 會回 404 (畫面顯示錯誤) |
| 「缺餐後」標記 (6-4.8) | 機台端已實作 (§3.2),**不上傳**:PDF 沒有定義端點或欄位。契約定了之後接在 `RecordService.markMissingAfter` / `unmarkMissingAfter`。攝影紀錄頁與紀錄詳情還沒有顯示這個標籤;只能標記今天的餐 |
| 階段 4 (體積驗證)、階段 5 (模擬用餐) 的專用畫面 | 未實作。PDF 只要求機台拍攝,紀錄記在試算表 (5-4);現在用一般的拍照流程拍 |
| 溫濕度紀錄 (每天開機檢查「記錄當天溫濕度」、5-4 的溫度欄) | 手動輸入,寫進本機校正紀錄 (§4、§6);沒有感測器、不上傳 |
| QR code / RFID 選住民 (6-4.1) | 未實作,只能在螢幕上選 |
| 校正紀錄的「人員」(其他容易忽略的事項) | 空秤校正 / 每日檢查 / 秤校正可填操作人員 (§4);realsense_tool 的相機校正項目還沒有 |
| 3-5 立即驗證 (四角誤差、秤盤剛性、偏載) | 機台只提供拍攝與每日檢查;逐項比較是 server / 人工 |
| 預覽時的 ArUco 數量提示 | 已實作:拍照預覽左上角顯示「標記 4/4」或哪幾個 ID 被擋 (用編號,不假設貼的順序) (`ArucoMarkers`、`camera_preview_screen.dart`);3 秒沒收到訊息就隱藏,只是提示不擋快門 |

## 8. 與 PDF 不一致的地方 (實作的選擇)

| PDF | 實作 | 原因 / 影響 |
|---|---|---|
| U3 第 1 步:等秤穩定才拍 | 最多等 6 秒,逾時照樣拍,`scale.stable = false` | 不讓秤的問題擋住現場照片;server 可依 `stable` 決定要不要用這筆重量 |
| U3 第 2 步:丟掉 5 幀 | `--once` 丟 15 幀 (硬體設定可改);預覽串流不丟 | 比 PDF 保守;預覽串流已經開了很久 |
| U3 第 3 步:15 幀 | 逾時時收到至少一半就合併,`frames_merged` 記實際張數 | 相機掉幀時仍有一張可用的深度;server 可看 `frames_merged` |
| U1:`weight_source` 是 `scale` / `manual` / `dummy` | 另有既有的 `none` (沒有重量,不帶 `weight_g`) | 既有行為;server 應當成「沒有重量」 |
| U1:`image` 是 1280×720 PNG | 只有 RealSense 是;「選擇圖片」(開發用) 是 JPEG、沒有深度 | 開發流程 |
| U4:`scale` 沒有秤時填 `null` | 手動輸入與假值 (`dummy`) 也填 `null` | 那兩種沒有「秤的穩定資訊」可言 |
| U2:`client_record_id` 用來去重;client 第 7 點:斷網先存、連上重傳 | 校正 / 每日檢查不進離線佇列,每按一次是新的 `client_record_id`;失敗請操作的人再按一次 | 結果要當場看,空秤盤隔一段時間再送沒有意義。去重鍵只在同一次請求被底層重送時有用 |
| 其他容易忽略的事項:`captured_at` 帶時區 | 上傳用既有的 `capture_time` (Unix 秒,沒有時區問題);帶時區的 ISO 時間只在 bridge meta 與本機校正紀錄 | U1 規定既有欄位不變 |
| 2-2:時間濾波連拍 30 幀、深度對齊到 RGB | 用餐 15 幀、不對齊 | PDF 內部不一致;依較明確的 U1 / U3 / 2-4 (機台不對齊) |
| 1-2 / 圖:鏡頭到秤盤約 40 cm | README 的架設說明仍寫 40–60 cm | 盒子改好後依實測更新 |

## 9. 驗收

- `flutter analyze` 無錯、`flutter test` 全過。
- `python3 -m unittest discover -s deploy/tests -v` 全過 (bridge 的 mock 輸出格式、中位數合併、meta 組裝)。
- `SPOONFULL_REALSENSE_MOCK=1` + `USE_MOCK_API=true` 可走完:每日檢查 → 空秤校正 → 餐前 (等穩定) → 備註 → 餐後 → 重拍。
- 不經 App 驗證 server:`tools/send_test_records.py` (`--depth` / `--meta`、`--calibration`、`--dry-run`,見檔案開頭說明)。
- 實機:D435f + ESP32 秤走一次 §4 與 §3,server 端確認 `depth` 是 848×480 16-bit、`capture_meta` 能解析、`calibrations/` 回 `ok`。
