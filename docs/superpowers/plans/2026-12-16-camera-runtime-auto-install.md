# 相機元件自動安裝 (第 1 塊) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every time the App starts on Linux, it checks the RealSense camera runtime (portable Python + pyrealsense2) and installs it automatically with a full-screen progress screen when it is missing. The runtime is published by CI as an immutable release `camera-runtime-v<N>`.

**Architecture:** CI assembles the runtime per arch and publishes it once per version `N`. In the App, the pure decision logic lives in `camera_runtime_plan.dart`. `CameraRuntimeService` does all file, network and process work: evaluate, install and background install. `CameraRuntimeSetup` is a ChangeNotifier that runs the startup state machine, including the retry policy and camera detection. `CameraRuntimeGate` is a thin full-screen widget in front of `WelcomeScreen`. `RealSenseCameraService` picks the runtime's Python with `-s -E`.

**Tech Stack:** Flutter 3.47.6 / Dart, `http` + `MockClient`, `crypto`, `fake_async` (already a dev dependency), system `tar` / `getconf` / `df`, GitHub Actions, python-build-standalone.

**Spec:** [docs/superpowers/specs/2026-12-14-one-click-install-design.md](../specs/2026-12-14-one-click-install-design.md), §7 and §10 item 1. Read §7 before starting any task.

## Global Constraints

- Runtime version `N = 1`, stored in `deploy/camera-runtime/VERSION` and `AppConstants.cameraRuntimeVersion`. The two must always be equal.
- Pinned contents:
  - CPython 3.12.16 from python-build-standalone `20261211`.
    - aarch64 sha256 `8a128b065cf47c8bc1a1d2174b590e5a0243f0d9fb70387b006d78129f4934a1`
    - x86_64 sha256 `cd959f38722c05b785b263c2514ef9fae32ee0f216de415986e673d6af73dda7`
  - Packages: `pyrealsense2==2.59.2.11152`, `numpy==2.5.5`, `opencv-python==4.14.0.94`, installed with `--only-binary=:all:`.
- Release tag `camera-runtime-v<N>`. Assets:
  - `spoonfull-camera-linux-arm64.tar.gz`
  - `spoonfull-camera-linux-x64.tar.gz`
  - `camera-runtime.json` with fields `version` and `assets.<platform>.{file, sha256, size, installed_size}`. Platform keys are `linux-arm64` and `linux-x64`, the same as `UpdateService.detectPlatform()`.
  - The release is a pre-release, `--latest=false`, and is never overwritten once it exists.
- Tarball layout: a single top-level directory `camera-runtime/` that contains `python/`, `camera-version` (text `N`) and `VERSIONS.txt`. No bridge scripts and no udev rules.
- On the device, install into `<getApplicationSupportDirectory()>/camera-runtime/`. Use `camera-runtime.partial/` for staging and `camera-runtime.old/` during the swap.
- Python with the runtime: `<runtime>/python/bin/python3 -s -E`. Resolution order: `SPOONFULL_PYTHON`, then the runtime python, then `python3`.
- Minimum glibc 2.38.
- Every network or process call has a timeout. Never write an empty `catch`; log and rethrow or classify instead.
- New UI strings use `tr('中文')`. Then run `python3 tools/l10n.py extract`, fill `l10n/{en,id,fil,vi,th}.json`, and run `python3 tools/l10n.py build` and `python3 tools/l10n.py check`.
- No new dependencies.
- Work on branch `feature/camera-runtime`, created from `docs/one-click-install-design`. Commit after every task.
- Merging to main updates the whole fleet. Do not merge before the device test in Task 7.
- Pause points from the user's CLAUDE.md:
  - Pure logic is test-first. Show the failing tests to the user before implementing Tasks 2, 3 and 5.
  - Ask before `git push`, opening a PR, `workflow_dispatch`, and the `build.yml` change. The user approved the design; confirm again when the diff is ready.

## Review Focus

