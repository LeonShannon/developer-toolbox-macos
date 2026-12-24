# Developer Toolbox

[简体中文](README.md) | English

**Write code with Agents. Run on real devices with Developer Toolbox.**

A lightweight native Swift/AppKit macOS menu bar & desktop utility (~40 MB idle RAM vs 4–8 GB for Android Studio / DevEco Studio). After editing code with Cursor, Claude Code, or Codex, pick a connected device to build, install, and launch your app—copy structured build errors straight back to your coding agent, capture screenshots from the top bar, inspect live logs by package name, upload builds directly to Pgyer or symbols to Bugly, and safely reclaim build caches and AI workspace storage with a native concurrent Swift engine.

> [!NOTE]
> The app itself is lightweight, while project builds still rely on your local toolchains and SDKs (Gradle / JDK / Android SDK or DevEco Studio / Hvigor).

![Developer Toolbox English UI demo featuring Light/Dark radial theme switch animation, Build & Run, Wireless Devices, Device Logs, and Cache Cleanup](docs/images/demo-en.gif)

*Animated preview of the public English UI (including Light/Dark theme transition); devices shown at the top are demo entries.*

---

## Features

- **Build & Run on Real Devices**
  - Trigger **Android (APK)** and **HarmonyOS (HAP / Release APP)** Debug / Release builds, or use the top **Run on Device** bar (with adaptive radio/dropdown device switching) to build, install, and launch in one click (`⇧⌘R`), or capture a **device screenshot** straight from the top bar (`⇧⌘S`, copied to clipboard with an option to save the latest capture to Desktop).
  - **Targeted ABI & Parallel Incremental Builds**: Automatically detects the target Android device ABI for faster Debug installs (with Gradle parallel & build cache enabled); HarmonyOS Release device installs use debug-signed `.hap` while standalone Release builds produce signed `.app` bundles.
  - **7-Day Build Metrics & One-Click AI Tuning Report**: Persists per-phase build timings (compile / install / launch) and injected ABI for the last 7 days with summary stats (average / P50 median / fastest / slowest) and exports a Markdown AI performance tuning report in one click.
  - **Zero-Config Project Detection & Multi-Project Switching**: Click **Add Project…** to pick any Android (`gradlew` / `applicationId`) or HarmonyOS (`build-profile.json5` / `bundleName` / `mainElement`) repository—no manual plist editing required—and switch between multiple projects inline.
  - **Post-Build Idle Daemon Reaper**: Keeps Gradle / Hvigor daemons warm during frequent Debug iterations and automatically stops them when idle (15 min default, configurable in Settings), reclaims Release builds after 3 min, and trims oversized build logs while idle.
  - Build packages standalone, reveal generated artifacts in Finder, upload directly to Pgyer from the output bar, or open Debug / Release / Mapping / Channel output folders (with optional Android channel repackaging).
  - Supports macOS menu bar access with **Menu Bar Customization & Live Preview**, **Appearance Mode switching (System / Light / Dark with radial circular reveal animation)**, **window background opacity**, double-click titlebar zoom/restore, accessibility adaptations, **Launch at Login**, **English / Chinese UI**, optional HarmonyOS / Bugly module toggles, and common macOS shortcuts (`⌘1`–`⌘7` & `⇧⌘[`/`⇧⌘]` switch pages, `⇧⌘R` install & launch, `⇧⌘S` screenshot, `⌘.` stop task, `⌘K` clear output/logs, `⌘O` add project, `⇧⌘D` toggle Light/Dark, `⌥⌘S` toggle sidebar, `⌘R` refresh devices, `⌃⌘F` full screen, `⌘0` reset window size), with automatic subprocess tree cleanup on quit.
- **Upload & Release (Pgyer & Bugly)**
  - **Direct Pgyer Package Upload**: Drop or select `.apk`, `.hap`, or `.ipa` files (or load the latest build artifact in one click). Automatically selects a reachable API host with failover, performs 3-step direct COS upload, polls build processing, and lets you copy or open the install short link; includes a one-click button to open the latest Pgyer page for the active Android project. API Key is verified and stored securely in macOS Keychain.
  - **Bugly Symbol Upload**: Upload Bugly mapping files by app version (using the default Release directory or a selected file/folder), with a quick **Upload History** browser link; reads the App Key securely from macOS Keychain.
