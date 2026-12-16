# 一鍵安裝 (Linux) — 設計

日期:2026-12-14 (2026-12-16 改:相機元件改成每次啟動自動檢查與安裝,見 §7)　狀態:使用者已確認,實作第 1 塊 (§10)
相關:[PROGRESS.md](../../../PROGRESS.md)「進行中:一鍵安裝」(兩個實驗的結果)、[deploy/spoonfull.py](../../../deploy/spoonfull.py)(現在的安裝流程)

標記:**[使用者決定]** = 使用者在對話中明確決定的;**[設計決定]** = 寫文件的人 (Claude) 的判斷,使用者可推翻;沒標的是現況或推論。

---

## 1. 為什麼要做

現在 Release 只有 Flutter 編好的壓縮檔。要讓一台機台能用,得 clone 專案、開終端機跑 `python3 deploy/spoonfull.py`、在選單裡一步步裝套件、udev、kiosk;相機驅動在 Pi 5 上還要現場編 30–45 分鐘。使用者是**非本科系的人**,這條路他們走不完。

目標 [使用者決定]:從瀏覽器下載 GitHub 上**一個檔案,點兩下**,之後全部在畫面上完成,**包括 RealSense 相機驅動**;每一步自動偵測、自動設定,有防呆,出錯用白話說明下一步怎麼做。

**相機驅動不等精靈** [使用者決定 2026-12-16]:App **每次啟動**都檢查相機元件,沒有就自己下載安裝,全程在畫面上顯示,使用者不用按任何東西 (§7)。現場已經在用、靠自動更新拿到這一版的機台,也會這樣自己裝好,不用跑 `spoonfull.py`、也不用 `.deb`。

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
  → App 每次啟動:檢查相機元件,沒有就自動下載安裝 (全螢幕進度,見 §7)
  → App 第一次開啟進入「設定精靈」
       1 檢查這台機器
       2 接上相機 → 自動偵測 → 試拍一張
       3 這台是正式機台嗎?(是 → 開機自動全螢幕)
       4 完成 → 進入 App 原本的歡迎 / 配對流程
       (秤的步驟之後加在 2 和 3 之間,見 §13)
