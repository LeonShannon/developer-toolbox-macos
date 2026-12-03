# Changelog

[简体中文](CHANGELOG.md) | English | [Back to README](README.en.md)

## 2026-12-03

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
