# 一鍵安裝 (Linux) — 設計

日期:2026-12-14　狀態:草稿,待使用者確認後才開始實作
相關:[PROGRESS.md](../../../PROGRESS.md)「進行中:一鍵安裝」(兩個實驗的結果)、[deploy/spoonfull.py](../../../deploy/spoonfull.py)(現在的安裝流程)

標記:**[使用者決定]** = 使用者在對話中明確決定的;**[設計決定]** = 寫文件的人 (Claude) 的判斷,使用者可推翻;沒標的是現況或推論。

---

## 1. 為什麼要做

現在 Release 只有 Flutter 編好的壓縮檔。要讓一台機台能用,得 clone 專案、開終端機跑 `python3 deploy/spoonfull.py`、在選單裡一步步裝套件、udev、kiosk;相機驅動在 Pi 5 上還要現場編 30–45 分鐘。使用者是**非本科系的人**,這條路他們走不完。

目標 [使用者決定]:從瀏覽器下載 GitHub 上**一個檔案,點兩下**,之後全部在畫面上完成,**包括 RealSense 相機驅動**;每一步自動偵測、自動設定,有防呆,出錯用白話說明下一步怎麼做。

### 成功的樣子
一個沒碰過 Linux 終端機的人,拿到一台剛灌好系統、已登入桌面、有網路的 Pi 5 / Jetson / Ubuntu 桌機,在 15 分鐘內 (不含下載時間) 做到:App 開起來、看得到相機畫面、(正式機台) 重開機後自動全螢幕進入 App。過程中**不開終端機、不打指令、只輸入一次登入密碼**。

### 不做 (這一版)
- Windows、Mac [使用者決定:之後再做,且兩者也要接相機與秤]。這份設計不能把它們堵死 (見 §9)。
- 舊系統:Pi OS Bookworm、JetPack 6、Ubuntu 22.04 [使用者決定:機台都是新系統]。偵測到時明確擋下並說明。
- **秤 (偵測與秤校正)**:這一版不做 [使用者決定:目前沒有磅秤,有了之後再加]。已經決定好的做法記在 §13,之後照那裡加回來。
- 相機 RGB 內參校正 (`realsense_tool.py` 的終端機流程):留在維護工具,精靈只做「偵測得到、拍得到」[設計決定:精靈太長會讓人中途放棄]。
- 直接接在 GPIO 的 HX711 (`spoonfull-hx711` 服務):不放進精靈,仍由 `spoonfull.py` 設定 [設計決定:新秤走 ESP32 USB;GPIO 版要裝 Python GPIO 套件、依板子不同,防呆成本高]。
- 取代 `spoonfull.py`:保留給開發 / 維護的人,一般使用者不會碰到。

### 反目標 (技術上會動、但算失敗)
- 使用者需要打開終端機、複製貼上指令,或看到英文錯誤堆疊才知道發生什麼事。
- 精靈把已經在用的機台設定 (配對、校正、硬體設定、資料庫) 洗掉。
- 自動更新 (`UpdateService`) 因為安裝方式改變而失效或和套件管理互相打架。
- 在機台上現場編譯任何東西。

---

## 2. 支援的機器

| 機器 | 系統 | CPU | 判斷方式 |
|---|---|---|---|
| Raspberry Pi 5 | Pi OS Trixie (Debian 13) | arm64 | `/proc/device-tree/model` 含 `Raspberry Pi 5`;`/etc/os-release` `VERSION_CODENAME=trixie` |
| Jetson (Orin 系列) | JetPack 7 (Ubuntu 24.04) | arm64 | `/etc/nv_tegra_release` 為 `R38` 以上 |
| 一般桌機 | Ubuntu 24.04 | x64 | `/etc/os-release` `VERSION_ID=24.04`,`uname -m` = `x86_64` |

最低條件:glibc 2.38 以上 (PyPI 的 aarch64 `pyrealsense2` 實際需要 GLIBC 2.38 / GLIBCXX 3.4.32,見 PROGRESS 實驗 2)。其他 Debian 系、glibc 夠新的機器:允許安裝但標「未驗證」。