```

- 每一步都有「為什麼要做這一步」一句話、進度、成功打勾。
- 失敗時:白話原因 + 具體下一步 + 「重試」;非必要的步驟另有「先略過」。相機可以略過 (例如還沒到貨),之後從設定頁「重新執行設定精靈」補做。
- 精靈全程不需要輸入密碼 (見 §5 權限)。

### 已經裝過的機台 (再點一次 .deb,或從設定頁進入)
精靈變成「檢查 / 修復」:同樣跑 1–3 步的檢查,只列出有問題的項目並提供修復;**不重設**配對、校正、硬體設定、資料庫。舊的 `spoonfull.py` 方式裝好的機台也要能被認出來並接手 (見 §6.4)。

---

## 4. 交付物 (GitHub Release)

在現有 Release (`latest`) 上**新增**,現有檔案與 `version.json` 格式不改 (自動更新依賴它們):

| 檔案 | 給誰 | 內容 |
|---|---|---|
| `spoonfull-linux-arm64.deb` | 使用者下載 (Pi 5、Jetson) | 見 §5 |
| `spoonfull-linux-amd64.deb` | 使用者下載 (Ubuntu 桌機) | 見 §5 |
| `spoonfull-linux-*.tar.gz`、`windows`、`version.json` | 自動更新 | 不變 |

相機元件**不放在 `latest`**,另外放在**依版本命名、發佈後不再改**的 Release `camera-runtime-v<N>` (見 §7.6):`spoonfull-camera-linux-arm64.tar.gz`、`spoonfull-camera-linux-x64.tar.gz`、`camera-runtime.json`。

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
- kiosk 模式 (`SPOONFULL_KIOSK=1`) 啟動時若關鍵項目壞掉,不自己跳精靈 (避免擋住現場作業),改在畫面上提示「請到設定執行修復」[設計決定]。相機元件不見不算在內:那由每次啟動的自動安裝處理 (§7)。

### 6.2 步驟與防呆

**1. 檢查這台機器** (自動,約 5 秒)
| 檢查 | 失敗時 |
|---|---|
| 機器 / 系統在 §2 的表內 | 不支援 → 擋下,說明支援哪些;未驗證 → 警告但可繼續 |
| glibc ≥ 2.38 | 擋下相機步驟 (說明這版系統太舊,相機元件不能用),其他可繼續 |
| 網路連得到 GitHub | 提示檢查網路,提供重試 |
| 系統時間正確 (和 HTTP `Date` 標頭差 < 5 分鐘) | 時間錯會讓 HTTPS 失敗:呼叫 `repair-system` 開 NTP,等待後重試 |
| `/opt/spoonfull` 可寫入 (自動更新需要) | `repair-system` 修擁有者 |
| 可用空間 ≥ 1 GB | 擋下,說明需要多少 |
| `helper status` 的各項 | 有問題 → `repair-system` |

(相機元件的下載安裝不在精靈裡,每次啟動自動做,見 §7。)

**2. 相機**
- 提示「請把相機接到藍色的 USB 3 孔」,配圖。
- 每 2 秒偵測一次 (bridge `--probe`),偵測到就顯示型號、序號、韌體版本、USB 類型。
- 接在 USB 2 → 警告 (可以用但很慢,建議換孔)。偵測不到超過 30 秒 → 列出可能原因 (沒插好、線材、供電、USB 孔)。
- 偵測到後自動試拍一張並顯示,使用者按「看起來正常」打勾。
- 實作者可重用 App 現有的相機預覽 / bridge 呼叫,不重寫。

**3. 正式機台?**
- 「這台是放在現場使用的機台」→ `kiosk-enable`:之後開機自動全螢幕進 App。
- 「這台是測試 / 開發用」→ 不啟用,從圖示開啟。
- 說明自動登入需要在系統設定開啟;精靈偵測自動登入是否已開,沒開就顯示該系統的開啟方式 (圖文),**不替使用者改系統登入設定** [設計決定:改顯示管理員設定各系統做法不同、出錯會進不了桌面]。

**4. 完成** → 寫入「精靈已完成」,進入 App 原本的流程。

### 6.3 相機元件與 App 的銜接
見 §7.5。

### 6.4 已經用 `spoonfull.py` 裝好的機台
- 它們已有 `/opt/spoonfull`、kiosk 服務、`/etc/udev/rules.d/99-spoonfull-hardware.rules`、可能有自己編的 `/usr/local` librealsense。
- postinst 不覆蓋較新的 `/opt/spoonfull`;`/etc/udev/rules.d` 的舊規則保留 (同名時 `/etc` 優先,內容相同,無害)。
- 精靈的檢查模式要認得「kiosk 服務已 enable」「相機用系統 Python 也能用」這些既有狀態,不把它們當成錯誤。

---

## 7. 相機元件:每次啟動自動檢查與安裝 [使用者決定 2026-12-16]

「相機元件」= 可攜式 Python + `pyrealsense2` + `numpy` + `opencv-python`,讓 App 內附的 `realsense_bridge.py` 能跑。不需要 root,不編譯。

### 7.1 什麼時候檢查
- **每次 App 啟動**:`AppServices` 建好之後、進入歡迎畫面之前。kiosk 開機自動啟動也一樣。
- 只在需要時檢查,其他情況直接跳過、不出現任何畫面:
  - Linux arm64 / x64;
  - 相機來源是 RealSense (Linux 新機台的預設);
  - 沒有設 `SPOONFULL_PYTHON` (開發者自己指定的 Python 不動),也不是 `SPOONFULL_REALSENSE_MOCK=1`。
- 正常時 (已裝、版本對) 大約 1 秒內就進 App,使用者看不出來。

### 7.2 判斷 (純邏輯,單元測試)
輸入:已裝的相機元件版本 (`camera-version` 檔,沒有 = 未安裝)、App 需要的版本 `N`、glibc 版本 (`getconf GNU_LIBC_VERSION`)、「機器上原本的驅動能不能用」(系統 `python3 -s -c 'import pyrealsense2'` 成功,逾時 10 秒)。

| 狀況 | 結果 |
|---|---|
| 已裝版本 = N | **就緒**,直接用 |
| 沒裝或版本不同,glibc ≥ 2.38,原本的驅動**不能用** | **全螢幕安裝** (§7.3) |
| 沒裝,glibc ≥ 2.38,原本的驅動**能用** (`spoonfull.py` 自己編過的現場機台) | 先照用原本的驅動,**背景安裝**,下次啟動才換 (§7.4) [設計決定:不讓更新後的現場機台被幾分鐘的下載擋住] |
| glibc < 2.38 (Bookworm / JetPack 6) | 原本的驅動能用 → 照用,不顯示任何東西;不能用 → 顯示一次「這版系統不支援自動安裝相機元件」,按「進入 App」繼續,App 其他功能照常 |
| 舊版的相機元件還在、新版沒裝好 (例如使用者按了「先進入 App」) | 先用舊版,下次啟動再試 |

「原本的驅動能不能用」只在沒裝相機元件時才需要查 (已裝就不必花那 1 秒)。

### 7.3 全螢幕安裝畫面
- 標題「正在安裝相機元件」,一句話說明「第一次使用需要下載相機程式,大約 X MB,請保持網路連線」。
- 進度條 + 百分比 + 已下載 / 全部 MB;下面一行目前在做什麼:下載 → 檢查檔案 → 解開 → 測試。
- **不需要按任何按鈕**,裝好自動往下走。
- 底部一直有一個「先進入 App (相機暫時不能用)」按鈕 [使用者決定:機台不能被卡死]。按了就進 App,本次不再裝,下次啟動再試。
- 裝好後自動偵測相機 (bridge `--probe`,每 2 秒一次):
  - 偵測到 → 顯示「✅ 相機正常」+ 型號、序號、USB 類型 (USB 2 加上「請改接 USB 3 孔」),2 秒後自動進 App。
  - 偵測不到 → 「請把相機插到藍色的 USB 孔」,插上後自動偵測到就往下走;30 秒還沒偵測到,多列出可能原因 (沒插好、線材、USB 孔、權限設定);一樣有「先進入 App」。
  - 這個「插相機」提示只出現在剛裝好的那一次,之後的啟動不會因為相機沒插而擋住。
- 失敗時 (白話原因 + 自動重試,一直保留「先進入 App」):

| 失敗 | 畫面 | 重試 |
|---|---|---|
| 沒網路 / 連不到 GitHub / 逾時 | 「等待網路連線…」 | 網路恢復時自動重試,另外每 30 秒試一次 |
| 檔案驗證失敗 (SHA-256 不符) | 「下載的檔案不完整,重新下載中」 | 自動重試,連續 3 次失敗後改成等使用者按「重試」 |
| 空間不足 | 「儲存空間不足,還需要約 X MB」 | 顯示「重試」按鈕 (自動重試沒有意義) |
| 解開或測試失敗、其他 | 「相機元件安裝失敗」+ 錯誤代碼,細節寫 log | 「重試」按鈕 |

### 7.4 背景安裝
- 和全螢幕安裝用同一套下載 / 驗證 / 解開 / 測試,只是不顯示畫面;失敗只記 log,下次啟動或網路恢復時再試。
- 裝好不會中途切換正在用的 Python,下次啟動才換 (避免拍照到一半換驅動)。
- 「系統狀態」對話框加一列「相機元件」:版本 / 未安裝 / 安裝中 (X%) / 不支援這版系統。

### 7.5 放在哪裡、App 怎麼用 [設計決定]
- 位置:App 的資料資料夾 (`getApplicationSupportDirectory()`,Linux 是 `~/.local/share/<app id>/`) 底下的 `camera-runtime/`。**不放** `/opt/spoonfull/camera`:
  - 一定可以寫入,不需要 root,`spoonfull.py`、`.deb`、開發用的 `flutter run` 都一樣;
  - 和 App 自動更新換檔案的 `/opt/spoonfull` 分開,兩邊不會互相影響;
  - kiosk 服務與桌面圖示是同一個使用者,看得到同一份。
- 安裝不留半套:先下載到 `camera-runtime.partial/`,驗證 SHA-256、解開、用解開的 Python 跑 bridge `--mock --probe` 確認 import 沒問題,通過後才把舊的 `camera-runtime/` 改名移開、新的改名進來,最後刪舊的。任何一步失敗就刪掉 partial,舊的照用。
- 下載前檢查空間:需要「壓縮檔大小 + 解開後大小」(兩者寫在 `camera-runtime.json`)。
- 不續傳,中斷就重新下載 [設計決定:檔案約 125 MB,續傳增加的複雜度不值得]。
- `CameraService` 找 Python 的順序:`SPOONFULL_PYTHON` → **相機元件的 Python (`camera-runtime/python/bin/python3`,存在時)** → 系統 `python3`。用相機元件的 Python 時加 `-s -E`,不讓機器上原本的 Python 套件混進來 [實驗 2:已驗證和系統的 pyrealsense2 2.56.3 互不干擾]。bridge 腳本仍用 App 內附的那份 (跟著 App 一起自動更新)。
- 權限 (udev):相機元件不需要 root,但讀 USB 相機需要 udev 規則。`spoonfull.py` 裝過的機台已經有;`.deb` 會帶 (§5)。兩者都沒有的機器,偵測不到相機時「可能原因」裡會說明,自動修復等 `.deb` 的 helper (第 2 塊) 做好才有。

### 7.6 發佈 (CI)
- 版本號 `N` 寫在 repo 的一個檔案 (例如 `deploy/camera-runtime/VERSION`),App 的常數要和它一樣;CI 的 check 會比對兩者,不一致就失敗。只有**改了相機元件內容** (Python 或套件版本) 才加 1。
- Release `camera-runtime-v<N>`:`spoonfull-camera-linux-arm64.tar.gz`、`spoonfull-camera-linux-x64.tar.gz`、`camera-runtime.json` (`version`,各平台的 `file`、`sha256`、`size` 壓縮檔位元組、`installed_size` 解開後位元組)。**發佈後不再改**:舊版 App 永遠指向自己那一版,App 被退回舊版也照樣能用。pre-release、不標 latest,不影響 App 的自動更新。
- App 下載網址:`https://github.com/<owner>/<repo>/releases/download/camera-runtime-v<N>/`,可用 `--dart-define` 改 (和 `UPDATE_BASE_URL` 同樣做法,測試用)。
- `build.yml` 加一個 job (arm64 在 `ubuntu-24.04-arm`,x64 在 `ubuntu-24.04`,因為 PyPI aarch64 wheel 需要 glibc 2.38):
  - `camera-runtime-v<N>` 已存在 → 不重新組裝;下載已發佈的那份,用**這次的** bridge 跑 smoke test (改到 bridge 的相依時才不會默默壞掉)。
  - 不存在 → 組裝 (沿用 `spike/realsense-arm64/assemble.sh` 的做法:固定版本、比對 SHA-256、只收 binary wheel) + smoke test;在 main 或手動執行 (workflow_dispatch) 時發佈。
  - 發佈 `latest` 的 `release` job 要等這個 job 成功:不會發生「App 已經推到現場,它要的相機元件還沒發佈」。
  - 手動執行也能發佈 [設計決定]:讓功能分支在合併前就能在實機上測完整流程。代價是:用分支發佈的版本之後不會被 main 覆蓋;分支上要改相機元件內容就把 `N` 加 1。
