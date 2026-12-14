# 相機套件實驗 arm64 (拋棄式,不合併到 main)

目的:確認 GitHub 組好的相機套件 (不在機器上編 librealsense) 能在 Pi 5 / Jetson 上抓到 D435f、拍到照片。

需要較新的系統 (glibc 2.38 以上):Pi OS Trixie、JetPack 7、Ubuntu 24.04。PyPI 的 aarch64 pyrealsense2 不支援 Pi OS Bookworm / JetPack 6。

組成 (版本固定,見 `assemble.sh`):可攜式 Python 3.12.16 + pyrealsense2 2.59.2.11152 (PyPI 官方 aarch64 wheel)
+ numpy 2.5.5 + opencv-python 4.14.0.94 + `deploy/realsense_bridge.py`、`realsense_tool.py` + librealsense v2.59.2 udev 規則。

## 在 Pi 5 / Jetson 上測

1. 下載 Releases 的 pre-release `rs-test` → `spoonfull-realsense-linux-arm64.tar.gz`
2. 解開後執行選單:
   ```bash
   cd ~/Downloads && tar -xzf spoonfull-realsense-linux-arm64.tar.gz
   ./spoonfull-realsense/test-on-device.sh
   ```
3. 依序選:1 安裝 udev 規則 → (拔插相機) → 2 偵測 → 3 拍照 → 4 版本 → 5 用這包開 App 拍照 (可選)

## 回報

- 選單 2、3、4 的完整輸出
- 選單 5:App 的拍照畫面有沒有出現預覽、能不能拍
- 相機插在 USB 3 (藍色) 還是 USB 2

移除:刪掉 `spoonfull-realsense/` 資料夾即可 (udev 規則若要移除:`sudo rm /etc/udev/rules.d/99-realsense-libusb.rules`)。