---

## 3. 使用者看到的流程

```
瀏覽器下載 spoonfull-linux-<arm64|amd64>.deb
  → 檔案管理員點兩下 → 系統的套件安裝程式 (Ubuntu KDE 是 QApt) → 輸入一次密碼 → 安裝
  → 安裝完自動開啟 Spoonfull (也可以點桌面 / 選單上的圖示)
  → App 第一次開啟進入「設定精靈」
       1 檢查這台機器
       2 下載相機元件 (進度條)
       3 接上相機 → 自動偵測 → 試拍一張
       4 這台是正式機台嗎?(是 → 開機自動全螢幕)
       5 完成 → 進入 App 原本的歡迎 / 配對流程
       (秤的步驟之後加在 3 和 4 之間,見 §13)
```

- 每一步都有「為什麼要做這一步」一句話、進度、成功打勾。
- 失敗時:白話原因 + 具體下一步 + 「重試」;非必要的步驟另有「先略過」。相機可以略過 (例如還沒到貨),之後從設定頁「重新執行設定精靈」補做。
- 精靈全程不需要輸入密碼 (見 §5 權限)。

### 已經裝過的機台 (再點一次 .deb,或從設定頁進入)
精靈變成「檢查 / 修復」:同樣跑 1–4 步的檢查,只列出有問題的項目並提供修復;**不重設**配對、校正、硬體設定、資料庫。舊的 `spoonfull.py` 方式裝好的機台也要能被認出來並接手 (見 §6.4)。

---

## 4. 交付物 (GitHub Release)

在現有 Release (`latest`) 上**新增**,現有檔案與 `version.json` 格式不改 (自動更新依賴它們):

| 檔案 | 給誰 | 內容 |
|---|---|---|
| `spoonfull-linux-arm64.deb` | 使用者下載 (Pi 5、Jetson) | 見 §5 |
| `spoonfull-linux-amd64.deb` | 使用者下載 (Ubuntu 桌機) | 見 §5 |
| `spoonfull-camera-linux-arm64.tar.gz` | 精靈下載 | 相機元件 (見 §7) |
| `spoonfull-camera-linux-x64.tar.gz` | 精靈下載 | 相機元件 |
| `spoonfull-linux-*.tar.gz`、`windows`、`version.json` | 自動更新 | 不變 |

- **檔名固定、不帶版本號** [設計決定]:`latest` Release 靠同名覆蓋只留最新一份,固定檔名才有固定網址 `https://github.com/<owner>/<repo>/releases/latest/download/spoonfull-linux-arm64.deb`,可以寫進 README、印成 QR code。版本記在 `.deb` 的 control `Version: 1.0.<run_number>` (和 App 的 build 同一個數字)。
- Release 說明的表格最上面改成「**一般使用者下載這個**:Pi 5 / Jetson → `spoonfull-linux-arm64.deb`,Ubuntu 桌機 → `spoonfull-linux-amd64.deb`」。
- `.deb` **不**放進 `version.json` (App 不用 `.deb` 自動更新,見 §5.5)。
- `.deb` 的檔名與 control 欄位一律英文 [實驗 1:中文 Description 在 QApt 顯示成亂碼]。

---

## 5. `.deb` 套件

### 5.1 為什麼是 .deb [設計決定]
瀏覽器下載的檔案會失去執行權限,`.sh` / AppImage / 執行檔點兩下多半打不開;`.deb` 不需要執行權限,點兩下交給系統的套件安裝程式,系統自己會問密碼並處理相依套件。三種目標機器都是 Debian 系。實驗 1 已在 Ubuntu 24.04 KDE 驗證可行 (QApt)。**Pi OS、Jetson、GNOME 版 Ubuntu 還沒驗證**,見 §11 風險。

### 5.2 內容
以 `Architecture: arm64` / `amd64` 各一份 (要帶 Flutter App 本體,精靈就是 App)。