- 內容:Python + 套件 + `camera-version` + `VERSIONS.txt`;**不含** bridge / tool 腳本 (跟 App 走) 與 udev 規則 (跟 `.deb` 走)。
- 實驗結果:arm64 下載 125 MB、解開 378 MB;x64 解開 516 MB。**縮小** (例如改用 `opencv-python-headless`、刪 pip / 測試檔) 由實作者評估,前提是 App 用到的功能 (bridge 的 aruco、PNG 讀寫) 都還在;改了就是新的 `N`。

---

## 8. 測試

依專案規則:純邏輯用 TDD、硬體與 UI 把邏輯拆出來測,無法自動測的列手動步驟。

| 對象 | 怎麼測 |
|---|---|
| 機器判斷 (os-release / device-tree / nv_tegra_release 解析、glibc 版本比較) | Dart 單元測試,用各系統的真實檔案內容當 fixture |
| 精靈的步驟狀態 (哪些可略過、修復模式只列問題、kiosk 模式不自動跳精靈) | Dart 單元測試 (狀態機) |
| 相機元件的判斷 (§7.2 的表格每一列、glibc 版本解析、`camera-runtime.json` 解析與錯誤格式) | Dart 單元測試,先寫測試 |
| 相機元件下載 + SHA-256 + 空間不足 + 解壓到 partial 再改名 + 失敗時舊版不動 + 進度 | 沿用 `update_test.dart` 的 MockClient + 真 tar 寫法;正常與每一種失敗各一個測試 |
| 相機元件的 Python 選擇順序 | `camera_service` 單元測試 |
| 啟動時的安裝畫面 (進度、每種失敗的文字、「先進入 App」、偵測到 / 沒偵測到相機) | widget 測試 (假的安裝服務 / 假的 probe) |
| 相機元件 CI | 組裝後 smoke test;每次用這次的 bridge 測已發佈的那份 |
| helper 子命令 (拒絕未知命令、`kiosk-enable` 核對 `PKEXEC_UID`) | `deploy/tests` 的 Python unittest,或 bash 測試,不實際改系統 |
| `.deb` 能裝、postinst 不靠桌面 session 也能完成 | CI:在 `debian:trixie` 與 `ubuntu:24.04` 容器 (arm64 / amd64 runner) 裡 `apt install ./spoonfull_*.deb`,檢查檔案、權限、`/opt/spoonfull` 內容、log |
| 精靈畫面 | widget 測試 (假的 helper / 假的偵測結果) |

