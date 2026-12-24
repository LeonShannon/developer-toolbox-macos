# 开发工具箱 (Developer Toolbox)

简体中文 | [English](README.en.md)

**用 Agent 写代码，用工具箱跑真机。**

改完代码，从 Mac 菜单栏或工具窗口选一台 Android / 鸿蒙设备，一键打包、安装并启动。遇到构建报错，一键复制报错上下文贴回给 Agent；需要查真机问题，顶栏一键截屏或按包名看实时日志；打完包还能直传蒲公英、上传 Bugly 符号表，或用原生并发引擎安全清理构建缓存与 AI 工具空间。纯原生 Swift/AppKit 实现，常驻内存仅约 **40 MB**，日常真机验证无需常开占用 4–8 GB 内存的 Android Studio 或 DevEco Studio。

> [!NOTE]
> 工具箱本身轻量，但项目打包仍需本机已安装对应的构建工具和 SDK（Gradle / JDK / Android SDK 或 DevEco Studio / Hvigor）。

![开发工具箱界面演示：浅色与深色主题圆形扩散切换动效、打包与运行、无线设备、设备日志与清理缓存工作流](docs/images/demo.gif)

*公开版界面实拍（含浅色 / 深色主题切换动效），顶部设备为演示数据。*

---

## 核心功能

- **打包与真机运行**
  - 支持 **Android (APK)** 和 **鸿蒙 (HAP / Release APP)** 的 Debug / Release 打包；顶部「运行到设备」栏支持单选 / 下拉自适应设备切换，一键**安装并启动**（`⇧⌘R`）或**一键截屏**（`⇧⌘S`，自动复制到剪贴板，支持保存上次截图到桌面）。
  - **定向 ABI 与并行增量构建**：Android Debug 安装真机时自动探测设备 ABI 定向打包提速（支持并行与构建缓存）；鸿蒙 Release 装机自动采用调试签名 `.hap`，仅单独出包打上架用 `.app`。
  - **近 7 天构建耗时记录与一键 AI 调优报告**：自动记录每次构建的分阶段耗时（编译 / 安装 / 启动）与 ABI，支持汇总统计（平均 / 中位 P50 / 最快 / 最慢）并一键导出 Markdown 格式的 AI 性能调优报告。
  - 支持**图形化添加项目与自动探测**：点击「添加项目…」选择工程根目录，自动识别 Android（`gradlew` / `applicationId`）或鸿蒙（`build-profile.json5` / `bundleName` / `mainElement`），并支持**多项目一键切换**，无需手改 plist。
  - **构建后空闲定时回收**：Debug 构建保持 Gradle / Hvigor 守护进程热态加速并在空闲后自动回收（默认 15 分钟，可在设置中调整），Release 构建 3 分钟后快速释放内存，并自动裁剪超长构建日志。
  - 支持单独打包、在 Finder 中定位产物、构建输出栏一键直传蒲公英，以及通过产物目录菜单快速打开 Debug / Release / Mapping / 渠道包目录（支持可选的 Android 渠道重打包）。
  - 支持 Mac 菜单栏常驻与**菜单栏自定义（带实时预览）**、**外观模式切换（跟随系统 / 浅色 / 深色，带圆形扩散过渡动效）**、**窗口底色不透明度调节**、双击顶栏缩放、无障碍适配、登录时自启、**中英文界面**切换、按需显示鸿蒙 / Bugly 模块及常用 macOS 快捷键（`⌘1`–`⌘7` / `⇧⌘[` / `⇧⌘]` 切换页面、`⇧⌘R` 安装并启动、`⇧⌘S` 截屏、`⌘.` 停止任务、`⌘K` 清空输出/日志、`⌘O` 添加项目、`⇧⌘D` 切主题、`⌥⌘S` 折叠侧栏、`⌘R` 刷新设备、`⌃⌘F` 全屏、`⌘0` 恢复窗口大小等），退出应用时自动清理子进程树。
