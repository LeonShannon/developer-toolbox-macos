# Changelog

[简体中文](CHANGELOG.md) | English | [Back to README](README.en.md)

## 2026-12-24

- **End-to-End Performance Overhaul (Zero-Fork Darwin Inspector, Bulk Scans & WMO)**: Introduced a native Darwin `libproc` / `sysctl` process inspector replacing high-frequency `pgrep` calls; upgraded disk usage, AI session, and Ollama audits to 256KB `getattrlistbulk` single-pass scans with multi-core fan-out; added precompiled zero-allocation log matchers and batched attributed-text rendering; added zero-allocation wireless IPv4 parsing and static regex precompilation; enabled Swift `-whole-module-optimization` in `build.sh`; handled HarmonyOS `hdc tconn` already-connected output cleanly.
- **Direct Pgyer Package Upload & Bugly Upload History**: Upgraded **Symbol Upload** to **Upload & Release** with native 3-step COS upload for `.apk` / `.hap` / `.ipa`, API host failover, macOS Keychain storage, quick upload from build output, and a **Latest Build** browser link for the active Android project; added a quick **Upload History** link to the Bugly card.
- **AI Workspace Cleanup & Tiered Cleanup Engine Refactor**: Split **Space & Cache Cleanup** into dedicated engines and view controllers tiered by build-speed impact; added native AI Workspace Cleanup (AI CLI sessions with 24h active protection, safety-locked Agent Git Worktrees with automatic `prune`, local LLM ledger & Fail-Closed Ollama orphan blob reclamation, read-only AI Skills health audit) with local cleanup history and 2-week regrowth hints; fixed targeted ABI artifact resolution and P50 stats; added unified `AppLog` diagnostics and local network permission declarations.

## 2026-12-21

- **Upgraded Device Logs Interaction**: Added **My App** quick toggle, `All / D+ / I+ / W+ / E+` segmented level picker, extended `LogQuery` syntax (`-tag:` / `-word` exclusions, multi-tag & `=exact` match, level shorthands), right-click single-line tag filtering & copy all errors for AI, pause-with-background-buffering (`⇧⌘P`), troubleshooting marker lines (`⌥⌘M`), smart scroll-to-bottom, error jump, `⌘L` focus filter, and log export.
- **Wireless USB-to-Wi-Fi & Self-Healing Enhancements**: Improved multi-source IP filtering, subnet alignment, TCP probing, and offline auto-reconnect, with self-tests for virtual NIC filtering and state validation.
- **Build Speedups, 7-Day Phased Metrics & AI Tuning Report**: Added targeted ABI injection, parallel incremental builds, and compile/install/launch timing breakdowns for Android & HarmonyOS; added 7-day build history summaries and one-click AI tuning report export; added `清理项目空间.command` deep workspace cleanup script with impact descriptions; introduced process-tree termination, native concurrent device discovery, shell timeouts, and zero-regex log parsing.

## 2026-12-14

- **Top-Bar Device Screenshot**: Moved device screenshot controls into the top action bar (`⇧⌘S` quick capture & save last screenshot to Desktop) and removed the standalone sidebar screenshot page.

## 2026-12-11

- **Native Concurrent Swift Cleanup Engine**: Introduced a native Swift concurrent cleanup and historical artifact inventory engine with native task streaming and Slide-to-Confirm support in the output panel.

- **Wellness Assistant (20-20-20 Eye Rest, Stand Breaks & Hydration)**: Added the **Wellness** page under the sidebar **WELLNESS** section with three progress rings and eye/sciatica-friendly tips (all timers and stats stay local); supports build-time eye nudges on builds > 15s, Smart Pause (auto-reset on idle, defer during Zoom, Tencent Meeting, or native fullscreen, or Ignore DND), and macOS system notifications with quick actions plus automatic top-right floating banner and sound fallback when delivery fails or banner style is disabled.
- **Menu Bar Customization & Live Preview**: Added a live menu bar preview strip in Settings to toggle main icon visibility, choose from 5 icon styles (Terminal / Toolbox / Build / Package / Dev), configure left-click behavior (Open Window / Quick Menu), show Task State or Device Count badges, and open a status bar quick menu.

## 2026-12-08

- **Titlebar Double-Click Zoom & Common macOS Shortcuts**: Fixed double-clicking the top bar failing to zoom/restore (prevented paired `mouseUp` double-toggle with native titlebar, matched full run-bar height, and excluded non-draggable controls); localized all menu bar items and added common macOS shortcuts (`⌃⌘F` Full Screen, `⌘.` Stop Task, `⌘K` Clear Output/Logs, `⌘O` Add Project, `⇧⌘[`/`⇧⌘]` Previous/Next Page, `⇧⌘D` Toggle Light/Dark, `⌘0` Reset Window Size, `⌘Z`/`⇧⌘Z` Undo/Redo, `⌥⌘H` Hide Others).
- **Dark / Light / System Theme Switcher & Radial Reveal Animation**: Added persistent Appearance Mode switching (**System / Light / Dark**) in Settings and **View → Appearance** with `--theme system|light|dark` CLI override support; switching themes plays a smooth radial circular reveal animation blooming from the clicked control (respecting macOS Reduce Motion); fixed Settings scroll container height constraint and refreshed bilingual demo GIFs.

## 2026-12-07