1. **Power loss during the swap.** `camera-runtime/` is missing but `camera-runtime.old/` exists. The next start must restore it, not reinstall from scratch with no camera. The test is in Task 3.
2. **Wi-Fi drops mid-download, so no bytes arrive.** The download must fail as `network` after the stall timeout instead of hanging forever. The test is in Task 3.
3. **A captive portal or proxy returns an HTML page with status 200 for `camera-runtime.json`.** Classify it as `network` (waiting for network, auto retry), not as a crash or an "安裝失敗" screen. The test is in Task 3.
4. **A kiosk boots before Wi-Fi is up.** The first attempt fails with `network`. When the network comes back, the install continues without a tap. The test is in Task 5.
5. **The user taps 「先進入 App」 while a download is in flight, and the download later finishes or fails.** The gate must stay dismissed and must not pop back up. The test is in Task 5.

---

### Task 1: Camera runtime in CI

**Files:**
- Create: `deploy/camera-runtime/VERSION` (content `1\n`)
- Create: `deploy/camera-runtime/assemble.sh`
- Create: `deploy/camera-runtime/smoke_test.sh`
- Create: `deploy/camera-runtime/README.md` (short: what it is, how to bump `N`, and a warning that a release made from a branch is never replaced)
- Modify: `.github/workflows/build.yml` (new jobs `camera-runtime` and `camera-runtime-publish`; `release.needs`)
- Modify: `lib/config/app_constants.dart` (add `static const int cameraRuntimeVersion = 1;`)
- Test: `test/unit/camera_runtime_version_test.dart`

**Interfaces:**
- Produces:
  - `assemble.sh ARCH OUT_DIR`, where ARCH is `arm64` or `x64` and must match `uname -m`. It writes:
    - `OUT_DIR/camera-runtime/`
    - `OUT_DIR/spoonfull-camera-linux-$ARCH.tar.gz`
    - `OUT_DIR/asset-linux-$ARCH.json` = `{"file","sha256","size","installed_size"}`. `size` is the tarball byte count. `installed_size` is from `du -sb` of the directory.
  - `smoke_test.sh RUNTIME_DIR BRIDGE_PY` runs the four checks from `spike/realsense-arm64/smoke_test.sh`, but calls `"$RUNTIME_DIR/python/bin/python3" -s -E "$BRIDGE_PY"` directly. Check 2 keeps the `.so.debug` exclusion.

- [ ] **Step 1: Write the version test.** `camera runtime VERSION file matches AppConstants.cameraRuntimeVersion` reads `deploy/camera-runtime/VERSION`, trims it, parses it, and checks `expect(v, AppConstants.cameraRuntimeVersion)`.
- [ ] **Step 2:** Run `flutter test test/unit/camera_runtime_version_test.dart`. Expected: FAIL (the file and the constant are missing).
- [ ] **Step 3:** Add `VERSION` and the constant.
- [ ] **Step 4:** Rerun. Expected: PASS.
- [ ] **Step 5: Write `assemble.sh`** from `git show spike/realsense-arm64:spike/realsense-arm64/assemble.sh`:
  - Choose the Python URL and SHA by ARCH (values in Global Constraints).
  - Keep `set -euo pipefail`, `fetch` with SHA check, and `--only-binary=:all:`.
  - Drop the udev rules, the script copies and the `bin/` wrappers.
  - Write `camera-version` from `deploy/camera-runtime/VERSION`.
  - Run `tar -czf … -C OUT_DIR camera-runtime`.
- [ ] **Step 6: Run it locally (WSL is x86_64).**
  - Run: `bash deploy/camera-runtime/assemble.sh x64 /tmp/claude-1000/s/484599139438/scratchpad/crt && bash deploy/camera-runtime/smoke_test.sh /tmp/claude-1000/s/484599139438/scratchpad/crt/camera-runtime deploy/realsense_bridge.py`
  - Expected: `smoke test 全部通過`, and `asset-linux-x64.json` has a 64-hex sha and non-zero sizes.
