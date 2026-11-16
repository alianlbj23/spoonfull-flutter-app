# RealSense 便當攝食量測:機台 (client) 實作規格

> 依據:《RealSense 便當攝食量測實驗流程》(2026-11-03)。本文件只寫**機台 (client)** 要做的事,
> server (vision-worker) 的計算不在範圍內,只定義 client 會送什麼、期待 server 回什麼。
> 與舊規格衝突時以本文件為準;API 細節最後會併入 [API.md](API.md)。

## 0. 範圍

client 要做的 (PDF「client 要做的」1–8) 與本 repo 的對應:

| # | PDF 要求 | 落在哪裡 | 狀態 |
|---|---|---|---|
| 1 | 相機校正,結果寫進相機 (3-2) | `deploy/realsense_tool.py` | 已有;補「校正紀錄」檔 (§6) |
| 2 | 秤校正:多點線性回歸、重複性、漂移 (3-3) | App 硬體設定 → 秤校正精靈 + ESP32 韌體 | **新增** (§5) |
| 3 | 載入相機設定預設檔 (2-2、2-3) | `deploy/realsense_bridge.py` | **新增** (§1.3) |
| 4 | 空秤校正:連拍 30 幀取中位數,上傳 `calibration` (3-4) | App 硬體設定 + bridge `--frames 30` | **新增** (§4.1) |
| 5 | 每天開機:拍空秤,上傳 `daily_check` | App 每日開機檢查畫面 | **新增** (§4.2) |
| 6 | 每餐:等秤穩定 → 拍 RGB + 原始深度 → 組 JSON → 上傳 `meal` (6-4) | 拍照流程 | **改** (§3) |
| 7 | 斷網先存、連上自動重傳;server 回雜湊後才算完成 | 離線佇列 | **改** (§2.4) |
| 8 | 照服員確認菜名;拍錯重拍;備註;缺餐後 | 拍照確認頁、床位頁 | **新增** (§3.3–3.6) |
| — | 模擬用餐 (階段 5) 與體積驗證 (階段 4) 的拍攝與紀錄 | App「實驗模式」 | **新增** (§7) |

client **不做**:深度對齊、濾波、補洞、分割、體積計算。上傳的是相機的原始資料。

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
| bridge meta JSON | 相機參數 (下方格式),App 再組成上傳用的 `meta.json` (§2.2) |

`--frames N` (預設 1):連拍 N 組,深度**每個像素取有效值 (≠0) 的中位數**,有效樣本少於 N/2 的像素填 0;
彩色取最後一張。空秤校正用 30。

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
    "frames_requested": 30, "frames_merged": 30, "merge": "median_valid",
    "intrinsics": { "fx": 425.1, "fy": 425.1, "ppx": 423.6, "ppy": 238.9, "model": "brown_conrady", "coeffs": [0,0,0,0,0] }
  },
  "color": {
    "width": 1280, "height": 720, "fps": 30,
    "intrinsics": { "fx": 908.3, "fy": 907.9, "ppx": 641.2, "ppy": 362.5, "model": "inverse_brown_conrady", "coeffs": [0,0,0,0,0] },
    "opencv_intrinsics": { "camera_matrix": [906.8,0,639.7,0,906.2,361.1,0,0,1], "dist_coeffs": [0.11,-0.23,0.0004,-0.0002,0.09], "rms_px": 0.21, "calibrated_at": "2026-11-10" }
  },
  "depth_to_color": { "rotation": [1,0,0,0,1,0,0,0,1], "translation_m": [0.0148,0.0001,0.0003] },
  "captured_at": "2026-11-16T12:05:31.512+08:00",
  "stats": { "depth_valid_ratio": 0.97, "center_median_m": 0.402 }
}
```

- `health_check`:讀 `~/.config/spoonfull/calibration_log.jsonl` 裡**同序號**最近一筆 `item == "health_check"`;沒有就 `null`。
- `opencv_intrinsics`:讀 `~/.config/spoonfull/rgb_intrinsics.json` (realsense_tool 產生),**序號與解析度都相符**才帶,否則 `null`。`camera_matrix` 攤平成 9 個數。
- `captured_at`:機台本地時間,**帶時區** (`+08:00`)。

### 1.3 相機設定 (每次啟動都載入同一份)

設定檔 `~/.config/spoonfull/camera_settings.json` (環境變數 `SPOONFULL_CAMERA_SETTINGS` 可改路徑);不存在時用預設值:

```json
{ "preset": "high_accuracy", "depth_units": 0.0001, "emitter_enabled": true,
  "color_auto_exposure": false, "color_exposure": 166, "color_gain": 64,
  "color_auto_white_balance": false, "color_white_balance": 4600,
  "disparity_shift": 0, "advanced_preset_file": null }