| 路徑 | 說明 |
|---|---|
| `/usr/lib/spoonfull/bundle/` | App 的「種子」:這次編好的 Flutter bundle (和 `spoonfull-linux-*.tar.gz` 同一份內容) |
| `/usr/lib/spoonfull/spoonfull-setup-helper` | 需要 root 的動作,只接受固定的子命令 (§5.4) |
| `/usr/share/polkit-1/actions/org.spoonfull.setup.policy` | 允許「目前登入桌面的使用者」免密碼執行 helper (§5.4) |
| `/usr/lib/udev/rules.d/99-spoonfull-hardware.rules` | 現在 `spoonfull.py` 的 `UDEV_RULES`,所有規則都加 `TAG+="uaccess"` |
| `/usr/lib/udev/rules.d/99-realsense-libusb.rules` | librealsense 的規則 (版本與相機元件一致) |
| `/usr/share/applications/spoonfull.desktop` + 圖示 | 選單圖示,執行 `/usr/bin/spoonfull` |
| `/usr/bin/spoonfull` | 啟動程式:執行 `/opt/spoonfull/spoonfull_flutter_app`,不存在時先從種子複製 |
| `/lib/systemd/system/spoonfull-kiosk.service` | 現在 `spoonfull.py` 的 `KIOSK_UNIT`;**安裝時不 enable** |

`Depends:` 放現在 `APT_PACKAGES` 中 App 本身需要的:`libgtk-3-0t64 | libgtk-3-0`、`libsecret-1-0`、`libjsoncpp26 | libjsoncpp25`、`libusb-1.0-0`、`fonts-noto-cjk`、`fonts-thai-tlwg`、`curl`、`policykit-1 | polkitd`、`systemd-timesyncd | chrony`。用 `A | B` 涵蓋 Trixie 與 Ubuntu 24.04 的套件名稱差異 (確切名稱由實作者在三種系統上查證)。**不再**需要 `python3-numpy`、`python3-opencv` (相機元件自帶)。

### 5.3 postinst 做的事 (root,不能問問題)
1. 找出登入中的桌面使用者:用 `loginctl` 找 seat0 上 active 的 x11 / wayland session [實驗 1:QApt 安裝時 `SUDO_USER`、`DISPLAY` 都是空的]。找不到 (例如從 SSH 安裝) → 只做系統層的設定,App 第一次開啟時再補使用者層的部分。
2. `/opt/spoonfull`:不存在 → 建立並從種子複製 bundle;已存在 → 只有種子的 build **比較新**才覆蓋 (比較 `/opt/spoonfull` 內記錄的 build 與種子的 build)。擁有者設為桌面使用者,**自動更新才能換檔案** (和現在 `spoonfull.py` 的 `chown -R` 相同)。`/opt/spoonfull` 不屬於 dpkg,所以 App 自我更新不會和 dpkg 衝突 [設計決定]。
3. `udevadm control --reload-rules && udevadm trigger`。
4. `timedatectl set-ntp true` (失敗只記錄;精靈第 1 步會再檢查時間)。
5. 在桌面使用者的桌面放圖示並標記信任 (`gio set … metadata::trusted true`) [實驗 1 已驗證可行]。
6. 以桌面使用者身分啟動 App 一次 (`runuser` + 該 session 的 `DISPLAY` / `WAYLAND_DISPLAY` / `XDG_RUNTIME_DIR` / `DBUS_SESSION_BUS_ADDRESS`,**並帶入語系**:讀 `/etc/default/locale`,沒有就用 `C.UTF-8`) [實驗 1:QApt 下沒有語系,zenity 解析中文參數失敗;帶語系這個修正還沒驗證]。
7. 每一步的結果寫到 `/var/log/spoonfull-install.log` (給精靈的「檢查」與疑難排解用);任何一步失敗都**不讓 dpkg 失敗** (失敗交給精靈修復),除非是會讓套件壞掉的錯誤。