- [ ] **Step 7: Add the `build.yml` jobs.**
  - `camera-runtime` job:
    - Matrix arm64 on `ubuntu-24.04-arm` and x64 on `ubuntu-24.04`. It runs on PRs too.
    - Install `libgl1 libglib2.0-0t64 libusb-1.0-0`.
    - Read `N`.
    - If `gh release view camera-runtime-v$N` succeeds:
      - Download that arch's tarball.
      - Untar it.
      - Run `smoke_test.sh` with this commit's `deploy/realsense_bridge.py`.
    - Otherwise:
      - Run `assemble.sh` and then `smoke_test.sh`.
      - Upload the tarball and `asset-*.json` as artifact `camera-runtime-$ARCH`.
  - `camera-runtime-publish` job:
    - `if: github.event_name != 'pull_request'`, `needs: camera-runtime`, `permissions: contents: write`.
    - If the tag exists, stop with success.
    - Otherwise:
      - Download the `camera-runtime-*` artifacts.
      - Merge them into `camera-runtime.json` with `jq`/python. Put `"version": N` at the top and the assets under `linux-arm64` and `linux-x64`.
      - Run `gh release create camera-runtime-v$N --prerelease --latest=false --target $GITHUB_SHA` with all three files.
  - Change `release.needs` to `[linux, windows, camera-runtime-publish]`.
  - Update the header comment: the runtime release, why it is immutable, and that dispatch on a branch also publishes.
- [ ] **Step 8:** Run `python3 -c "import yaml,sys; yaml.safe_load(open('.github/workflows/build.yml'))"`. Expected: no error. Then show the user the `build.yml` diff. It is a CI change, so ask before committing.
- [ ] **Step 9: Commit**: `CI: assemble and publish the camera runtime as camera-runtime-v<N>`

### Task 2: Pure decision logic (test first; show failing tests to the user)

**Files:**
- Create: `lib/services/camera_runtime/camera_runtime_plan.dart`
- Test: `test/unit/camera_runtime_plan_test.dart`

**Interfaces:**
- Produces:
  - `class GlibcVersion { const GlibcVersion(int major, int minor); bool atLeast(GlibcVersion other); }`
  - `const minGlibc = GlibcVersion(2, 38);`
  - `GlibcVersion? parseGlibcVersion(String getconfOutput)`
  - `int? parseDfAvailableBytes(String dfPkOutput)` returns the "Available" column of the 2nd line × 1024.
  - `class CameraRuntimeAsset { final String file, sha256; final int size, installedSize; }`
  - `class CameraRuntimeManifest { final int version; final Map<String, CameraRuntimeAsset> assets; factory CameraRuntimeManifest.parse(String body); }`. It throws `FormatException` on non-JSON, wrong types, a sha that is not 64 hex (it lowercases first), or a size ≤ 0.
  - `enum CameraRuntimeAction { skip, ready, installBlocking, installBackground, useSystemDriver, unsupported }`
  - `bool cameraRuntimeApplies({required String? platform, required CameraSource source, required Map<String, String> env})`
  - `CameraRuntimeAction decideCameraRuntime({required int? installedVersion, required int requiredVersion, required GlibcVersion? glibc, required bool systemDriverWorks})`
  - `class PythonCommand { const PythonCommand(this.executable, [this.args = const []]); final String executable; final List<String> args; }`

- [ ] **Step 1: Write the tests.**
  - `parseGlibcVersion`:
    - `'glibc 2.39\n'` → (2, 39)
    - `'glibc 2.36'` → (2, 36), and `atLeast(minGlibc)` is false
    - `'musl libc'`, `''` and `'glibc 2'` → null
  - `parseDfAvailableBytes`:
    - Input:
      ```
      Filesystem     1024-blocks      Used Available Capacity Mounted on
      /dev/mmcblk0p2    30298176  12345678  16000000      44% /
      ```
      Expected: `16000000 * 1024`.
    - The header line alone → null. A non-numeric Available value → null.
  - `CameraRuntimeManifest.parse`:
    - A valid two-platform body round-trips, and an uppercase sha is lowercased.
    - HTML text → FormatException.
    - Missing `assets` → FormatException.
    - Sha `'abc'` → FormatException.
    - `size: 0` → FormatException.
  - `cameraRuntimeApplies` is true only for (`linux-arm64` | `linux-x64`) with `realsense`, where `SPOONFULL_PYTHON` is absent or empty and `SPOONFULL_REALSENSE_MOCK` is not `'1'`. It is false for `windows-x64`, for `null`, for `picker`, with `SPOONFULL_PYTHON=/usr/bin/python3`, and with mock `1`.
  - `decideCameraRuntime`, one test per row:

    | installed | required | glibc | sys driver | → |
    |---|---|---|---|---|
    | 1 | 1 | 2.36 | false | ready |
    | null | 1 | 2.39 | false | installBlocking |
    | null | 1 | 2.39 | true | installBackground |
    | 0 | 1 | 2.39 | true | installBlocking |
    | null | 1 | 2.36 | true | useSystemDriver |
    | null | 1 | 2.36 | false | unsupported |
    | null | 1 | null | false | installBlocking |

