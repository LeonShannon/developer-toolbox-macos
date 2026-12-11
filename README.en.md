# Developer Toolbox

[简体中文](README.md) | English

**Write code with Agents. Run on real devices with Developer Toolbox.**

A lightweight native Swift/AppKit macOS menu bar & desktop utility (~40 MB idle RAM vs 4–8 GB for Android Studio / DevEco Studio). After editing code with Cursor, Claude Code, or Codex, pick a connected device to build, install, and launch your app—copy structured build errors straight back to your coding agent, or take screenshots and inspect live logs by package name.

> [!NOTE]
> The app itself is lightweight, while project builds still rely on your local toolchains and SDKs (Gradle / JDK / Android SDK or DevEco Studio / Hvigor).

![Developer Toolbox English UI demo featuring Light/Dark radial theme switch animation, Build & Run, Wireless Devices, Device Logs, and Cache Cleanup](docs/images/demo-en.gif)

*Animated preview of the public English UI (including Light/Dark theme transition); devices shown at the top are demo entries.*

---

## Features

- **Build & Run on Real Devices**
  - Trigger **Android (APK)** and **HarmonyOS (HAP)** Debug / Release builds, or use the top **Run on Device** bar (with adaptive radio/dropdown device switching) to build, install, and launch in one click (`⇧⌘R`).
  - **Zero-Config Project Detection & Multi-Project Switching**: Click **Add Project…** to pick any Android (`gradlew` / `applicationId`) or HarmonyOS (`build-profile.json5` / `bundleName` / `mainElement`) repository—no manual plist editing required—and switch between multiple projects inline.
  - **Post-Build Idle Daemon Reaper**: Keeps Gradle / Hvigor daemons warm during frequent Debug iterations and automatically stops them when idle (15 min default, configurable in Settings), reclaims Release builds after 3 min, and trims oversized build logs while idle.
  - Build packages standalone, reveal the generated APK/HAP in Finder right from the output bar, or open Debug / Release / Mapping / Channel output folders (with optional Android channel repackaging).
  - Supports macOS menu bar access with **Menu Bar Customization & Live Preview** in Settings (toggle main icon visibility, choose from 5 icon styles, configure left-click action between Open Window and Quick Menu, show Task State or Device Count badges, and toggle the wellness countdown item); supports **Appearance Mode switching (System / Light / Dark with radial circular reveal animation)**, **window background opacity** control, double-click titlebar zoom/restore, and accessibility adaptations (Reduce Motion, Reduce Transparency, Increase Contrast, keyboard focus); toggle **Launch at Login**, **English / Chinese UI**, or optional HarmonyOS modules in Settings, and use common macOS shortcuts (`⌘1`–`⌘8` & `⇧⌘[`/`⇧⌘]` switch pages, `⇧⌘R` install & launch, `⌘.` stop task, `⌘K` clear output/logs, `⌘O` add project, `⇧⌘D` toggle Light/Dark, `⌥⌘S` toggle sidebar, `⌘R` refresh devices, `⌃⌘F` full screen, `⌘0` reset window size), with automatic subprocess cleanup on quit.
- **Build Output & Copy Errors for AI**
  - The bottom **Build Output / Execution Output** panel automatically fills remaining vertical space, supporting live streaming, task cancellation, full-output copy (with non-blocking toast feedback), and clear.
  - Automatically highlights error lines on failure, jumps to the first error, and offers one-click **Copy for AI** (bundling task metadata, exit code, error summary, and trailing output context).
- **Screenshots, Device Logs & Wireless Devices**
  - **Device Screenshot**: Capture the connected device screen straight to your clipboard, with an option to save the latest capture to Desktop.
  - **Device Logs**: Stream live `logcat` and `hilog` starting from the device's current timestamp (skipping stale buffered logs). **Compact View** is enabled by default, with `package:mine`, `tag:`, `level:`, `message:` filtering, `⌘F` in-log search, and saved filter bookmarks.
  - **Wireless Devices**: Scan LAN Android devices via mDNS, pair/connect wirelessly, and manage HarmonyOS `hdc` wireless debugging (one-click USB-to-Wi-Fi switch, manual `IP:port` connect, history reconnect/disconnect, quick IP pre-fill for changing ports, and unauthorized device prompts).
- **Artifact Inventory & Cache Cleanup**
  - **Artifact Cleanup**: Read-only disk usage inventory of historical build outputs; accelerated by reverse Git ignore checks and streaming summaries, with dynamic directory scanning, active-process warnings, and time-filtered (`All` / `> 7 days` / `> 21 days`, defaulting to `> 21 days`) project build directory cleanup.
  - **Cache Cleanup**: One-click **Daily Cleanup Preview** covering **Codex**, **OpenCode**, **Android compile error logs** (`.kotlin/errors`), and **HarmonyOS project caches** (`.hvigor/cache`, `.hvigor/project_caches`, retaining the last 21 days by default), plus standalone preview and cleanup for **Gradle global build cache** when disk space is tight.
  - **Safety Guardrails**: Every cleanup previews reclaimable space first, requires **Slide-to-Confirm** in the app (or typing `CLEAN` when running scripts directly in Terminal), re-verifies directory state, and moves eligible items to **Trash** (never `rm -rf`).