- **Build Output & Copy Errors for AI**
  - The bottom **Build Output / Execution Output** panel automatically fills remaining vertical space, supporting batched streaming rendering, task cancellation, full-output copy (with non-blocking toast feedback), and clear.
  - Automatically highlights error lines on failure, jumps to the first error, and offers one-click **Copy for AI** (bundling task metadata, exit code, error summary, and trailing output context).
- **Device Logs & Wireless Devices**
  - **Device Logs**: Stream live `logcat` and `hilog` starting from the device's current timestamp (skipping stale buffered logs). Includes a quick **My App** toggle, `All / D+ / I+ / W+ / E+` segmented level picker, extended filter syntax (`package:mine`, comma-separated `tag:` and `=exact` match, `-tag:` / `-word` exclusions, short `level:` aliases), **right-click single-line filtering** (filter/exclude tag, copy all errors for AI), **pause display while buffering in background** (`⇧⌘P`), **troubleshooting marker lines** (`⌥⌘M`, always visible across filters), smart scroll-to-bottom with unread counter, next-error jump, `⌘L` focus filter, `⌘F` in-log search, and log export.
  - **Wireless Devices**: Scan LAN Android devices via mDNS, pair/connect wirelessly, and manage HarmonyOS `hdc` wireless debugging (one-click USB-to-Wi-Fi switch, multi-source IP filtering & subnet alignment, TCP probing & offline auto-reconnect, manual `IP:port` connect, history reconnect/disconnect, quick IP pre-fill for changing ports, and unauthorized device prompts).
- **Space & Cache Cleanup (with AI Workspace Cleanup)**
  - **Native Concurrent Swift Cleanup Engine**: Organizes cleanup tiers by build-speed impact (zero-impact daily safe items vs. isolated cold-build caches), covering historical build artifact inventory, project build directory cleanup (reverse Git ignore checks + live process detection), deep workspace cleanup (`清理项目空间.command` for telemetry queues, spec outputs, and old regression batches), and caches for Codex, OpenCode, Android compile error logs, HarmonyOS project caches, and Gradle global build cache.
  - **AI Workspace Cleanup**: Covers **AI CLI session history** (Claude Code / Codex / OpenCode with strict 24-hour active-session protection), **Agent Git Worktrees** (safety locks blocking dirty worktrees, running processes, and in-progress Git ops; moves to Trash then runs `git worktree prune`), **local LLM ledger & Ollama orphan blob reclamation** (Fail-Closed reference-counting audit plus read-only inventory for Ollama, Hugging Face, LM Studio, llama.cpp, Jan, and ComfyUI), and **read-only AI Skills health audit** (detecting broken symlinks and diverged duplicates), paired with local cleanup history and 2-week regrowth hints.
  - **Safety Guardrails**: Every cleanup previews reclaimable space first, requires **Slide-to-Confirm** in the app (or typing `CLEAN` in standalone CLI runs), re-verifies directory state, and moves eligible items to **Trash** (never `rm -rf`), never touching `.ssh`, Keychains, cloud sync folders, or credential files.
- **Wellness (Eye Rest · Stand Breaks · Hydration)**
  - Built-in **20-20-20 eye rest**, **sciatica-friendly stand break**, and **daily hydration** progress rings with rotation tips—all timers and stats stay strictly local on your Mac.
  - Features **build-time eye nudges** (gentle blink & look-away prompt on builds > 15s), **Smart Pause** (auto-resets when away and defers during Zoom, Tencent Meeting, or native fullscreen, with an Ignore DND option), and macOS system notifications (with quick action buttons and automatic top-right floating banner + sound fallback when denied or banner-less).

---

## More Screenshots

<details>
<summary>View Device Logs & Cache Cleanup screenshots (click to expand)</summary>

**Device Logs**

![Developer Toolbox Device Logs view showing device selector, filter bar, bookmarks, compact view toggle, and log viewer](docs/images/logs-en.png)

**Cache Cleanup**

![Developer Toolbox Cache Cleanup view showing Daily Cleanup Preview and individual cleanup actions for Codex, OpenCode, Android compile error logs, HarmonyOS project caches, and Gradle global build cache](docs/images/cache-cleanup-en.png)

</details>

---

## Requirements

- **OS**: macOS 13 or later
- **Build Tools**: Xcode Command Line Tools with Swift 5.9+ (`xcode-select --install`)
- **Platform Toolchains (as needed)**:
  - Android: JDK (defaults to Java 21, overridable via `JAVA_HOME`) and Android SDK (`~/Library/Android/sdk/platform-tools/adb`)
  - HarmonyOS: DevEco Studio (uses tools inside `/Applications/DevEco-Studio.app`) and corresponding SDKs