- **上传发布（蒲公英与 Bugly）**
  - **蒲公英安装包直传**：支持拖入或选择 `.apk` / `.hap` / `.ipa`（支持一键填入最近构建产物），自动探测可用接口域名并三步直传 COS，轮询解析完成后可一键复制或打开安装页短链；支持一键打开当前 Android 项目在蒲公英的最新安装包页面；API Key 经接口验证后加密保存在 macOS 钥匙串。
  - **Bugly 符号上传**：按版本号上传 Bugly Mapping 文件，支持默认 Release 目录或手动指定文件 / 文件夹，并新增「上传历史」浏览器快捷入口；App Key 从 macOS 钥匙串读取，避免明文落盘。
- **构建输出与报错复制**
  - 底部「构建输出 / 执行输出」面板自适应占据页面剩余高度，支持流式批量合并渲染、停止任务、一键复制完整输出或清空（带非阻塞提示）。
  - 构建失败时自动高亮报错行，提供**定位首条报错**与**复制给 AI**（自动汇总任务、命令、退出码、报错摘要及末尾上下文）。
- **设备日志与无线设备**
  - **设备日志**：实时查看 `logcat` 与 `hilog`，启动时按设备当前时间跳过历史缓冲日志；支持**仅本应用**快捷按钮、`全部 / D+ / I+ / W+ / E+` 级别分段、增强筛选语法（`package:mine`、多 `tag:` 与 `=精确匹配`、`-tag:` / `-词` 排除、`level:` 简写）、**右键单行秒筛**（只看/排除 Tag、复制全部错误给 AI）、**暂停画面同时后台继续缓冲**（`⇧⌘P`）、**插入排查标记线**（`⌥⌘M`，穿透常规筛选）、智能滚动回底、错误一键跳转、`⌘L` 聚焦筛选、`⌘F` 页内查找与日志导出。
  - **无线设备**：支持 Android mDNS 局域网扫描、无线配对与连接，以及鸿蒙 `hdc` 无线调试（USB 一键转无线、多源 IP 过滤与网段对齐、TCP 探针与 offline 自动重连、手动 `IP:端口` 连接、历史设备重连 / 断开、换端口快速回填历史 IP 与未授权提醒）。
- **空间与缓存清理（含 AI 空间专项清理）**
  - **原生 Swift 并发清理引擎**：按构建速度影响分级呈现（日常安全项零构建劣化，冷构建缓存独立隔离），支持历史构建产物盘点、项目构建目录清理（反向 Git 忽略校验 + 运行进程预检）、项目空间深度清理（遥测队列 / spec 产物 / 超期回归批次）以及 Codex、OpenCode、Android 编译错误日志、鸿蒙项目缓存与 Gradle 全局构建缓存清理。
  - **AI 空间专项清理**：覆盖 **AI 历史会话**（Claude Code / Codex / OpenCode，强制 24 小时活跃保护）、**Agent Git Worktree**（严格安全锁拦截未提交改动、运行中进程与 Git 中间态，移入废纸篓后自动 `git worktree prune`）、**本地大模型台账与 Ollama 孤儿 Blob 安全回收**（Fail-Closed 引用计数审计，只读盘点 Ollama / Hugging Face / LM Studio / llama.cpp / Jan / ComfyUI）以及 **AI Skills 目录只读体检**（识别失效软链与同名分叉副本），并记录本机清理历史与两周内反弹提示。
  - **安全护栏**：所有清理操作均先预览可释放空间，在应用内**右滑确认**（命令行单独运行需输入 `CLEAN`）并复核目录状态后才**移入废纸篓**（不直接 `rm`），绝不触碰 `.ssh`、钥匙串、云盘同步目录或凭据文件。