- **Dark Mode, Native Material Layering & Menu Bar Polish**: Unlocked automatic Light/Dark appearance with layered macOS materials, adapting workbench accent colors and cards for Dark Mode, Reduce Transparency, and Increase Contrast; completed standard menu bar commands (`⇧⌘R` Install & Launch, `⌥⌘S` Hide/Show Sidebar, Minimize/Zoom/Bring All to Front) and added accessibility self-checks.
- **Native Micro-Interaction Library & Accessibility**: Added native AppKit micro-interaction components (spinner rings, magnetic segmented controls, slide-to-confirm, wake sliders, fluid toggles, and stacked toasts) across buttons, refresh indicators, Wireless Devices, and Settings, with full keyboard focus, accessibility actions, hover-to-pause toasts, and top-bar alignment.
- **Slide-to-Confirm Cleanup & Non-Blocking Copy Feedback**: Upgraded in-app cleanup confirmation to Slide-to-Confirm and added non-blocking toast notifications for copy actions.
- **Post-Build Idle Reaper (`BuildReaper`), Log & Config Caching**: Added an automatic post-build idle daemon reaper (keeps Debug daemons warm and stops idle Gradle/Hvigor daemons after 15 min by default, reclaims Release builds after 3 min) with generation race-guards and idle trimming of oversized build logs; unified card design tokens, reduced idle log overhead, and added file-size/mtime validation to config caching.
- **Build, Screenshot & Cleanup Script Performance**: Separated Debug warm-daemon acceleration from Release fast-reclaim and trimmed build/screenshot script overhead; accelerated artifact cleanup via reverse Git checks and streaming summaries, adding dynamic directory scanning and running-process warnings.

## 2026-12-04

- **Android & HarmonyOS Wireless Device Management**: Added the **Wireless Devices** page supporting Android mDNS LAN discovery, wireless pairing/connection, and HarmonyOS `hdc` wireless debugging (one-click USB-to-Wi-Fi switch, manual `IP:port` connection, history reconnect/disconnect, quick IP pre-fill for changing ports, and unauthorized device prompts).
- **HarmonyOS Non-Daemon Build & Signing Improvements**: Disabled unnecessary memory cache and build analysis for non-daemon builds with mode-aware heap limits; switched HarmonyOS Release device installs to debug signing while keeping release signing for standalone builds.
- **Window Background Opacity & Local Build Detection**: Added a window background opacity control in Settings and updated `build.sh` to automatically delegate to local build scripts when present.

## 2026-12-03

- **Android Release Non-Daemon Build**: Switched Android Release builds to a non-daemon process with a default 4 GB heap limit to avoid lingering background memory usage.
- **One-Prompt Agent Setup & Bilingual Fixes**: Added a one-sentence Coding Agent install prompt to the bilingual READMEs; eliminated bilingual mapping compiler warnings and fixed bundled script working directories for standalone app installs.

- **Self-Contained Release Packaging, GUI Project Auto-Detection & Bilingual UI**: Bundled `.command` helper scripts into `.app/Contents/Resources/Scripts/` and added `release.sh` plus GitHub Actions workflow for Universal Binary (`arm64` + `x86_64`) `.dmg` / `.zip` releases; added **Add Project…** auto-detection for Android (`gradlew` / `applicationId`) and HarmonyOS (`build-profile.json5` / `bundleName` / `mainElement`) with multi-project switching; added English/Chinese UI switching and optional HarmonyOS module toggle.
- **Upgraded Cache & Artifact Cleanup**: Added a dedicated **Cache Cleanup** page with **Daily Cleanup Preview** covering Codex, OpenCode, Android compile error logs (`.kotlin/errors`), HarmonyOS project caches, and standalone preview/cleanup for the Gradle global build cache; defaulted project build and project cache retention to the last 21 days and reduced memory usage during overview scans.
- **Compact Device Logs & Skip Stale History**: Filtered out historical buffered logs on stream start using the device's current timestamp, and enabled **Compact View** by default.
- **Keychain-Backed Bugly Symbol Upload**: Migrated Bugly App Key storage to macOS login Keychain (`developer-toolbox-macos.bugly`) instead of plaintext config files, and exited cleanly when the version prompt is closed.
- **Unified Workbench Background & Adaptive Output Panel**: Unified the native macOS window material background across all pages, expanded the bottom output panel to fill remaining vertical space, and added build error highlighting, jump-to-first-error, and one-click **Copy for AI**.
- **Upgraded Run Bar & Subprocess Cleanup**: Upgraded the top **Run on Device** bar with adaptive radio/dropdown device switching and one-click **Install & Launch**, and ensured quitting the app cleanly terminates running build, cleanup, and log subprocesses.
- **Unified Post-Build Artifact Reveal**: Standardized post-build artifact reveal conditions across Android and HarmonyOS.
- **Removed Antigravity Tools**: Removed Antigravity client update and localization scripts to keep the toolbox focused on mobile development workflows.

## 2026-11-26

- **Initial Release**: Launched Developer Toolbox for macOS with menu bar access and native main window supporting Android (APK) & HarmonyOS (HAP) Debug/Release build and run, device screenshots (clipboard + save to Desktop), live device logs (`logcat` / `hilog` with filter bookmarks), artifact inventory & Trash-based safe cleanup, and Bugly symbol upload.
- **Documentation & Templates**: Added bilingual READMEs, MIT license, and `toolbox.example.plist` / `bugly.example.sh` templates.