```

啟動串流後依序:`advanced_preset_file` (RealSense Viewer 匯出的 Advanced Mode JSON) 有就 `load_json` →
visual preset → `depth_units` → 投射器 → RGB 曝光 / 白平衡 → disparity shift (advanced mode)。
任一項相機不支援就記 log 跳過,實際套用的值寫進 meta。**不開任何後處理濾波 (含補洞)。**
`--write-default-settings` 把預設值寫成設定檔 (已存在不覆蓋)。

### 1.4 CLI

```
realsense_bridge.py --probe
realsense_bridge.py --once COLOR.png DEPTH.png META.json [--frames N] [--serial S] [--timeout SEC]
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

## 2. 上傳格式 (機台 → server)

### 2.1 三種上傳

| `upload_type` | 何時 | 端點 |
|---|---|---|
| `meal` | 每餐的餐前 / 餐後 | `POST api/machine/records/` (既有端點,加欄位) |
| `calibration` | 空秤校正 (3-4) | `POST api/machine/captures/` (新) |
| `daily_check` | 每日開機檢查 | `POST api/machine/captures/` (新) |

### 2.2 `meta.json` (schema 1.0)

App 用 bridge meta + 紀錄資訊 + 秤組成,與 PDF 範例相同,另外多幾個選填鍵 (標 ★):

```json
{
  "schema_version": "1.0",
  "upload_type": "meal",
  "record_id": "R20261116-0012",
  "phase": "before",
  "subject_code": "S017",
  "device_id": "<App 的 hardware UUID>",
  "captured_at": "2026-11-16T12:05:31+08:00",
  "software": { "app": "1.0.123", "realsense_bridge": "0.2.0", "librealsense": "2.56.3" },
  "camera": { "model": "D435f", "serial": "…", "firmware": "…", "preset": "high_accuracy", "disparity_shift": 0,
              "health_check": { "value": 0.12, "checked_at": "2026-11-10" } },
  "depth": { "width": 848, "height": 480, "depth_scale_m": 0.0001, "frames_merged": 1, "intrinsics": { … } },
  "color": { "width": 1280, "height": 720, "intrinsics": { … }, "opencv_intrinsics": { … } },
  "depth_to_color": { "rotation": [ … ], "translation_m": [ … ] },
  "world_calibration_id": "W-20261114-01",
  "scale": { "weight_g": 612.4, "stable": true, "samples": 20, "std_g": 0.3, "source": "hx711" },
  "notes": "",
  "note_tags": ["咬不動"],                                  ★
  "dishes": ["白飯", "滷雞腿", "炒青菜"],                    ★ 照服員確認過的菜名
  "meal": { "bed_id": "R101-1", "patient_id": "17", "meal_id": "M3", "meal_time_slot": "T1" },  ★ meal 才有
  "client_record_id": "<UUID>",                            ★ 這次上傳的去重鍵
  "quality_check": { … },                                  ★ 既有的拍照品質檢查
  "environment": { "temperature_c": 23.1, "humidity_pct": 55 }  ★ 有填才帶
}
```

欄位規則:

