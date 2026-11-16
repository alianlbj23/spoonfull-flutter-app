# ESP32 + HX711 秤韌體

機台的秤:荷重元 → HX711 → ESP32 → USB → Raspberry Pi 5。ESP32 只送 HX711 的**原始讀數**,
換算成公克、歸零、多點校正都在 App 做 (規格見 [docs/REALSENSE_CLIENT_SPEC.md](../../docs/REALSENSE_CLIENT_SPEC.md) §5)。

## 接線

```
荷重元 (4 線)             HX711 模組              ESP32
  紅  E+  ─────────────── E+
  黑  E-  ─────────────── E-
  白  A-  ─────────────── A-
  綠  A+  ─────────────── A+
                          GND ──────────────────── GND
                          VCC ──────────────────── 3V3
                          DT  ──────────────────── GPIO16
                          SCK ──────────────────── GPIO4
                                                   USB ──── Pi 5 (USB 埠)
```

- 荷重元線色各廠牌不同,以荷重元的規格書為準:E+/E- 是激勵電壓,A+/A- 是訊號。
  放上重物時讀數變小 (負的方向) 就把 A+ / A- 對調 (或交給 App 的校正處理,斜率會是負的)。
- HX711 的 VCC 接 **3V3** (不要接 5V,ESP32 的 GPIO 只耐 3.3V)。
- 腳位可以改:修改 `esp32_hx711.ino` 最上面的 `HX711_DT_PIN`、`HX711_SCK_PIN`。
  避開 GPIO6–11 (接 flash) 與開機會用到的 GPIO0 / 2 / 12 / 15。
- HX711 模組的 RATE 腳接地 = 10 SPS (建議,雜訊較小);接 VCC = 80 SPS,韌體會把 100 ms 內的讀數平均成一行。
- 荷重元與 HX711 之間的線越短越好,遠離馬達、電源線。

## 燒錄

需要 ESP32 的 Arduino 核心 (Espressif `esp32`,2.x 或 3.x 都可以)。**不需要任何函式庫** (HX711 時序直接寫在程式裡)。

### Arduino IDE

1. 「檔案 → 偏好設定 → 額外的開發板管理員網址」加入
   `https://espressif.github.io/arduino-esp32/package_esp32_index.json`
2. 「工具 → 開發板 → 開發板管理員」搜尋 `esp32` 安裝 (Espressif Systems)。
3. 開啟 `firmware/esp32_hx711/esp32_hx711.ino`,「工具 → 開發板」選你的板子 (一般 DevKit 選 `ESP32 Dev Module`),
   「工具 → 序列埠」選 ESP32 那個埠,按「上傳」。
4. 打開「序列埠監控視窗」設 115200 baud,應該看到每秒約 10 行 `RAW,…`。

### arduino-cli (可以直接在 Pi 5 上燒)

```bash
arduino-cli config init
arduino-cli config add board_manager.additional_urls https://espressif.github.io/arduino-esp32/package_esp32_index.json
arduino-cli core update-index
arduino-cli core install esp32:esp32
arduino-cli compile --fqbn esp32:esp32:esp32 firmware/esp32_hx711
arduino-cli upload  --fqbn esp32:esp32:esp32 -p /dev/ttyUSB0 firmware/esp32_hx711
arduino-cli monitor -p /dev/ttyUSB0 -c baudrate=115200
```

ESP32-S3 / C3 等板子把 `--fqbn` 換成對應的 (`esp32:esp32:esp32s3`、`esp32:esp32:esp32c3`)。
上傳卡在 `Connecting...` 時按住板子的 BOOT 鍵直到開始寫入。

## 通訊協定 (USB 序列埠 115200 8N1)

| 方向 | 內容 | 說明 |
|---|---|---|
| ESP32 → Pi | `RAW,<int32>` | 約 10 Hz,HX711 的 24-bit 原始值 (有號數,增益 128,A 通道)。**韌體不換算** |
| ESP32 → Pi | `ERR,HX711_TIMEOUT` | 超過 1 秒讀不到 HX711 (接線 / 供電),每秒一行 |
| Pi → ESP32 | `T` | 歸零:回 `OK,TARE`。歸零由 App 記錄 offset,韌體只回覆 |
| Pi → ESP32 | `I` | 回 `OK,INFO,esp32_hx711,1.0` (韌體名稱與版本) |
| Pi → ESP32 | 其他 | 回 `ERR,UNKNOWN_CMD` |

指令一行一個字母,以 `\n` 結尾 (`\r\n` 也可以),大小寫皆可。手動測試:

```bash
stty -F /dev/ttyUSB0 115200 raw -echo && cat /dev/ttyUSB0      # 看讀數 (Ctrl-C 結束)
echo T > /dev/ttyUSB0                                          # 另開一個終端機送指令
```

## App 設定

硬體設定 → 秤:

| 欄位 | 值 |
|---|---|
| 類型 | **序列埠 / HX711 (USB)** |
| 裝置 | `/dev/ttyUSB0` (板子用 CP210x / CH340 USB 轉序列晶片);ESP32-S3 / C3 原生 USB 是 `/dev/ttyACM0` |
| 鮑率 | `115200` |

`ls /dev/ttyUSB* /dev/ttyACM*` 可以看實際是哪一個。執行 App 的帳號要在 `dialout` 群組 (安裝時已處理;
手動加入:`sudo usermod -aG dialout $USER` 後重新登入)。

接著做「秤校正」(硬體設定 → 秤校正):空秤歸零後依序放砝碼,App 求出斜率與 offset,之後讀數才是公克。
每天開機只需要歸零。