prerm / postrm:移除時 disable kiosk 服務、拿掉桌面圖示;**不刪** `/opt/spoonfull` 與使用者資料 (`~/.local/share/...`、`~/.config/spoonfull`) [設計決定:移除重裝不能丟紀錄;要完全清除用 purge,purge 才刪 `/opt/spoonfull`,使用者資料一律不刪]。

### 5.4 精靈怎麼做需要 root 的事
精靈全程不問密碼 [設計決定]:`.deb` 安裝時已經問過一次,系統層的東西大多在 postinst 做完。剩下必須在精靈裡決定的 root 動作,透過 `pkexec /usr/lib/spoonfull/spoonfull-setup-helper <子命令>`,polkit policy 對 `allow_active` 設 `yes` (登入桌面的使用者免密碼),`allow_any` / `allow_inactive` 設 `no` (SSH 等遠端不行)。

helper 只接受下列子命令,**不接受任何使用者輸入的字串**:

| 子命令 | 做什麼 |
|---|---|
| `kiosk-enable <user>` | 把 kiosk unit 的 `User=` 設成 `<user>` 並 enable (user 必須是呼叫者本人,helper 用 `PKEXEC_UID` 核對) |
| `kiosk-disable` | disable --now |
| `repair-system` | 重跑 postinst 的系統層步驟 (udev reload、NTP、`/opt/spoonfull` 擁有者) |
| `status` | 輸出 JSON:`protocol` (helper 協定版本,整數) + 各項系統設定的狀態 (精靈第 1 步與修復用) |

這樣也不依賴圖形化密碼視窗 (polkit agent) 在每種桌面上都存在。

### 5.5 `.deb` 裝的系統層檔案怎麼更新 [設計決定]
App 會自動更新,但 helper、polkit policy、udev 規則、kiosk unit、`/usr/bin/spoonfull` 停在使用者當初裝的那一版。
- 這些檔案盡量少改、保持向下相容;App 寫明它需要的最低 helper `protocol`。
- App 發現 helper 不存在 (舊 `spoonfull.py` 機台) 或 `protocol` 太舊 → 需要 helper 的功能 (正式機台開關、系統修復) 顯示「請下載新的安裝檔並點兩下」,附固定下載網址;其他功能照常。
- **不**讓 App 用 root 自動安裝下載來的 `.deb` (等於 root 執行網路上的檔案,和「helper 不吃任意輸入」衝突)。

---

## 6. 設定精靈 (Flutter App 內)

精靈是 App 的一部分 [設計決定:使用者從頭到尾只看到一個程式;App 已經有多語言、觸控大按鈕、相機與秤的程式碼可以重用]。

### 6.1 什麼時候出現
- 第一次開啟、本機沒有「精靈已完成」的紀錄,**而且這台看起來是新機台** → 精靈。
- 「看起來不是新機台」= 已經配對過、或已存過硬體設定、或以 kiosk 模式 (`SPOONFULL_KIOSK=1`) 啟動。這些機台 (例如用 `spoonfull.py` 裝好、靠自動更新拿到含精靈這一版的現場機台) **直接記為精靈已完成、不跳精靈**,不擋現場作業 [設計決定]。它們若是舊系統 (Bookworm / JetPack 6),也只是在檢查模式裡把相機元件那一項標成不支援,不影響 App 其他功能。
- 精靈完成後 → App 原本的流程 (歡迎 → 配對 → 開機校正)。
- 設定頁加「重新執行設定精靈」→ 檢查 / 修復模式。
- kiosk 模式 (`SPOONFULL_KIOSK=1`) 啟動時若關鍵項目壞掉 (例如相機元件不見),不自己跳精靈 (避免擋住現場作業),改在畫面上提示「請到設定執行修復」[設計決定]。

### 6.2 步驟與防呆