| 欄位 | client 怎麼填 |
|---|---|
| `record_id` | meal:`R{yyyyMMdd}-{NNNN}`,NNNN 是機台當天流水號 (4 位)。**同一住民、同一餐 (meal_id + 時段)、同一天的餐前與餐後共用同一個**;餐後找不到餐前時另開新號並提示「找不到餐前,這筆無法配對」。calibration:`C{yyyyMMdd}-{NNNN}`;daily_check:`D{yyyyMMdd}-{NNNN}` |
| `phase` | meal:`before` / `after`;其他類型為 `null` |
| `subject_code` | 床位 API 的 `subject_code` (新的選填欄位);沒給就用 `patient_id`。**不放姓名**。calibration / daily_check 為 `null` |
| `captured_at` | 快門時間,本地時間帶時區 (秒) |
| `world_calibration_id` | calibration 一律 `null`;其他帶目前存的編號,沒有就 `null` |
| `scale.source` | 序列埠 / TCP (ESP32 + HX711) → `hx711`;USB HID 秤 → `usb_hid`;手動輸入 → `manual`;沒有秤 / 模擬秤 → `dummy` (`weight_g` 填模擬值或 0) |
| `scale.samples` / `std_g` | 判定穩定的那段讀數的筆數與標準差 |

### 2.3 `POST api/machine/records/` (meal) — 在既有欄位外新增

| 欄位 | 說明 |
|---|---|
| `image` | **color PNG** (`{uuid}.png`,`image/png`,1280×720 無損)。選擇圖片的開發流程仍可能是 JPEG |
| `depth_raw` | **原始深度** PNG 檔 (`{uuid}_depth.png`,`image/png`,848×480,值 × `depth_scale_m` = 公尺,未對齊) |
| `meta` | 上面的 `meta.json` 檔 (`application/json`,檔名 `meta.json`,與本機存的檔案逐 byte 相同) |
| `upload_type` | `meal` |
| `meal_record_id` | = `meta.record_id` (配對餐前餐後用;回應裡的 `record_id` 仍是 server 的紀錄編號) |
| `subject_code` | = `meta.subject_code` |

**新格式不使用舊的 `depth` / `depth_meta` 欄位**:舊 server 會把它們當成「對齊到彩色、單位 mm」的舊格式而算錯;
改用新欄位名,舊 server 只會忽略多出來的欄位 (等同只收到 RGB),新 server 讀 `depth_raw` + `meta`。

舊欄位 (`bed_id`、`patient_id`、`meal_id`、`meal_time_slot`、`before_after`、`capture_time`、`device_id`、
`client_record_id`、`weight_g`、`edge_result`) 全部照舊。

### 2.4 回應雜湊 (上傳規則 2)

server 成功回應的 `data` 可帶:

```json
"files": { "image": { "sha256": "…", "bytes": 1234 }, "depth_raw": { "sha256": "…" }, "meta": { "sha256": "…" } }
```

(captures 端點的鍵是 `color` / `depth` / `meta`)。client 對送出的每個檔案 part 算 SHA-256:

- 有回 `files`:**每個回傳的雜湊都要相符**才標記已同步;不符 → `UPLOAD_HASH_MISMATCH`,可重試 (重新上傳)。
- 沒回 `files` (舊 server):照舊以 200 視為完成,log 記一次「server 沒回雜湊」。
- 本機檔案在「已同步」之後才依既有保留期限刪除;未同步的永遠不刪。

### 2.5 `POST api/machine/captures/` (calibration / daily_check)

multipart:

| 欄位 | 說明 |
|---|---|
| `upload_type` | `calibration` / `daily_check` |
| `client_capture_id` | UUID,去重鍵 (同一個再送 → 回原本那筆) |
| `device_id` | App 的 hardware UUID |
| `record_id` | = `meta.record_id` |
| `color` | color.png (`image/png`) |
| `depth` | depth.png (`image/png`) |
| `meta` | meta.json (`application/json`,檔名 `meta.json`) |