- **Wellness (Eye Rest · Stand Breaks · Hydration)**
  - Built-in **20-20-20 eye rest**, **sciatica-friendly stand break**, and **daily hydration** progress rings with rotation tips—all timers and stats stay strictly local on your Mac.
  - Features **build-time eye nudges** (gentle blink & look-away prompt on builds > 15s), **Smart Pause** (auto-resets when away and defers during Zoom, Tencent Meeting, or native fullscreen, with an Ignore DND option), and macOS system notifications (with quick action buttons and automatic top-right floating banner + sound fallback when denied or banner-less).
- **Release Utilities**
  - **Symbol Upload**: Upload Bugly mapping files by app version (using the default Release directory or a selected file/folder), reading the App Key securely from macOS Keychain.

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

### Option 2: Download Prebuilt Release (30 Seconds)

1. Download the latest `DeveloperToolbox-*-macOS-universal.dmg` (or `.zip`) from the repository **Releases** page.
2. Drag the app into `/Applications` and launch it (all helper scripts are bundled inside `.app`).
3. Click **Add Project…** in **Build & Run** and choose your Android or HarmonyOS repository to auto-detect package IDs and build tasks.

> [!TIP]
> To try **Screenshot** or **Device Logs** right away, no project setup is needed—just connect an authorized USB device and open the app.

### Option 3: Build from Source Manually

```sh
git clone https://github.com/LeonShannon/developer-toolbox-macos.git
cd developer-toolbox-macos
./build.sh
open 开发工具箱.app
```

`build.sh` bundles the helper scripts into the app, compiles `Sources/*.swift`, ad-hoc signs the app bundle, and runs a self-check. Run `./release.sh` to build a Universal Binary `.dmg` and `.zip`.

---

## Project Configuration

Copy the template to create your local configuration:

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
| `AndroidProject`, `AndroidPackage` | Android project root and application ID (required for app launch and `package:mine` log filtering). |
| `AndroidDebugTask`, `AndroidReleaseTask`, `AndroidDebugMetadata`, `AndroidReleaseMetadata` | Gradle tasks and relative `output-metadata.json` paths (single-APK output currently supported). |
| `AndroidChannelTask`, `AndroidChannelDirectory`, `AndroidMappingDirectory` | Optional channel repackaging task, channel output directory, and mapping directory. |
| `HarmonyProject`, `HarmonyPackage`, `HarmonyAbility`, `HarmonyModule` | HarmonyOS project root, bundle name, launch ability, and Hvigor module. |
| `HarmonyDebugProduct`, `HarmonyReleaseProduct`, `HarmonyDebugHap`, `HarmonyReleaseHap` | Debug / Release product names and signed HAP relative paths. |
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

## Bugly Symbol Upload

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
├── Sources/                     # Swift source files for menu bar & main window
├── 开发工具箱.app/               # macOS app bundle (compiled output from ./build.sh)
├── build.sh                     # Build, ad-hoc codesign, and self-check script
├── toolbox.example.plist        # Project config template (copy to toolbox.local.plist)
├── bugly.example.sh             # Bugly config template (copy to bugly.local.sh)
├── toolbox-config.sh            # Shared config loader for shell scripts
├── *.command                    # Underlying task scripts (also runnable standalone)
└── docs/images/                 # Screenshots referenced by README
```

---

## Changelog

- **2026-12-11** · **Wellness Assistant & Notification Fallback**: Added the **Wellness** page (20-20-20 eye rest, stand breaks, daily hydration rings, and eye/sciatica tips) with build-time eye nudges, Smart Pause (auto-reset on idle, defer during meetings/fullscreen, or Ignore DND), and macOS system notifications with floating banner + sound fallback.
- **2026-12-11** · **Menu Bar Customization & Live Preview**: Added a live menu bar preview strip in Settings to toggle main icon visibility, pick from 5 icon styles, switch left-click between Open Window and Quick Menu, and display Task State or Device Count status badges.
- **2026-12-08** · **Theme Switcher, Titlebar Double-Click Zoom & Common macOS Shortcuts**: Added **System / Light / Dark** appearance switching with radial circular reveal transition; fixed double-click titlebar zoom/restore and added common macOS shortcuts (`⌃⌘F` Full Screen, `⌘.` Stop Task, `⌘K` Clear Output/Logs, `⌘O` Add Project, `⇧⌘[`/`⇧⌘]` Prev/Next Page, `⇧⌘D` Toggle Light/Dark, `⌘0` Reset Window Size, `⌘Z`/`⇧⌘Z` Undo/Redo, `⌥⌘H` Hide Others); refreshed bilingual demo GIFs.
- **2026-12-07** · **Dark Mode, Native Material Layering & Accessibility Polish**: Unlocked automatic Light/Dark appearance with Reduce Transparency and Increase Contrast support; completed macOS menu bar commands (`⇧⌘R` Install & Launch, `⌥⌘S` Hide/Show Sidebar); added full keyboard focus, accessibility actions, and hover-to-pause stacked toasts.
- **2026-12-07** · **Native Micro-Interaction Library & Slide-to-Confirm Cleanup**: Introduced native AppKit spinner rings, magnetic segmented controls, slide-to-confirm, wake sliders, fluid toggles, and stacked toasts; upgraded cleanup confirmation to slide-to-confirm with non-blocking copy toasts, unified card design tokens, and optimized idle log load & config caching.

For the full history, see [CHANGELOG.en.md](CHANGELOG.en.md).

---

## Feedback & Issues

Issues are welcome via [GitHub Issues](https://github.com/LeonShannon/developer-toolbox-macos/issues). Please include your macOS version, the feature used, reproduction steps, and relevant output logs—making sure to redact secrets, local paths, device serials, and sensitive log lines before posting.

---

## License

[MIT](LICENSE)