**1. 檢查這台機器** (自動,約 5 秒)
| 檢查 | 失敗時 |
|---|---|
| 機器 / 系統在 §2 的表內 | 不支援 → 擋下,說明支援哪些;未驗證 → 警告但可繼續 |
| glibc ≥ 2.38 | 擋下相機步驟 (說明這版系統太舊,相機元件不能用),其他可繼續 |
| 網路連得到 GitHub | 擋下下載步驟,提示檢查網路,提供重試 |
| 系統時間正確 (和 HTTP `Date` 標頭差 < 5 分鐘) | 時間錯會讓 HTTPS 失敗:呼叫 `repair-system` 開 NTP,等待後重試 |
| `/opt/spoonfull` 可寫入 (自動更新需要) | `repair-system` 修擁有者 |
| 可用空間 ≥ 1 GB | 擋下,說明需要多少 |
| `helper status` 的各項 | 有問題 → `repair-system` |

**2. 下載相機元件**
- 下載 `spoonfull-camera-linux-<arch>.tar.gz`,顯示百分比與剩餘大小;比對 SHA-256 (來自 `version.json`);解到 `/opt/spoonfull/camera/` (先解到暫存資料夾、驗證完再改名,失敗不會留下半套)。
- 已經有同版本 → 跳過。下載中斷 → 可續傳或重試;空間不足、驗證失敗都有白話說明。

**3. 相機**
- 提示「請把相機接到藍色的 USB 3 孔」,配圖。
- 每 2 秒偵測一次 (bridge `--probe`),偵測到就顯示型號、序號、韌體版本、USB 類型。
- 接在 USB 2 → 警告 (可以用但很慢,建議換孔)。偵測不到超過 30 秒 → 列出可能原因 (沒插好、線材、供電、USB 孔)。
- 偵測到後自動試拍一張並顯示,使用者按「看起來正常」打勾。
- 實作者可重用 App 現有的相機預覽 / bridge 呼叫,不重寫。

**4. 正式機台?**
- 「這台是放在現場使用的機台」→ `kiosk-enable`:之後開機自動全螢幕進 App。
- 「這台是測試 / 開發用」→ 不啟用,從圖示開啟。
- 說明自動登入需要在系統設定開啟;精靈偵測自動登入是否已開,沒開就顯示該系統的開啟方式 (圖文),**不替使用者改系統登入設定** [設計決定:改顯示管理員設定各系統做法不同、出錯會進不了桌面]。

**5. 完成** → 寫入「精靈已完成」,進入 App 原本的流程。

### 6.3 相機元件與 App 的銜接
- `CameraService` 找 Python 的順序加一條:`SPOONFULL_PYTHON` 環境變數 → **`/opt/spoonfull/camera/python/bin/python3` (存在時)** → `python3`。bridge 腳本仍用 App 內附的那份 (跟著 App 一起自動更新)。
- 用相機元件的 Python 時加 `-s -E`,不讓機器上原本的 Python 套件混進來 [實驗 2:已驗證和系統的 pyrealsense2 2.56.3 互不干擾]。

### 6.4 已經用 `spoonfull.py` 裝好的機台
- 它們已有 `/opt/spoonfull`、kiosk 服務、`/etc/udev/rules.d/99-spoonfull-hardware.rules`、可能有自己編的 `/usr/local` librealsense。
- postinst 不覆蓋較新的 `/opt/spoonfull`;`/etc/udev/rules.d` 的舊規則保留 (同名時 `/etc` 優先,內容相同,無害)。
- 精靈的檢查模式要認得「kiosk 服務已 enable」「相機用系統 Python 也能用」這些既有狀態,不把它們當成錯誤。

---

## 7. 相機元件 (CI)

以實驗 2 (`spike/realsense-arm64`) 為基礎,正式加進 `.github/workflows/build.yml`:

- 內容:可攜式 CPython 3.12 (python-build-standalone,比對 SHA-256) + `pyrealsense2` + `numpy` + `opencv-python`,全部固定版本;**不含** bridge / tool 腳本 (腳本跟 App 走,見 §6.3)。
- arm64 在 `ubuntu-24.04-arm` 組裝 (PyPI aarch64 wheel 需要 glibc 2.38);x64 在 `ubuntu-24.04`。
- CI smoke test (無相機):載入、`ldd` 無缺、`--mock` probe / 拍照格式 (沿用 `spike/realsense-arm64/smoke_test.sh`)。
- 實驗結果:arm64 下載 125 MB、解開 378 MB;x64 解開 516 MB。**縮小** (例如改用 `opencv-python-headless`、刪 pip / 測試檔) 由實作者評估,前提是 App 用到的功能 (bridge 的 aruco、PNG 讀寫) 都還在。
- 版本變動時才需要重新下載;`version.json` 加 `camera` 欄位 (版本 + 各平台 SHA-256)。相機元件**自動更新**:這一版不做,精靈的檢查 / 修復模式發現版本不同時提供更新 [設計決定]。
- 相容性:bridge 腳本跟著 App 自動更新,相機元件不會。相機元件內放 `camera-version` 檔;App 寫明需要的最低相機元件版本,不夠時相機畫面提示到設定執行修復。CI 每次都用**這次的** bridge 對**已發佈的**相機元件跑 smoke test,改到 bridge 的相依時才不會默默壞掉。

---

## 8. 測試

依專案規則:純邏輯用 TDD、硬體與 UI 把邏輯拆出來測,無法自動測的列手動步驟。

| 對象 | 怎麼測 |
|---|---|
| 機器判斷 (os-release / device-tree / nv_tegra_release 解析、glibc 版本比較) | Dart 單元測試,用各系統的真實檔案內容當 fixture |
| 精靈的步驟狀態 (哪些可略過、修復模式只列問題、kiosk 模式不自動跳精靈) | Dart 單元測試 (狀態機) |
| 下載 + SHA-256 + 解壓到暫存再改名 | 沿用 `update_test.dart` 的 MockClient + 真 tar 寫法 |
| helper 子命令 (拒絕未知命令、`kiosk-enable` 核對 `PKEXEC_UID`) | `deploy/tests` 的 Python unittest,或 bash 測試,不實際改系統 |
| `.deb` 能裝、postinst 不靠桌面 session 也能完成 | CI:在 `debian:trixie` 與 `ubuntu:24.04` 容器 (arm64 / amd64 runner) 裡 `apt install ./spoonfull_*.deb`,檢查檔案、權限、`/opt/spoonfull` 內容、log |
| 精靈畫面 | widget 測試 (假的 helper / 假的偵測結果) |

**手動驗證** (每種機器各一次):瀏覽器下載 → 點兩下 → 輸入密碼 → 自動開啟 → 精靈 1–5 全走一次 → 重開機 (正式機台模式);再點一次 `.deb` 確認進入檢查 / 修復模式且沒洗掉設定;從 `spoonfull.py` 舊安裝升級一台。

---

## 9. 之後的 Windows / Mac 不要被堵死

- 精靈的步驟、文字、狀態機寫成平台無關;「需要 root 的動作」「偵測機器」「相機元件路徑」放在平台介面後面,Linux 是第一個實作。
- 相機元件「自帶 Python + PyPI wheel」的做法在 Windows (pyrealsense2 有 win_amd64 wheel) 可沿用;Mac 的 RealSense 支援要另外查證,不在這份設計內。

---

## 10. 實作順序建議 (給寫計畫的人參考)

1. 相機元件正式進 CI 並發佈 (§7),App 會找 `/opt/spoonfull/camera` 的 Python (§6.3),`spoonfull.py` 的「相機」選單加「下載相機元件」(下載、比對 SHA-256、解到 `/opt/spoonfull/camera`) [設計決定:精靈要到第 3 步才有,先讓舊方式裝的機台與現場測 D435f 能用]。→ 這一步可以單獨交付:舊機台不用再編 librealsense。
2. `.deb` 打包 + postinst + helper + polkit (§5),CI 容器測試。
3. 精靈 1、2、5 步 + 檢查 / 修復模式。
4. 精靈 3、4 步。
5. Release 說明、README / DEPLOY_NOTES 改成以 `.deb` 為主;`spoonfull.py` 標為進階工具。