- **健康助手（护眼 · 久坐减压 · 喝水）**
  - 内置 **20-20-20 护眼**、**久坐起身减压**与**每日喝水**三环进度仪表盘，配合散光护眼与坐骨神经减压贴士，所有计时与统计仅保存在本机。
  - 支持**编译间隙护眼提醒**（构建超过 15 秒时轻柔提示远眺与眨眼）、**智能防打扰**（离开键鼠自动重置，Zoom / 腾讯会议 / 原生全屏自动顺延，或切换为忽略免打扰）以及 macOS 系统通知（含快捷操作按钮，未授权或无横幅样式时自动降级为屏幕右上角悬浮横幅加提示音兜底）。

---

## 更多界面预览

<details>
<summary>查看「设备日志」与「清理缓存」界面截图（点击展开）</summary>

**设备日志**

![开发工具箱设备日志界面：展示设备选择、组合筛选框、筛选收藏、简洁显示与日志正文区](docs/images/logs.png)

**清理缓存**

![开发工具箱清理缓存界面：展示日常清理预览以及 Codex、OpenCode、Android 编译错误日志、鸿蒙项目与 Gradle 全局构建缓存清理入口](docs/images/cache-cleanup.png)

</details>

---

## 环境要求

- **系统**：macOS 13 或更新版本
- **编译环境**：包含 Swift 5.9+ 的 Xcode Command Line Tools（可通过 `xcode-select --install` 安装）
- **目标平台依赖（按需）**：
  - Android：JDK（默认使用 Java 21，可通过 `JAVA_HOME` 指定）与 Android SDK（`~/Library/Android/sdk/platform-tools/adb`）
  - 鸿蒙：DevEco Studio（`/Applications/DevEco-Studio.app` 内置工具链）及对应 SDK

---

## 快速开始

### 方式一：发一句话给你的 Agent，自动装好（最省事）

直接把下面这句话发给 **Claude Code / Codex / Cursor / OpenCode** 等 Coding Agent，约 10 秒即可完成本地编译、免 Gatekeeper 拦截签名并自动配置当前工程：

```text
帮我克隆 https://github.com/LeonShannon/developer-toolbox-macos.git 到 ~/DeveloperToolbox，运行 ./build.sh 编译并自检，根据我当前的 Android / 鸿蒙项目生成 toolbox.local.plist 后打开「开发工具箱.app」。
```

### 按模块打包（发给 Agent 按需裁剪）

如果你只需要部分功能，可以让 Agent 在本地按模块裁剪侧栏、未选模块源码及对应自检后再编译打包。可选模块如下：

| 模块名 | 说明 | 对应主要文件 |
| --- | --- | --- |
| `打包与运行` | Android / 鸿蒙打包、真机安装启动、顶部截屏、构建耗时统计 | `Sources/Toolbox.swift`、`Sources/BuildHistoryStore.swift`、`Sources/BuildReaper.swift`、`Android Debug.command`、`鸿蒙 Debug.command` |
| `上传发布` | 蒲公英安装包直传 + Bugly 符号表上传 | `Sources/PgyerUploader.swift`、`upload_symbol.command` |
| `设备日志` | 实时 `logcat` / `hilog`、高级筛选、右键秒筛、标记线与导出 | `Sources/LogController.swift` |
| `无线设备` | Android mDNS / 鸿蒙 `hdc` 无线扫描、配对与 USB 转无线 | `Sources/WirelessController.swift` |
| `健康助手` | 20-20-20 护眼、久坐减压、喝水三环仪表盘与智能防打扰 | `Sources/HealthController.swift`、`Sources/HealthView.swift` |
| `空间与缓存清理` | 历史构建产物盘点、项目/工具缓存清理与 AI 空间专项清理 | `Sources/CleanupViewController.swift`、`Sources/CleanupEngine.swift`、`Sources/AICleanupEngine.swift` |

> `设置`（`Settings`）与核心运行时（`Models.swift`、`UI.swift`、`ProcessRunner.swift`、`L10n.swift`、`AppLog.swift`、`MenuBarSettings.swift`）默认保留。

**通用按模块打包命令（复制后替换模块清单发给 Agent）：**