- [ ] **Step 2:** Run `flutter test test/unit/camera_runtime_plan_test.dart`. Expected: FAIL (the library does not exist). **Show the user the test file and the failure, then continue.**
- [ ] **Step 3:** Implement. The order in `decideCameraRuntime`:
  1. installed == required → ready.
  2. glibc known and below 2.38 → sys ? useSystemDriver : unsupported.
  3. installed == null && sys → installBackground.
  4. Otherwise installBlocking.
- [ ] **Step 4:** Rerun. Expected: PASS.
- [ ] **Step 5: Commit**: `Camera runtime: pure decision logic (glibc, df, manifest, action)`

### Task 3: CameraRuntimeService (test first; show failing tests to the user)

**Files:**
- Create: `lib/services/camera_runtime/camera_runtime_service.dart`
- Modify: `lib/config/app_constants.dart`. Add these constants under a `// --- 相機元件` header:
  - `cameraRuntimeStallTimeout` = 60 s
  - `cameraRuntimeExtractTimeout` = 10 min
  - `cameraRuntimeSelfTestTimeout` = 60 s
  - `cameraRuntimeCommandTimeout` = 10 s
  - `cameraRuntimeDiskMarginBytes` = 50 × 1024 × 1024
- Modify: `lib/config/app_config.dart`. Add `cameraRuntimeBaseUrl = String.fromEnvironment('CAMERA_RUNTIME_BASE_URL', defaultValue: 'https://github.com/alianlbj23/spoonfull-flutter-app/releases/download/camera-runtime-v${AppConstants.cameraRuntimeVersion}/')`.
- Test: `test/unit/camera_runtime_service_test.dart`

**Interfaces:**
- Consumes: everything from Task 2, and `ProcessRunner` from `camera_service.dart`.
- Produces:
  - `enum CameraRuntimeFailure { network, checksum, diskSpace, other }`
  - `class CameraRuntimeException implements Exception { final CameraRuntimeFailure kind; final int? shortfallBytes; final String detail; }`
  - `enum CameraRuntimeStage { download, verify, extract, test }`
  - `class CameraRuntimeProgress { final CameraRuntimeStage stage; final int received; final int total; }`
  - `enum CameraRuntimeStateKind { notApplicable, checking, ready, systemDriver, notInstalled, installing, unsupported }`
  - `class CameraRuntimeState { final CameraRuntimeStateKind kind; final int? version; final double? fraction; }`
  - `abstract interface class CameraRuntimeInstaller` with:
    - `Future<CameraRuntimeAction> evaluate(CameraSource source)`
    - `Future<void> install({void Function(CameraRuntimeProgress)? onProgress})`
    - `void installInBackground(ConnectivityService connectivity)`
    - `bool takeUnsupportedNotice()`
  - `class CameraRuntimeService implements CameraRuntimeInstaller`:
    - Constructor: `({required Directory baseDir, required String? platform, required Map<String, String> environment, int requiredVersion = AppConstants.cameraRuntimeVersion, String baseUrl = AppConfig.cameraRuntimeBaseUrl, http.Client? client, ProcessRunner? run, Duration stallTimeout = AppConstants.cameraRuntimeStallTimeout})`
    - Members: `ValueNotifier<CameraRuntimeState> state`, `PythonCommand? get sessionPython`, `int? installedVersion()`, `Future<void> dispose()`.

Behaviour the implementer cannot infer from the signatures:
- **`sessionPython`**
  - It is a snapshot taken in the constructor: the runtime python exists → `PythonCommand(path, ['-s', '-E'])`, otherwise null.
  - `install()` updates it after a successful swap.
  - A background install does **not** update it (spec §7.4).