---

## Quick Start

### Option 1: One-Prompt Install via Your AI Agent (Fastest)

Paste this single sentence into **Claude Code, Codex, Cursor, or OpenCode**—it builds locally in ~10 seconds (no macOS Gatekeeper warning) and configures your current repo automatically:

```text
Clone https://github.com/LeonShannon/developer-toolbox-macos.git to ~/DeveloperToolbox, run ./build.sh to build and verify it, generate toolbox.local.plist for my current Android/HarmonyOS project, and open 开发工具箱.app.
```

### Build by Module (Ask Your Agent for a Custom Trimmed Build)

If you only need a subset of features, ask your coding agent to trim the sidebar, unused module references, and self-checks before running `./build.sh`. Available modules:

| Module | Scope | Primary Files |
| --- | --- | --- |
| `Build & Run` | Android / HarmonyOS builds, device install & launch, top-bar screenshot, 7-day build metrics | `Sources/Toolbox.swift`, `Sources/BuildHistoryStore.swift`, `Sources/BuildReaper.swift`, `Android Debug.command`, `鸿蒙 Debug.command` |
| `Upload & Release` | Direct Pgyer package upload + Bugly symbol upload | `Sources/PgyerUploader.swift`, `upload_symbol.command` |
| `Device Logs` | Live `logcat` / `hilog`, advanced filtering, right-click tag actions, markers & export | `Sources/LogController.swift` |
| `Wireless Devices` | Android mDNS / HarmonyOS `hdc` wireless scan, pairing & USB-to-Wi-Fi switch | `Sources/WirelessController.swift` |
| `Wellness` | 20-20-20 eye rest, stand breaks, hydration rings & Smart Pause | `Sources/HealthController.swift`, `Sources/HealthView.swift` |
| `Space & Cache Cleanup` | Artifact inventory, project/tool cache cleanup & AI workspace cleanup | `Sources/CleanupViewController.swift`, `Sources/CleanupEngine.swift`, `Sources/AICleanupEngine.swift` |

> `Settings` and core runtime files (`Models.swift`, `UI.swift`, `ProcessRunner.swift`, `L10n.swift`, `AppLog.swift`, `MenuBarSettings.swift`) are kept by default.

**General Module-Build Prompt (customize the module list and send to your Agent):**

```text
Clone https://github.com/LeonShannon/developer-toolbox-macos.git to ~/DeveloperToolbox, keep only the [Build & Run, Device Logs, Wireless Devices] modules (trim the remaining sidebar entries, unused module code/menu bar items, and update self-checks while keeping Settings), then run ./build.sh to build, verify, and open 开发工具箱.app.
```

**Popular Presets:**

- **Minimal Real-Device Debugging Edition (Build, Logs, Wireless & Top-Bar Screenshot only)**
  ```text
  Clone https://github.com/LeonShannon/developer-toolbox-macos.git to ~/DeveloperToolbox, trim it by module to keep only [Build & Run, Device Logs, Wireless Devices] plus top-bar Screenshot, remove Upload & Release, Wellness, and Space & Cache Cleanup, update self-checks, run ./build.sh, and open 开发工具箱.app.
  ```
- **Dev & Cleanup Edition (Without Wellness)**
  ```text
  Clone https://github.com/LeonShannon/developer-toolbox-macos.git to ~/DeveloperToolbox, remove the [Wellness] module and its menu bar countdown entry while keeping all build, upload, log, wireless, and cleanup features, then run ./build.sh to build, verify, and open 开发工具箱.app.
  ```
- **Space & AI Cleanup Only Edition**
  ```text
  Clone https://github.com/LeonShannon/developer-toolbox-macos.git to ~/DeveloperToolbox, trim it by module to keep only [Space & Cache Cleanup] (including AI Workspace Cleanup) and Settings, remove Build & Run, Upload & Release, Device Logs, Wireless Devices, and Wellness, then run ./build.sh to build, verify, and open 开发工具箱.app.
  ```

### Option 2: Download Prebuilt Release (30 Seconds)

1. Download the latest `DeveloperToolbox-*-macOS-universal.dmg` (or `.zip`) from the repository **Releases** page.
2. Drag the app into `/Applications` and launch it (all helper scripts are bundled inside `.app`).
3. Click **Add Project…** in **Build & Run** and choose your Android or HarmonyOS repository to auto-detect package IDs and build tasks.