成功回應 `data`:

```json
{ "capture_id": "CAP-000045", "duplicate": false,
  "files": { "color": { "sha256": "…" }, "depth": { "sha256": "…" }, "meta": { "sha256": "…" } },
  "status": "done",                       // "done" | "pending" (server 還在算)
  "world_calibration_id": "W-20261116-01", // calibration 算完才有
  "check": { "passed": true, "plane_offset_mm": 0.8, "aruco_count": 4, "message": "空秤高度 0.8 mm,ArUco 4 個" }
}
```

- calibration:有 `world_calibration_id` 就存起來 (連同相機序號、日期),之後每筆都帶。`status: pending` 時
  client 之後以 `GET api/machine/calibration/` 取得 (§2.6)。
- daily_check:`check.passed == false` → 顯示 `message` 並提示「重做空秤校正 (3-4)」。沒有 `check` (server 還沒算) → 顯示「已上傳,等待 server 檢查」。
- 錯誤碼:`CAMERA_CHANGED` (422,序號或韌體與世界座標不符,client 清掉存的 `world_calibration_id` 並提示重做校正)。

### 2.6 `GET api/machine/calibration/`

```json
{ "world_calibration_id": "W-20261116-01", "camera_serial": "123456789012", "created_at": "2026-11-16T10:02:11+08:00",
  "status": "done", "last_daily_check": { "date": "2026-11-16", "passed": true, "message": "…" } }
```

尚未建立:`world_calibration_id: null`。啟動時與每次完整同步時呼叫;404 (舊 server) 忽略。

### 2.7 `POST api/machine/records/missing-after/` (缺餐後)

JSON:`{ "meal_record_id": "R20261116-0012", "client_mark_id": "<UUID>", "device_id": "…", "patient_id": "17",
"bed_id": "R101-1", "meal_id": "M3", "meal_time_slot": "T1", "marked_at": "2026-11-16T14:10:00+08:00", "note": "" }`
→ `{ "success": true, "data": { "duplicate": false } }`。離線時進佇列。

所有新端點的錯誤信封、狀態碼語意、重試規則與 API.md §3 相同。

---

## 3. 每餐流程 (6-4)

1. 選住民:沿用病房 → 床位。
2. 拍照畫面 (預覽):
   - 顯示**即時重量**與「穩定 / 晃動中」;**有秤時,秤沒穩定不能按快門** (按了顯示「秤還在晃動,手離開餐盤再拍」)。
   - 顯示 `ArUco n/4`;少於設定的數量時提示「標記被擋住,請把手移出畫面」(不擋快門)。
   - 快門 = 用**穩定那段讀數**當這筆的重量 (`samples` / `std_g` 來自那段)。
3. 確認頁:
   - **菜名清單**:預設帶菜單 API 的 `dishes` (新的選填欄位,字串陣列;沒給就空),可改名、刪除、新增。餐後預設帶同一個 `record_id` 餐前確認過的菜名。
   - **備註**:快速選項 `咬不動`、`身體不適`、`提早離席`、`帶走留著吃`、`打翻或灑出`、`另外加菜或分給別人` (可複選) + 自由文字。
   - 按上傳 → 等畫面顯示「上傳成功」才算完成 (離線時顯示「已存在機台,連線後自動上傳」)。
4. **重拍**:在床位頁對同一餐同一階段再拍一次 → 新的 `client_record_id`、同一個 `record_id`;舊的本機紀錄標「已取代」(仍會上傳,server 以 `captured_at` 最新的為準)。**同一個 `record_id` 已經有餐後紀錄時,不能再重拍餐前** (按鈕停用並說明)。
5. **缺餐後**:床位頁對「有餐前、沒餐後」的餐點提供「標記缺餐後」(確認對話框) → §2.7;標記後不能再拍這餐的餐後。
6. 灑湯提醒:餐後上傳成功後提示「湯汁灑到秤盤請先擦乾再進行下一位」。