```text
帮我克隆 https://github.com/LeonShannon/developer-toolbox-macos.git 到 ~/DeveloperToolbox，只保留【打包与运行、设备日志、无线设备】模块（其余侧栏入口、未选模块源码引用和菜单栏项一并裁剪，保持设置页与自检正常），运行 ./build.sh 编译并自检通过后打开「开发工具箱.app」。
```

**常用精简组合示例：**

- **纯真机调试版（仅打包、日志、无线设备与顶部截屏）**
  ```text
  帮我克隆 https://github.com/LeonShannon/developer-toolbox-macos.git 到 ~/DeveloperToolbox，按模块裁剪，只保留【打包与运行、设备日志、无线设备】和顶部截屏功能，移除上传发布、健康助手、空间与缓存清理模块，更新自检后运行 ./build.sh 编译并打开「开发工具箱.app」。
  ```
- **纯开发与清理版（移除健康助手）**
  ```text
  帮我克隆 https://github.com/LeonShannon/developer-toolbox-macos.git 到 ~/DeveloperToolbox，移除【健康助手】模块及其菜单栏倒计时入口，保留其余开发、上传与空间清理功能，运行 ./build.sh 编译并自检通过后打开「开发工具箱.app」。
  ```
- **纯空间与 AI 清理版（只留清理工具）**
  ```text
  帮我克隆 https://github.com/LeonShannon/developer-toolbox-macos.git 到 ~/DeveloperToolbox，按模块裁剪，只保留【空间与缓存清理】（含 AI 空间专项清理）与设置页，移除打包、上传、日志、无线设备与健康助手模块，运行 ./build.sh 编译并自检通过后打开「开发工具箱.app」。
  ```

### 方式二：下载预编译 Release 包（30 秒上手）

1. 前往仓库的 **Releases** 页面下载最新的 `DeveloperToolbox-*-macOS-universal.dmg`（或 `.zip`）。
2. 将应用拖入 `/Applications` 并打开（辅助脚本已内嵌在 `.app` 包内，可独立运行）。
3. 在「打包与运行」右上角点击 **「添加项目…」** 选择你的 Android 或鸿蒙工程目录，工具箱会自动识别包名和默认构建任务。

> [!TIP]
> 仅试用「一键截屏」、「设备日志」或「AI 空间专项清理」时无需任何项目配置，直接打开应用即可使用。

### 方式三：手动从源码构建并启动

```sh
git clone https://github.com/LeonShannon/developer-toolbox-macos.git
cd developer-toolbox-macos
./build.sh
open 开发工具箱.app
```

`build.sh` 会自动将辅助脚本内嵌进应用包、以 `-O -whole-module-optimization` 编译 `Sources/*.swift`、对本地应用签名并运行自检。如需自行打包通用架构（Apple Silicon + Intel）`.dmg` / `.zip`，可运行 `./release.sh`。

---

## 配置自己的项目

需要打包、运行或清理自己的工程时，推荐直接在「打包与运行」中点击 **「添加项目…」** 自动探测，也可从模板复制一份本地配置手动编辑：

```sh
cp -n toolbox.example.plist toolbox.local.plist
open -e toolbox.local.plist
```

编辑完成后保存，重新打开应用即可生效。**路径规范**：项目目录使用绝对路径或 `~/` 开头，产物路径填写相对于项目目录的路径；不用的功能留空即可。

### 最小配置指引

- **Android 项目**
  1. 将 `AndroidProject` 指向包含 `gradlew` 的项目根目录（如 `~/Projects/ExampleAndroid`）。
  2. 将 `AndroidPackage` 填为实际的 Application ID（如 `org.example.android`）。
  3. 标准 `:app` 模块可直接沿用模板中的 `AndroidDebugTask` 和 `AndroidDebugMetadata`。
- **鸿蒙项目**
  1. 将 `HarmonyProject` 指向 DevEco Studio 工程根目录。
  2. 填写 `HarmonyPackage`、`HarmonyAbility` 和 `HarmonyModule`（例如模块为 `entry`、目标为 `default` 时填 `entry@default`）。
  3. 填写 `HarmonyDebugProduct` 与 `HarmonyDebugHap`（以 DevEco Studio 实际生成的已签名 HAP 路径为准）。