> [!TIP]
> To try **Screenshot**, **Device Logs**, or **AI Workspace Cleanup** right away, no project setup is needed—just open the app.

### Option 3: Build from Source Manually

```sh
git clone https://github.com/LeonShannon/developer-toolbox-macos.git
cd developer-toolbox-macos
./build.sh
open 开发工具箱.app
```

`build.sh` bundles the helper scripts into the app, compiles `Sources/*.swift` with `-O -whole-module-optimization`, ad-hoc signs the app bundle, and runs a self-check. Run `./release.sh` to build a Universal Binary `.dmg` and `.zip`.

---

## Project Configuration

Use **Add Project…** in **Build & Run** for automatic detection, or copy the template to configure manually:

```sh
cp -n toolbox.example.plist toolbox.local.plist
open -e toolbox.local.plist
```

Save your changes and reopen the app to refresh actions. Use absolute paths or `~/` for project directories, and relative paths (from each project root) for artifact directories. Leave unused fields empty.

### Minimal Setup

- **Android**
  1. Set `AndroidProject` to the project root containing `gradlew` (e.g. `~/Projects/ExampleAndroid`).
  2. Set `AndroidPackage` to your application ID (e.g. `org.example.android`).
  3. Standard `:app` modules can start with the default `AndroidDebugTask` and `AndroidDebugMetadata` values in the template.
- **HarmonyOS**
  1. Set `HarmonyProject` to your DevEco Studio project root.
  2. Fill in `HarmonyPackage`, `HarmonyAbility`, and `HarmonyModule` (for example, `entry@default` when module is `entry` and target is `default`).
  3. Set `HarmonyDebugProduct` and `HarmonyDebugHap` to match the signed HAP generated by DevEco Studio.

Validate plist syntax after editing, then test a standalone build before running on a device:

```sh
plutil -lint toolbox.local.plist
```

<details>
<summary>Full Configuration Reference (click to expand)</summary>

| Key | Purpose |
| --- | --- |
| `AndroidProject`, `AndroidPackage` | Android project root and application ID (required for app launch, `package:mine` log filtering, and Pgyer latest-build lookup). |
| `AndroidDebugTask`, `AndroidReleaseTask`, `AndroidDebugMetadata`, `AndroidReleaseMetadata` | Gradle tasks and relative `output-metadata.json` paths (single-APK output currently supported). |
| `AndroidChannelTask`, `AndroidChannelDirectory`, `AndroidMappingDirectory` | Optional channel repackaging task, channel output directory, and mapping directory. |
| `PgyerAndroidAppURL` | Optional custom Pgyer app URL for the active Android project (if omitted, automatically queried via Pgyer API by package ID). |
| `HarmonyProject`, `HarmonyPackage`, `HarmonyAbility`, `HarmonyModule` | HarmonyOS project root, bundle name, launch ability, and Hvigor module. |
| `HarmonyDebugProduct`, `HarmonyReleaseProduct`, `HarmonyDebugHap`, `HarmonyReleaseHap`, `HarmonyReleaseApp` | Debug / Release product names, signed HAP relative paths, and standalone Release `.app` relative path. |
| `ExtraProject` | Optional third project path used only for history inventory and cleanup. |
| `AndroidCleanupDirectories`, `HarmonyCleanupDirectories`, `ExtraCleanupDirectories` | Rebuildable relative directories per project (empty by default). |
| `AndroidHistoryDirectories`, `HarmonyHistoryDirectories`, `ExtraHistoryDirectories` | Artifact directories to inspect in read-only history inventory. |

</details>

### Cleanup Guardrails

Project directory cleanup only moves a directory group to Trash when **all** of the following checks pass:

1. The project path is a valid Git worktree root.
2. Candidate files are ignored by `.gitignore` and untracked by Git.
3. The directory group matches the selected age filter (`All` / `> 7 days` / `> 21 days` unmodified, defaulting to `> 21 days`; skipped groups report their size and reason).
4. You review the preview, complete **Slide-to-Confirm** in the app (or type `CLEAN` in standalone CLI runs), and the directory state remains unchanged before moving.

---

## Upload & Release Setup (Pgyer & Bugly)

### Direct Pgyer Upload