## 4. 校正與每日檢查

### 4.1 空秤校正 (建立世界座標,3-4) — 硬體設定頁

1. 開機未滿 15 分鐘 (`/proc/uptime`) → 警告「相機與秤需暖機 15 分鐘,還剩 N 分鐘」(可強制繼續,meta `notes` 記 `warmup_incomplete`)。
2. 確認「秤盤已清空,只留底墊與 ArUco」。
3. 秤歸零 (tare),讀一次穩定讀數。
4. bridge `--once … --frames 30` → 組 meta (`upload_type: calibration`、`world_calibration_id: null`) → 上傳 captures。
5. 收到 `world_calibration_id` → 存入硬體設定 (含相機序號、時間) 並顯示;pending → 顯示「已上傳,server 計算中」。
6. 每筆校正寫一筆本機校正紀錄 (§6)。

### 4.2 每日開機檢查

- 觸發:App 進到病房列表時,若**今天還沒做**過 (以本機日期) → 跳出「每日開機檢查」畫面;可以「稍後」但病房列表頂端會一直顯示提醒。
- 步驟:暖機提醒 (同 4.1) → 清空秤盤 → 歸零 → (選填) 溫度 / 濕度 → 拍空秤 (`--frames 1`) → 上傳 `daily_check` → 顯示 server 結果。
- 相機序號與存的世界座標序號不同 → 直接提示「相機已更換,請重做空秤校正」。
- 沒有 `world_calibration_id` → 提示先做空秤校正。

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
硬體設定頁有「校正紀錄」列表 (最新在上)。

## 7. 實驗模式 (階段 4、5)

設定 → 實驗模式 (研究人員用,不需選住民;一樣上傳到 `captures`,`upload_type` 分別為 `simulated_meal`、`volume_validation`,meta 多一個 `experiment` 物件):

- **模擬用餐 (5-2)**:輸入便當編號 (例 `B03`)、店家、日期、菜名清單、便當盒款式 → 依序拍 `P1`…`P5`、`EMPTY`;
  每一階段可輸入各道菜「取走的克數」(參考秤),App 推算剩餘重量;記錄內建秤重量、溫度、備註。
  meta.experiment:`{ "kind": "simulated_meal", "bento_id": "B03", "stage": "P2", "store": "…", "box_style": "…", "dishes": [{"name":"滷雞腿","removed_g":20,"remaining_g":85}], "temperature_c": 23.1 }`
- **體積驗證 (4-2、4-3)**:方塊尺寸 (2 / 4 / 6 cm,可輸入實測長寬高)、3×3 位置、第幾次 → 81 筆的進度表;另有「便當盒內:有方塊 / 拿出後」兩拍。
  meta.experiment:`{ "kind": "volume_validation", "cube": "4cm", "cube_dims_mm": [40.1,40.0,39.9], "position": "center", "repeat": 2, "in_box": false }`
- 每拍一列寫進本機 CSV (5-4 欄位:便當編號、階段、時間戳、菜名、該菜剩餘重量、整盤重量、影像檔名、溫度、備註),
  可在實驗模式頁「匯出 CSV」(存到家目錄 `spoonfull_experiments/`),檔名用 `B03_P2_color.png` 規則一起複製照片。

---

## 8. 驗收

- `flutter analyze` 無錯、`flutter test` 全過 (新增功能各有單元 / widget 測試)。
- `python3 -m unittest discover -s deploy/tests -v` 全過 (bridge 的 mock 輸出格式、中位數合併、meta 組裝)。
- `SPOONFULL_REALSENSE_MOCK=1` + `USE_MOCK_API=true` 可走完:每日檢查 → 空秤校正 → 餐前 (等穩定、確認菜名) → 餐後 → 重拍 → 缺餐後 → 實驗模式。
- CI 在 GitHub 上編出 linux-arm64,機台桌面有捷徑可開啟。