修改后建议用系统工具检查 plist 语法是否正确，再在工具箱中先测试「单独打包」，确认能定位到产物后再连接设备点击「安装并启动」：

```sh
plutil -lint toolbox.local.plist
```

<details>
<summary>查看完整配置字段说明（点击展开）</summary>

| 配置项 | 用途 |
| --- | --- |
| `AndroidProject`、`AndroidPackage` | Android 项目根目录及应用包名（安装运行、`package:mine` 日志筛选与蒲公英最新包匹配依赖包名）。 |
| `AndroidDebugTask`、`AndroidReleaseTask`、`AndroidDebugMetadata`、`AndroidReleaseMetadata` | Gradle 打包任务及对应的 `output-metadata.json` 相对路径（当前支持单 APK 输出）。 |
| `AndroidChannelTask`、`AndroidChannelDirectory`、`AndroidMappingDirectory` | 可选的渠道重打包任务、渠道包输出目录和 Mapping 目录。 |
| `PgyerAndroidAppURL` | 可选的蒲公英当前 Android 应用外链（留空时自动通过蒲公英 API 按包名查询最新安装包页面）。 |
| `HarmonyProject`、`HarmonyPackage`、`HarmonyAbility`、`HarmonyModule` | 鸿蒙项目根目录、包名、启动 Ability 和 Hvigor 模块标识。 |
| `HarmonyDebugProduct`、`HarmonyReleaseProduct`、`HarmonyDebugHap`、`HarmonyReleaseHap`、`HarmonyReleaseApp` | Debug / Release 对应的 product 名称、已签名 HAP 相对路径与 Release 单独出包的 `.app` 相对路径。 |
| `ExtraProject` | 可选的第三个项目路径，仅用于历史产物盘点与清理。 |
| `AndroidCleanupDirectories`、`HarmonyCleanupDirectories`、`ExtraCleanupDirectories` | 各项目可安全重建的相对目录列表（默认留空）。 |
| `AndroidHistoryDirectories`、`HarmonyHistoryDirectories`、`ExtraHistoryDirectories` | 各项目需要盘点占用的产物目录列表（只读）。 |

</details>

### 清理安全护栏

为防止误删源码或未提交修改，项目目录自动清理仅在**同时满足以下所有条件**时才会将目录移入废纸篓：

1. 项目路径为有效的 Git 工作树根目录。
2. 候选文件已被 `.gitignore` 忽略且未被 Git 跟踪。
3. 满足所选时间范围（支持全部 / 超过 7 天 / 超过 21 天未修改，默认超过 21 天；跳过项会明确标注原因与占用大小）。
4. 经过预览列表、在应用内**右滑确认**（命令行单独运行需手动输入 `CLEAN`），并在移动前复核目录未发生变化。

---

## 配置上传发布（蒲公英与 Bugly）

### 蒲公英直传

在应用内打开「上传发布」页面，点击蒲公英卡片中的 **「配置 API Key…」**，粘贴从蒲公英「账号设置 → API 信息」获取的 API Key。工具箱会自动校验有效性并加密存入 macOS 登录钥匙串（服务名 `developer-toolbox-macos.pgyer`），无需任何本地明文配置文件。

### Bugly 符号上传

```sh
cp -n bugly.example.sh bugly.local.sh
chmod 600 bugly.local.sh
```

在 `bugly.local.sh` 中填写 App ID、包名和上传工具 JAR 的绝对路径，`INPUT_MAPPING` 可指定默认 Mapping 路径。

打开 macOS「钥匙串访问」，在登录钥匙串中新建密码项目。项目名称填写 `developer-toolbox-macos.bugly`，账户填写同一个 App ID，密码填写 Bugly App Key。已有配置迁移时，保存密码后删除 `bugly.local.sh` 中的 `APP_KEY` 行。上传时脚本从钥匙串读取密钥，并通过命令行参数传给 Bugly JAR。

