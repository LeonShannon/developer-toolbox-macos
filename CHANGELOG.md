# 更新日志

简体中文 | [English](CHANGELOG.en.md) | [返回 README](README.md)

## 2026-12-03

- **支持独立安装包、图形化多项目自动探测与中英文界面**：将 `.command` 与配置加载脚本内嵌至 `.app/Contents/Resources/Scripts/`，新增 `release.sh` 与 GitHub Actions 自动构建 Universal Binary（`arm64` + `x86_64`）`.dmg` / `.zip` 发布包；在「打包与运行」新增「添加项目…」自动探测 Android（`gradlew` / `applicationId`）与鸿蒙（`build-profile.json5` / `bundleName` / `mainElement`）并支持多项目切换；新增中英文界面切换与鸿蒙模块按需显示。
- **清理缓存与构建产物规则升级**：新增独立的「清理缓存」页面与「预览日常清理」总览，支持 Codex、OpenCode、Android 编译错误日志（`.kotlin/errors`）、鸿蒙项目缓存及单独预览的 Gradle 全局构建缓存；项目构建目录与项目缓存默认保留最近 21 天，同时优化缓存总览扫描的内存占用。
- **设备日志默认简洁显示并跳过历史缓冲**：启动设备日志时按设备当前时间过滤历史缓冲记录，避免旧日志刷屏，并默认开启「简洁显示」。
- **Bugly 符号上传改用钥匙串读取密钥**：从 macOS 登录钥匙串（`developer-toolbox-macos.bugly`）读取 App Key，避免凭据明文落盘；版本号输入窗口关闭时直接退出上传。
- **统一工作台背景与自适应输出面板**：统一所有工具页面的 macOS 原生窗口材质背景，底部「构建输出 / 执行输出」面板自适应占据各页面剩余高度；打包失败时提供报错高亮、定位首条报错与「复制给 AI」结构化报错摘要。
- **升级顶部运行栏与进程生命周期管理**：顶部「运行到设备」栏支持窄窗口 / 多设备自适应下拉切换与一键「安装并启动」；退出工具箱时自动终止仍在运行的构建、清理与设备日志子进程。
- **统一两平台打包后产物展示**：统一 Android 与鸿蒙打包完成后的产物显示条件判断。
- **移除 Antigravity 相关入口**：移除 Antigravity 客户端更新与一键汉化功能，聚焦 Android 与鸿蒙核心开发工作流。

## 2026-11-26

- **发布 macOS 开发工具箱首版**：提供菜单栏与原生主窗口，支持 Android (APK) / 鸿蒙 (HAP) Debug & Release 打包与真机运行、手机截图（自动复制到剪贴板 / 保存至桌面）、实时设备日志（`logcat` / `hilog` 及筛选收藏）、构建产物盘点与安全清理（二次确认后移入废纸篓）、Bugly 符号表上传。
- **完善项目文档与模板**：补充中英文 README、MIT 许可证、`toolbox.example.plist` 与 `bugly.example.sh` 配置模板。