---

## 11. 風險與還沒驗證的事

| 風險 | 影響 | 處理 |
|---|---|---|
| Pi OS Trixie、Jetson、GNOME 版 Ubuntu 點兩下 `.deb` 的行為未驗證 (GNOME 的 App Center 過去曾不支援本機 `.deb`) | 核心前提:點兩下可能打不開 | 實作前先在三種機器跑實驗 1;若某平台不行,替代方案 (例如提供一個「開啟方式」的圖文說明,或另一種包裝) 回到使用者決定 |
| postinst 帶語系後自動開 App 是否成功 | 安裝完沒自動開,要使用者自己點圖示 | 實驗 1 的 0.0.3 驗證;不行也只是少一個便利,不擋流程 |
| 接上 D435f 的真實偵測 / 拍照未在相機元件上驗證 | 相機步驟的核心 | 實作第 1 步前先接相機測實驗 2 |
| `polkit` 免密碼 (`allow_active`) 在各桌面的行為 | helper 呼叫失敗 | 實作時三種機器各測一次;不行就退回會跳密碼視窗 (`auth_admin_keep`) |
| 相機元件大小 (378–516 MB 解開後) | Pi 的 SD 卡空間、下載時間 | §7 縮小;精靈第 1 步檢查空間 |

---

## 12. 留給實作者決定的

- 精靈的版面與用字 (沿用 App 現有風格、5 種語言)。
- `.deb` 的打包工具 (`dpkg-deb` 手刻或其他),只要符合 §5 的內容與 CI 測試。
- `Depends:` 的確切套件名稱 (在三種系統上查證)。
- 相機元件縮小的方式。
- helper 用 bash 或 Python 寫 (要有測試、不吃任意字串)。

---

## 13. 之後再做:秤 (有磅秤之後)

目前沒有磅秤,這一版精靈不含秤 [使用者決定]。加回來時放在「相機」與「正式機台?」之間,做法已經決定如下:

- 自動掃描 `/dev/ttyACM*`、`/dev/ttyUSB*` (ESP32 USB 秤) 與 `/dev/hidraw*` (USB HID 秤),逐一嘗試讀取;讀到數字就寫入 App 的硬體設定 (現有 `HardwareConfig` / `ScaleKind`)。
- 顯示即時讀數,請使用者放上 / 拿起東西確認數字有變。
- 找不到 → 說明可能原因;可略過。
- **秤校正 [使用者決定:精靈裡直接做]**。背景:ESP32 秤只送原始值 `RAW,<counts>`;沒做「秤校正」時,App 現在會把原始值直接當公克上傳 (只有「歸零」會擋)。「空秤校正」是相機 / ArUco 的,不會換算重量。
  - 讀到數字後,接到現有的秤校正畫面 ([scale_calibration_screen.dart](../../../lib/ui/screens/scale_calibration_screen.dart):歸零 → 多個砝碼 → 最小平方法 → 重複性),重用,不重寫。精靈開始前 (第 1 步之前的說明頁) 就要告訴使用者「需要準備砝碼」,並列出需要哪些重量。
  - 那個畫面原本標示「研究人員操作」,用字偏專業;實作者可以為精靈改寫說明文字 (白話、步驟圖),但校正的計算與判定標準不改。
  - 沒有砝碼可以**略過**。略過或校正沒通過時:App 顯示「秤未校正」,**而且不上傳重量** (照片照常上傳,重量欄位不送),直到完成秤校正 [使用者決定,選項內容]。這會改到現在的上傳行為:未校正時不再把原始值當公克送出。
  - 校正完成後才算第 4 步打勾。
- 測試:秤自動偵測 (逐一嘗試、讀到數字才算) 用假的 reader 寫單元測試;「未校正不上傳重量」要有正常與錯誤路徑的測試。
