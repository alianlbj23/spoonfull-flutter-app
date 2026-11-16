// ESP32 + HX711 秤韌體 (docs/REALSENSE_CLIENT_SPEC.md §5.1)
//
// 經 USB 序列埠 115200 baud,約每 100 ms 送一行原始讀數:
//   RAW,<int32 counts>       HX711 的 24-bit 原始值 (有號數),韌體不做任何換算
// 收到指令 (一行一個字母,大小寫皆可):
//   T  → OK,TARE              歸零由 App 處理 (只改 App 存的 offset),韌體只回覆收到
//   I  → OK,INFO,esp32_hx711,1.0
//   其他 → ERR,UNKNOWN_CMD
// 超過 1 秒讀不到 HX711 (接線 / 供電問題) 時每秒送一行 ERR,HX711_TIMEOUT (App 會忽略 ERR 開頭的行)。
//
// 換算成公克在 App:g = (counts − offset) × slope,係數由 App 的「秤校正」精靈求出。
// 不需要任何函式庫:HX711 的時序直接用 GPIO 產生 (讀 24 bit 時關中斷,避免時脈被拉長)。

#include <Arduino.h>

// ---------------------------------------------------------------- 腳位與參數 (依實際接線修改)
static const int HX711_DT_PIN = 16;   // HX711 DT (DOUT)
static const int HX711_SCK_PIN = 4;   // HX711 SCK (PD_SCK)
static const unsigned long BAUD = 115200;
static const unsigned long REPORT_INTERVAL_MS = 100;  // 約 10 Hz
static const unsigned long TIMEOUT_MS = 1000;

static const char *FIRMWARE_NAME = "esp32_hx711";
static const char *FIRMWARE_VERSION = "1.0";

// 讀完 24 bit 後多送的時脈數決定下一次轉換的通道 / 增益:1 = A 通道 128 倍、2 = B 通道 32 倍、3 = A 通道 64 倍
static const int GAIN_128_EXTRA_PULSES = 1;

static portMUX_TYPE hx711Mux = portMUX_INITIALIZER_UNLOCKED;

// ---------------------------------------------------------------- HX711
static bool hx711Ready() {
  return digitalRead(HX711_DT_PIN) == LOW;  // DT 拉低 = 新的轉換結果可以讀了
}

// 讀一筆 24-bit 原始值 (呼叫前要先確認 hx711Ready())。
// SCK 維持高電位超過 60 µs 會讓 HX711 進入省電模式,所以整段讀取期間關中斷 (critical section)。
static int32_t hx711Read() {
  uint32_t value = 0;
  portENTER_CRITICAL(&hx711Mux);
  for (int i = 0; i < 24; i++) {
    digitalWrite(HX711_SCK_PIN, HIGH);
    delayMicroseconds(1);  // 資料手冊:時脈高 / 低電位至少 0.2 µs
    value = (value << 1) | (digitalRead(HX711_DT_PIN) == HIGH ? 1u : 0u);
    digitalWrite(HX711_SCK_PIN, LOW);
    delayMicroseconds(1);
  }
  for (int i = 0; i < GAIN_128_EXTRA_PULSES; i++) {
    digitalWrite(HX711_SCK_PIN, HIGH);
    delayMicroseconds(1);
    digitalWrite(HX711_SCK_PIN, LOW);
    delayMicroseconds(1);
  }
  portEXIT_CRITICAL(&hx711Mux);
  if (value & 0x800000u) {
    value |= 0xFF000000u;  // 24-bit 二補數 → 32-bit 有號數
  }
  return (int32_t)value;
}

// ---------------------------------------------------------------- 指令
static char cmdBuf[32];
static size_t cmdLen = 0;

static void handleCommand(const char *cmd) {
  if (cmd[0] == '\0') {
    return;  // 空行 (例如 \r\n 的 \n)
  }
  if (cmd[1] == '\0' && (cmd[0] == 'T' || cmd[0] == 't')) {
    Serial.println("OK,TARE");
  } else if (cmd[1] == '\0' && (cmd[0] == 'I' || cmd[0] == 'i')) {
    Serial.print("OK,INFO,");
    Serial.print(FIRMWARE_NAME);
    Serial.print(",");
    Serial.println(FIRMWARE_VERSION);
  } else {
    Serial.println("ERR,UNKNOWN_CMD");
  }
}

static void pollCommands() {
  while (Serial.available() > 0) {
    int c = Serial.read();
    if (c < 0) {
      return;
    }
    if (c == '\n' || c == '\r') {
      cmdBuf[cmdLen] = '\0';
      handleCommand(cmdBuf);
      cmdLen = 0;
    } else if (c != ' ' && c != '\t') {
      if (cmdLen < sizeof(cmdBuf) - 1) {
        cmdBuf[cmdLen++] = (char)c;
      } else {
        cmdLen = 0;  // 太長的垃圾輸入:整行丟掉
      }
    }
  }
}

// ---------------------------------------------------------------- 主程式
static int64_t sampleSum = 0;  // 這個回報週期內讀到的樣本 (HX711 RATE 接高電位時是 80 SPS)
static int32_t sampleCount = 0;
static unsigned long lastReportMs = 0;
static unsigned long lastSampleMs = 0;
static unsigned long lastTimeoutMsgMs = 0;

void setup() {
  Serial.begin(BAUD);
  pinMode(HX711_DT_PIN, INPUT);
  pinMode(HX711_SCK_PIN, OUTPUT);
  digitalWrite(HX711_SCK_PIN, LOW);  // SCK 低電位 = HX711 正常工作 (高電位太久會省電關機)
  lastReportMs = lastSampleMs = millis();
}

void loop() {
  pollCommands();

  unsigned long now = millis();
  if (hx711Ready()) {
    sampleSum += hx711Read();
    sampleCount++;
    lastSampleMs = now;
  }

  if (now - lastReportMs >= REPORT_INTERVAL_MS) {
    lastReportMs = now;
    if (sampleCount > 0) {
      // 一個週期內有多筆時送平均 (仍是原始 counts);HX711 10 SPS 時每行就是一筆
      int32_t avg = (int32_t)(sampleSum / sampleCount);
      Serial.print("RAW,");
      Serial.println(avg);
      sampleSum = 0;
      sampleCount = 0;
    }
  }

  if (now - lastSampleMs > TIMEOUT_MS && now - lastTimeoutMsgMs >= TIMEOUT_MS) {
    lastTimeoutMsgMs = now;
    Serial.println("ERR,HX711_TIMEOUT");
  }
}
