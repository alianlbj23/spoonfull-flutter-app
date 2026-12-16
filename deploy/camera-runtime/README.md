# 相機元件 (camera runtime)

App 每次啟動會檢查這台機器有沒有相機元件,沒有就自動下載安裝 (設計文件 `docs/superpowers/specs/2026-12-14-one-click-install-design.md` §7)。一般使用者不用手動做任何事。

內容:可攜式 CPython 3.12 (python-build-standalone) + `pyrealsense2` + `numpy` + `opencv-python`,全部固定版本。**不含** `realsense_bridge.py` (跟著 App 自動更新) 與 udev 規則。

| 檔案 | 用途 |
|---|---|
| `VERSION` | 相機元件版本 N。要和 `AppConstants.cameraRuntimeVersion` 一樣 (`test/unit/camera_runtime_version_test.dart` 會檢查) |
| `assemble.sh <arm64\|x64> OUT_DIR` | 組裝 (要在同架構的 Linux 上跑),產出壓縮檔與 `asset-linux-<arch>.json` |
| `smoke_test.sh RUNTIME_DIR BRIDGE_PY` | 不接相機的檢查:載入套件、動態連結、bridge `--mock` |

## 發佈

`.github/workflows/build.yml` 的 `camera-runtime` / `camera-runtime-publish` job:

- Release `camera-runtime-v<N>` 還沒有 → 組裝、smoke test,在 main 或手動執行 (workflow_dispatch) 時發佈:兩個壓縮檔 + `camera-runtime.json` (各平台的 `file`、`sha256`、`size`、`installed_size`)。
- 已經有 → 不重新組裝,只用這次的 bridge 對已發佈的那份跑 smoke test。

## 要改內容 (Python 或套件版本) 時

1. 改 `assemble.sh`。
2. `VERSION` 和 `AppConstants.cameraRuntimeVersion` 一起加 1。
3. 已發佈的 Release **不會被覆蓋**,從分支手動執行發佈的也一樣;所以只要內容改了就一定要加 N,不要重用舊的 N。