- **`evaluate`**
  1. Recover leftovers first. If `camera-runtime/` is missing and `.old/` exists, rename `.old` back. Then delete `.partial/` and any remaining `.old/`.
  2. Return `skip` when `!cameraRuntimeApplies` (use `environment` as env).
  3. Return `ready` without running any command when the installed version equals the required version.
  4. Otherwise run `getconf GNU_LIBC_VERSION` (failure → glibc null). Run `python3 -s -c "import pyrealsense2"` only when nothing is installed; exit 0 means it works, and an exception or timeout means false.
  5. Then call `decideCameraRuntime` and set `state`.
- **`install` steps**, all inside `.partial/`:
  1. Fetch the manifest with `AppConstants.requestTimeout`.
  2. Check that the manifest version equals the required version and that the platform asset exists. Otherwise fail with `other`.
  3. Run `df -Pk <baseDir>` and compute `shortfall = size + installedSize + margin − available`. If the shortfall is > 0, fail with `diskSpace(shortfallBytes)` and make no download request. If df fails, log it and continue.
  4. Stream the download to a file. Call `onProgress(download, received, size)` per chunk. Use `stream.timeout(stallTimeout)`.
  5. Compute the sha (`verify`).
  6. Run `tar -xzf` with the extract timeout (`extract`). Then require `camera-runtime/camera-version` == required and `python/bin/python3` to exist. Otherwise fail with `other`.
  7. Run `<py> -s -E -c "import pyrealsense2, numpy, cv2"` with the self-test timeout (`test`). A non-zero exit fails with `other`.
  8. Swap: existing → `.old`, then new → `camera-runtime`, then delete `.old`. If the second rename fails, rename `.old` back.
  9. On any failure, delete `.partial/` and leave an existing runtime untouched.
- **Failure classification**
  - `SocketException`, `HttpException`, `TimeoutException`, `http.ClientException` and a manifest `FormatException` → `network`. A non-200 status throws `HttpException`.
  - Sha mismatch → `checksum`.
  - Everything else → `other`.
- **Concurrency.** Concurrent `install()` calls share one in-flight Future, so there is only one download.
- **`installInBackground`**
  - Starts an install now and retries on every `onStatusChange` `true` event until it succeeds.
  - Logs failures.
  - `dispose()` cancels the subscription.
- **`takeUnsupportedNotice`** returns true and writes the marker `camera-runtime.unsupported-shown` the first time, then returns false.

- [ ] **Step 1: Write the tests.**
  - Fixtures:
    - Build a real `tar.gz` with `camera-runtime/python/bin/python3` (a `#!/bin/sh` stub, chmod 755) and `camera-runtime/camera-version` = `1`. Copy the `update_test.dart` `buildArchive` pattern.
    - A `MockClient` that serves the manifest and the asset.
    - A fake `ProcessRunner`:
      - `getconf` → `glibc 2.39`
      - `df` → the Task 2 sample
      - `tar` is delegated to the real `Process.run`
      - the import commands use a configurable exit code
      - It records every call.
  - Tests:
    - `install happy path`: the runtime has `camera-version` 1, `.partial` is gone, the stages arrive in the order download → verify → extract → test, the last download progress has `received == total == size`, and `sessionPython` is `(<base>/camera-runtime/python/bin/python3, ['-s', '-E'])`.
    - `socket error → network, existing runtime untouched`. Pre-create `camera-runtime/camera-version` = `0`, then assert it still reads `0`.
    - `manifest HTTP 404 → network`
    - `manifest is an HTML page → network` (Review Focus 3)
    - `checksum mismatch → checksum, no camera-runtime dir, no .partial`
    - `not enough space → diskSpace with shortfallBytes, asset never requested`
    - `self-test exit 1 → other, old runtime kept`
    - `archive camera-version 2 → other`
    - `manifest version 2 → other`
    - `stalled download → network`. The asset response stream never emits and `stallTimeout` is 50 ms (Review Focus 2).
    - `evaluate restores camera-runtime.old after interrupted swap` (Review Focus 1)
    - `evaluate ready does not run getconf or python`
    - `evaluate skip when SPOONFULL_PYTHON is set`
    - `evaluate without runtime and working system pyrealsense2 → installBackground`
    - `two concurrent installs download once`
    - `background install does not change sessionPython`, after which `state.kind == ready`
    - `background install retries when connectivity comes back`. Use `FakeConnectivityService`: the first asset request throws, the second succeeds.
    - `takeUnsupportedNotice true then false`