**手動驗證 (第 1 塊,合併前)**:在至少一台 Pi 5 或 Jetson 上接 D435f:刪掉相機元件 → 開 App → 自動安裝 → 偵測到相機 → 拍一張;拔網路時的「等待網路連線」;按「先進入 App」;有 `spoonfull.py` 自己編的驅動的機台走背景安裝。**合併到 main 會讓所有機台自動更新**,所以這一步沒過不合併。

**手動驗證 (整體)** (每種機器各一次):瀏覽器下載 → 點兩下 → 輸入密碼 → 自動開啟 → 精靈 1–4 全走一次 → 重開機 (正式機台模式);再點一次 `.deb` 確認進入檢查 / 修復模式且沒洗掉設定;從 `spoonfull.py` 舊安裝升級一台。

---

## 9. 之後的 Windows / Mac 不要被堵死

- 精靈的步驟、文字、狀態機寫成平台無關;「需要 root 的動作」「偵測機器」「相機元件路徑」放在平台介面後面,Linux 是第一個實作。
- 相機元件「自帶 Python + PyPI wheel」的做法在 Windows (pyrealsense2 有 win_amd64 wheel) 可沿用;Mac 的 RealSense 支援要另外查證,不在這份設計內。

---

## 10. 實作順序 [使用者決定 2026-12-16:先做相機元件自動安裝]