> [!TIP]
> `toolbox.local.plist`、`bugly.local.sh` 以及编译生成的二进制文件均已写入 `.gitignore`，不会意外提交到仓库。

---

## 目录结构

```text
.
├── Sources/                     # Swift 菜单栏、主窗口与原生清理/上传/日志引擎源码
├── 开发工具箱.app/               # macOS 应用包结构（./build.sh 编译输出至此）
├── build.sh                     # 编译（WMO 优化）、本地签名与自检脚本
├── release.sh                   # Universal Binary (arm64 + x86_64) 打包脚本
├── toolbox.example.plist        # 项目配置模板（复制为 toolbox.local.plist 使用）
├── bugly.example.sh             # Bugly 上传配置模板（复制为 bugly.local.sh 使用）
├── toolbox-config.sh            # 供脚本读取配置的公共逻辑
├── *.command                    # 各功能对应的底层执行脚本（含清理项目空间.command，可单独运行）
└── docs/images/                 # README 截图资源
```

---

## 更新日志

- **2026-12-24** · **全链路底层性能优化（Darwin 零 fork 进程检视 + 批量扫描与渲染 + WMO）**：引入基于 Darwin `libproc` / `sysctl` 的零 fork 进程检视器替换高频 `pgrep`；磁盘占用与 AI 会话/Ollama 审计改用 `getattrlistbulk` 单趟批量扫描与多核并发；日志筛选采用零分配预编译匹配与批量富文本合并渲染；无线 IPv4 零分配解析并启用 Swift `-whole-module-optimization` 编译优化，兼容鸿蒙 `hdc tconn` 已连接提示。
- **2026-12-24** · **集成蒲公英安装包直传与 Bugly 上传历史快捷入口**：「上传符号」升级为「上传发布」，原生集成蒲公英 `.apk` / `.hap` / `.ipa` 三步 COS 直传、域名自动容灾、钥匙串安全存储、构建输出快捷直传以及当前 Android 项目最新包外链按钮；Bugly 卡片新增「上传历史」浏览器快捷链接。
- **2026-12-24** · **新增 AI 空间专项清理与清理引擎分级重构**：拆分「空间与缓存清理」引擎与控制器并按构建速度影响分级；新增原生 AI 空间专项清理（AI 历史会话 24h 活跃保护、Agent Git Worktree 安全锁清理、本地大模型台账与 Ollama 孤儿 Blob Fail-Closed 回收、AI Skills 目录只读体检），同步记录本机清理历史与反弹提示，并引入统一诊断日志 `AppLog`。
- **2026-12-21** · **设备日志交互升级与无线自愈增强**：设备日志新增「仅本应用」与级别分段快捷筛选、`-tag:` / `-词` 排除与多 Tag 语法、右键单行秒筛、暂停缓冲（`⇧⌘P`）、排查标记线（`⌥⌘M`）、智能滚动与导出；无线设备增强多源 IP 过滤、网段对齐、TCP 探针与 offline 自动重连。
- **2026-12-21** · **构建提速、近 7 天分阶段耗时与 AI 调优报告**：Android / 鸿蒙打包接入定向 ABI、并行增量构建与编译/安装/启动阶段耗时拆解，新增近 7 天构建耗时汇总与一键导出 AI 调优报告；新增 `清理项目空间.command` 深度清理脚本；此前已将设备截屏整合至顶部操作栏（`⇧⌘S`）并上线原生 Swift 并发清理引擎。

查看完整更新记录，请见 [CHANGELOG.md](CHANGELOG.md)。

---

## 反馈与贡献

欢迎通过 [Issues](https://github.com/LeonShannon/developer-toolbox-macos/issues) 反馈问题或建议。提交 Issue 时请附上：

- macOS 版本与使用的具体功能
- 复现步骤与相关的「执行输出」内容

> 提交前请务必脱敏，移除密钥、本机绝对路径、设备序列号及业务日志中的敏感信息。

---

## License

[MIT](LICENSE)