- [ ] **Step 2:** Run `flutter test test/unit/camera_runtime_service_test.dart`. Expected: FAIL to compile. **Show the user, then continue.**
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun. Expected: all PASS. Also run `flutter test test/unit/update_test.dart` (shared helpers are untouched, but confirm).
- [ ] **Step 5: Commit**: `CameraRuntimeService: download, verify, install and recover the camera runtime`

### Task 4: Use the runtime Python and wire the service into the App

**Files:**
- Modify: `lib/services/hardware/camera_service.dart`:
  - In `RealSenseCameraService`, add constructor param `PythonCommand? runtimePython`.
  - Change the `python` getter to resolve in this order: override, then `SPOONFULL_PYTHON`, then `runtimePython.executable`, then `'python3'`.
  - Add `List<String> get pythonArgs`, which returns `runtimePython.args` only when the runtime python was chosen.
  - Prepend `pythonArgs` at the three call sites: `probe`, `capture`, and `RealSensePreview._launch`.
  - Add `CameraService.create(..., PythonCommand? runtimePython)`.
- Modify: `lib/services/hardware/hardware_service.dart`. Add constructor param `PythonCommand? Function()? cameraPython` and use it in `CameraService.create`.
- Modify: `lib/services/app_services.dart`. Add `CameraRuntimeService? cameraRuntime` to `create` and as a field. Pass `cameraPython: () => cameraRuntime?.sessionPython`. In `dispose`, call `await cameraRuntime?.dispose()`.
- Modify: `lib/main.dart`:
  - Build `CameraRuntimeService(baseDir: await getApplicationSupportDirectory(), platform: UpdateService.detectPlatform(), environment: Platform.environment)`.
  - If the directory lookup fails, log it and use null. The App then runs exactly as before.
  - Pass it to `AppServices.create`.
- Test: `test/unit/realsense_camera_test.dart` (add cases)

- [ ] **Step 1: Write the tests.** Use the existing recording-runner pattern in that file.
  - `runtime python is used with -s -E`: the runner sees executable `/rt/python/bin/python3` and args starting `['-s', '-E', <bridge>, '--probe']`.
  - `SPOONFULL_PYTHON wins over runtime and gets no -s -E`
  - `no runtime → python3 with unchanged args`
- [ ] **Step 2:** Run `flutter test test/unit/realsense_camera_test.dart`. Expected: the new tests FAIL.
- [ ] **Step 3:** Implement the changes listed above.
- [ ] **Step 4:** Run `flutter test` and `flutter analyze --no-fatal-infos`. Expected: all pass, no new warnings.
- [ ] **Step 5: Commit**: `Camera: prefer the installed camera runtime python (-s -E)`

### Task 5: Startup state machine `CameraRuntimeSetup` (test first; show failing tests to the user)

**Files:**
- Create: `lib/services/camera_runtime/camera_runtime_setup.dart`
- Create: `test/helpers/fake_camera_runtime.dart`. It holds a scriptable `FakeCameraRuntimeInstaller` with these fields:
  - `CameraRuntimeAction action`
  - `List<Object?> installResults` (null = success, otherwise a `CameraRuntimeException`, consumed in order)
  - an optional `Completer` gate per install
  - counters `installCalls` and `backgroundCalls`
  - `bool unsupportedNoticeAvailable`
- Modify: `lib/config/app_constants.dart`. Add:
  - `cameraRuntimeRetryInterval` = 30 s
  - `cameraRuntimeProbeInterval` = 2 s
  - `cameraRuntimeNotFoundHintAfter` = 30 s
  - `cameraRuntimeFoundContinueAfter` = 2 s
  - `cameraRuntimeMaxChecksumRetries` = 3
- Test: `test/unit/camera_runtime_setup_test.dart`