Open **Upload & Release** in the app and click **Configure API Key…** on the Pgyer card. Paste the API Key from Pgyer (**Account Settings → API**); the app validates it before storing it securely in your macOS login Keychain (`developer-toolbox-macos.pgyer`)—no plaintext config file needed.

### Bugly Symbol Upload

```sh
cp -n bugly.example.sh bugly.local.sh
chmod 600 bugly.local.sh
```

Set the App ID, package name, and absolute path to the upload JAR in `bugly.local.sh`. Use `INPUT_MAPPING` for an optional default mapping path.

In macOS Keychain Access, create a password item in the login keychain. Set the item name to `developer-toolbox-macos.bugly`, the account to the same App ID, and the password to the Bugly App Key. When migrating, save the password before removing the `APP_KEY` line from `bugly.local.sh`. The upload script reads the key at runtime and passes it to the Bugly JAR as a command-line argument.

> [!TIP]
> `toolbox.local.plist`, `bugly.local.sh`, and compiled binaries are already listed in `.gitignore`.

---

## Repository Structure

```text
.
├── Sources/                     # Swift source files for UI, native cleanup/upload/log engines
├── 开发工具箱.app/               # macOS app bundle (compiled output from ./build.sh)
├── build.sh                     # Build (WMO), ad-hoc codesign, and self-check script
├── release.sh                   # Universal Binary (arm64 + x86_64) release packager
├── toolbox.example.plist        # Project config template (copy to toolbox.local.plist)
├── bugly.example.sh             # Bugly config template (copy to bugly.local.sh)
├── toolbox-config.sh            # Shared config loader for shell scripts
├── *.command                    # Underlying task scripts (including 清理项目空间.command)
└── docs/images/                 # Screenshots referenced by README
```

---

## Changelog

- **2026-12-24** · **End-to-End Performance Overhaul (Zero-Fork Darwin Inspector, Bulk Scans & WMO)**: Replaced high-frequency `pgrep` calls with a native Darwin `libproc`/`sysctl` process inspector; switched disk usage, AI session, and Ollama audits to `getattrlistbulk` single-pass scanning with multi-core fan-out; precompiled zero-allocation log matchers with batched attributed-text rendering; added zero-allocation IPv4 parsing, Swift `-whole-module-optimization`, and HarmonyOS `hdc tconn` already-connected handling.
- **2026-12-24** · **Direct Pgyer Package Upload & Bugly Upload History**: Upgraded **Symbol Upload** to **Upload & Release** with native 3-step COS upload for `.apk` / `.hap` / `.ipa`, host failover, Keychain API Key storage, post-build quick upload, and a **Latest Build** external link button for the active Android project; added a quick **Upload History** link to the Bugly card.
- **2026-12-24** · **AI Workspace Cleanup & Tiered Cleanup Engine Refactor**: Split **Space & Cache Cleanup** into dedicated engines and view controllers tiered by build impact; added native AI Workspace Cleanup (AI CLI sessions with 24h protection, safety-locked Agent Git Worktrees, local LLM ledger & Fail-Closed Ollama orphan blob reclamation, read-only AI Skills audit) with local cleanup history, regrowth hints, and unified `AppLog` diagnostics.
- **2026-12-21** · **Upgraded Device Logs & Wireless Self-Healing**: Added **My App** and level segmented quick filters, `-tag:` / `-word` exclusion and multi-tag syntax, right-click single-line tag filtering, pause-with-background-buffering (`⇧⌘P`), marker lines (`⌥⌘M`), smart scroll-to-bottom, and log export; enhanced wireless USB-to-Wi-Fi switching with multi-source IP filtering, subnet alignment, TCP probing, and offline auto-reconnect.
- **2026-12-21** · **Build Speedups, 7-Day Phased Metrics & AI Tuning Report**: Added targeted ABI injection, parallel incremental builds, and compile/install/launch timing breakdowns for Android & HarmonyOS, plus 7-day build history summaries and one-click AI tuning report export; added `清理项目空间.command`, moved device screenshots to the top bar (`⇧⌘S`), and migrated cleanup/inventory to a native concurrent Swift engine.

For the full history, see [CHANGELOG.en.md](CHANGELOG.en.md).

---

## Feedback & Issues

Issues are welcome via [GitHub Issues](https://github.com/LeonShannon/developer-toolbox-macos/issues). Please include your macOS version, the feature used, reproduction steps, and relevant output logs—making sure to redact secrets, local paths, device serials, and sensitive log lines before posting.

---

## License

[MIT](LICENSE)