1. **第 1 塊:相機元件 + 每次啟動自動安裝** (§7)
   1. CI 組裝、smoke test、發佈 `camera-runtime-v1` (§7.6)。
   2. 純邏輯 (先寫測試):glibc 解析、`camera-runtime.json` 解析、§7.2 的判斷。
   3. 安裝服務:下載、驗證、空間檢查、解到 partial、自我測試、改名、進度、失敗分類。
   4. `CameraService` 的 Python 選擇 (§7.5)。
   5. 啟動時的安裝畫面 + 接進 App 啟動流程 + 5 種語言 + 系統狀態那一列。
   6. 實機驗證 (§8) 通過才合併。
   → 單獨交付:現場機台自動更新後就自己裝好相機驅動,不用再編 librealsense。
2. `.deb` 打包 + postinst + helper + polkit (§5),CI 容器測試。
3. 精靈 1、4 步 + 檢查 / 修復模式。
4. 精靈 2、3 步。
5. Release 說明、README / DEPLOY_NOTES 改成以 `.deb` 為主;`spoonfull.py` 標為進階工具。

---

## 11. 風險與還沒驗證的事

| 風險 | 影響 | 處理 |
|---|---|---|
| Pi OS Trixie、Jetson、GNOME 版 Ubuntu 點兩下 `.deb` 的行為未驗證 (GNOME 的 App Center 過去曾不支援本機 `.deb`) | 核心前提:點兩下可能打不開 | 實作前先在三種機器跑實驗 1;若某平台不行,替代方案 (例如提供一個「開啟方式」的圖文說明,或另一種包裝) 回到使用者決定 |
| postinst 帶語系後自動開 App 是否成功 | 安裝完沒自動開,要使用者自己點圖示 | 實驗 1 的 0.0.3 驗證;不行也只是少一個便利,不擋流程 |
| 接上 D435f 的真實偵測 / 拍照未在相機元件上驗證 | 相機元件的核心 | 第 1 塊合併前必須實機驗證 (§8) |
| 現場機台更新到第 1 塊後同時下載約 125 MB | 學校網路慢時背景下載很久 | 有原本驅動的機台走背景安裝、照常使用;沒有的機台本來就不能拍照 |
| 相機元件的 Python 在某台機器上跑不起來,但原本的驅動可以 | 換成相機元件後反而不能拍 | 安裝時先用解開的 Python 跑 `--mock --probe` 才切換;實機驗證包含一台有原本驅動的機台 |
| `polkit` 免密碼 (`allow_active`) 在各桌面的行為 | helper 呼叫失敗 | 實作時三種機器各測一次;不行就退回會跳密碼視窗 (`auth_admin_keep`) |
| 相機元件大小 (378–516 MB 解開後) | Pi 的 SD 卡空間、下載時間 | §7.6 縮小;下載前檢查空間 (§7.5) |

---

## 12. 留給實作者決定的

- 精靈與相機元件安裝畫面的版面與用字 (沿用 App 現有風格、5 種語言)。
- 相機元件版本檔與組裝腳本放在 repo 的哪裡、`camera-runtime.json` 的欄位細節。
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
  - 校正完成後秤這一步才算打勾。
- 測試:秤自動偵測 (逐一嘗試、讀到數字才算) 用假的 reader 寫單元測試;「未校正不上傳重量」要有正常與錯誤路徑的測試。