**Interfaces:**
- Consumes: `CameraRuntimeInstaller`, `CameraRuntimeProgress`, `CameraRuntimeException` and `CameraRuntimeFailure` (Task 3); `RealSenseInfo` and `AppException` with code `CAMERA_NOT_FOUND` (camera_service).
- Produces:
  - `enum CameraSetupPhase { checking, installing, waitingForNetwork, failed, detecting, cameraFound, unsupported, done }`
  - `class CameraRuntimeSetup extends ChangeNotifier`:
    - Constructor: `({required CameraRuntimeInstaller installer, required ConnectivityService connectivity, required CameraSource source, required Future<RealSenseInfo> Function() probe, Duration retryInterval, probeInterval, notFoundHintAfter, foundContinueAfter})`, with the defaults from AppConstants.
    - Getters: `phase`, `CameraRuntimeProgress? progress`, `CameraRuntimeFailure? lastFailure`, `int? shortfallBytes`, `bool showNotFoundHint`, `RealSenseInfo? camera`.
    - Methods: `Future<void> start()`, `Future<void> retry()`, `void skip()`, `void continueFromNotice()`.

Rules:
- **`start`** maps the evaluate result:
  - `skip`, `ready`, `useSystemDriver` → done.
  - `installBackground` → `installInBackground(connectivity)`, then done.
  - `unsupported` → unsupported if `takeUnsupportedNotice()`, else done.
  - `installBlocking` → install.
- **Install failures**
  - `network` → waitingForNetwork. Retry on the next online event or after `retryInterval`, whichever comes first.
  - `checksum` → retry immediately (phase installing, `lastFailure` = checksum) until `maxChecksumRetries` failures in a row, then failed.
  - `diskSpace` / `other` → failed, with no automatic retry.
- **Install success** → detecting.
  - Probe every `probeInterval`. Any exception counts as not found.
  - After `notFoundHintAfter`, set `showNotFoundHint`.
  - When the probe succeeds → cameraFound, then done after `foundContinueAfter`.
- **`skip()`** → done, cancels every timer and subscription, and ignores later install results.

- [ ] **Step 1: Write the tests** with `fakeAsync` and `FakeConnectivityService`:
  - `ready → done without install`
  - `installBackground → background started, done`
  - `unsupported shows notice once; continueFromNotice → done`, plus `second start with notice already shown → done`
  - `blocking install success → installing (progress forwarded) → detecting → cameraFound → done after 2 s`
  - `camera not found → hint after 30 s → found later → cameraFound`
  - `network failure → waitingForNetwork → online event → install again → detecting` (Review Focus 4)
  - `network failure retried after 30 s without connectivity event`
  - `checksum fails 3 times → failed; retry() → installing`
  - `diskSpace → failed with shortfallBytes, no further install after 60 s`
  - `skip while install in flight; install later completes → still done, no probe` (Review Focus 5)
  - `skip while waitingForNetwork → no more installs after online event`
- [ ] **Step 2:** Run `flutter test test/unit/camera_runtime_setup_test.dart`. Expected: FAIL to compile. **Show the user, then continue.**
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun. Expected: PASS.
- [ ] **Step 5: Commit**: `CameraRuntimeSetup: startup install flow with retries and camera detection`

### Task 6: Full-screen gate, system status row, translations

**Files:**
- Create: `lib/ui/screens/camera_runtime_gate.dart`:
  - `CameraRuntimeGate({required CameraRuntimeSetup Function() createSetup, required Widget child})`. It creates the setup once in `initState`, calls `start()`, and disposes it.
  - Shows `child` when phase is `done`.
  - Pure `String cameraRuntimeStatusText(CameraRuntimeState s)` for the dialog.
- Modify: `lib/app.dart`:
  - Set `home:` to `WelcomeScreen` when `services.cameraRuntime == null`.
  - Otherwise use `CameraRuntimeGate`. Its probe is `RealSenseCameraService(services.storage.hardwareConfig.camera, runtimePython: runtime.sessionPython).probe()`, built inside the closure so it picks up the python after install.
- Modify: `lib/ui/screens/server_settings_screen.dart`. In `SystemStatusDialog`, add a row `相機元件` under 版本, listening to `cameraRuntime.state`. Hide it for `notApplicable` and when `cameraRuntime` is null.
- Modify: `l10n/*.json` and `lib/l10n/translations.g.dart` (generated).
- Test: `test/widget/camera_runtime_gate_test.dart`

Copy (the spec fixes the meaning; keep these exact Chinese keys):

| phase / state | text |
|---|---|
| checking | `檢查相機元件…` |
| installing | title `正在安裝相機元件`; `第一次使用需要下載相機程式,大約 {mb} MB,請保持網路連線` (without size before the total is known: `第一次使用需要下載相機程式,請保持網路連線`); stage `下載中` / `檢查檔案` / `解開檔案` / `測試相機程式`; `{done} / {total} MB`; when `lastFailure == checksum`: `下載的檔案不完整,重新下載中` |
| waitingForNetwork | `等待網路連線…`, `網路恢復後會自動繼續` |
| failed | checksum `下載的檔案一直不完整,請按「重試」`; diskSpace `儲存空間不足,還需要約 {mb} MB`; other `相機元件安裝失敗`, `詳細原因已記錄在 log`; button `重試` |
| detecting | `請把相機插到藍色的 USB 孔`, `插上後會自動偵測`; hint `還是偵測不到?請確認相機線有插緊,或換一條線、換一個藍色 USB 孔;都試過了仍不行,可能是這台機器缺少相機權限設定,請聯絡管理員` |
| cameraFound | `✅ 相機正常` + `camera.summary` |
| unsupported | `這版系統不支援自動安裝相機元件`, `App 的其他功能可以照常使用`, button `進入 App` |
| skip button (installing, waitingForNetwork, failed, detecting) | `先進入 App (相機暫時不能用)` |
| status row | label `相機元件`; `v{version}`, `未安裝`, `安裝中 {percent}%`, `不支援這版系統`, `使用系統的驅動`, `檢查中…` |

MB = bytes / 1 000 000, rounded up. Keys: `camera-runtime-gate`, `camera-runtime-skip`, `camera-runtime-retry`, `camera-runtime-continue`, `camera-runtime-message`.

- [ ] **Step 1: Write widget tests** using `FakeCameraRuntimeInstaller`:
  - `ready shows child immediately`
  - `installing shows title and MB progress`
  - `waiting for network text`
  - `diskSpace shows shortfall MB and retry button`
  - `skip button shows child`
  - `unsupported → 進入 App → child`
  - `cameraFound shows summary`
  - `cameraRuntimeStatusText` for each kind
- [ ] **Step 2:** Run `flutter test test/widget/camera_runtime_gate_test.dart`. Expected: FAIL.
- [ ] **Step 3:** Implement the gate, the `app.dart` change and the dialog row. Use the existing `AppText` / `AppColors` / `buttons.dart` style, as in `startup_failed_screen.dart`.
- [ ] **Step 4:** Run `python3 tools/l10n.py extract`, fill the new keys in all 5 languages, then `python3 tools/l10n.py build && python3 tools/l10n.py check`. Expected: check exits 0.
- [ ] **Step 5:** Run `flutter test && flutter analyze --no-fatal-infos`. Expected: all pass.
- [ ] **Step 6: Commit**: `Camera runtime gate: full-screen install on start, status row, translations`

### Task 7: Verify, publish v1 from the branch, device test

- [ ] **Step 1:** Run `flutter test`, `flutter analyze --no-fatal-infos` and `python3 tools/l10n.py check`, plus the Task 1 Step 6 local assemble+smoke. Record the output for the report.
- [ ] **Step 2:** Self-review the branch diff with the `code-reviewer` agent and fix the real findings.
- [ ] **Step 3:** Update `PROGRESS.md` with what was done, what is untested, and the device checklist. Commit.
- [ ] **Step 4: Ask the user** before pushing `feature/camera-runtime`, opening a PR (not merged), and running `gh workflow run build.yml --ref feature/camera-runtime`. That run publishes `camera-runtime-v1` and builds the linux artifacts.
- [ ] **Step 5:** Read the run's logs yourself (`gh run view --log-failed`). Confirm that the `camera-runtime-v1` release has all three files and that the sha values in `camera-runtime.json` match the uploaded files.
- [ ] **Step 6: Hand the device checklist to the user** (spec §8, block 1) for Pi 5 or Jetson with a D435f:
  1. Install the artifact App.
  2. Delete `~/.local/share/<app id>/camera-runtime`, then start. Expect the progress screen, then the camera prompt, then ✅, and a capture works.
  3. Unplug the network before starting. Expect 「等待網路連線…」 and automatic continue after reconnecting.
  4. Tap 「先進入 App」 mid-download. Expect the App to open and the install to happen again at the next start.
  5. On a machine with a `spoonfull.py`-built driver, expect no screen and the background install. The next start uses the runtime.

  **Do not merge until the user reports it passed.**
