# 开发工具箱 (Developer Toolbox)

简体中文 | [English](README.en.md)

**用 Agent 写代码，用工具箱跑真机。**

改完代码，从 Mac 菜单栏或工具窗口选一台 Android / 鸿蒙设备，一键打包、安装并启动。遇到构建报错，一键复制报错上下文贴回给 Agent；需要查真机问题，顺手截屏或按包名看实时日志。纯原生 Swift/AppKit 实现，常驻内存仅约 **40 MB**，日常真机验证无需常开占用 4–8 GB 内存的 Android Studio 或 DevEco Studio。

> [!NOTE]
> 工具箱本身轻量，但项目打包仍需本机已安装对应的构建工具和 SDK（Gradle / JDK / Android SDK 或 DevEco Studio / Hvigor）。

![开发工具箱界面演示：浅色与深色主题圆形扩散切换动效、打包与运行、无线设备、设备日志与清理缓存工作流](docs/images/demo.gif)

*公开版界面实拍（含浅色 / 深色主题切换动效），顶部设备为演示数据。*

---

## 核心功能

- **打包与真机运行**
  - 支持 **Android (APK)** 和 **鸿蒙 (HAP)** 的 Debug / Release 打包；顶部「运行到设备」栏支持单选 / 下拉自适应设备切换，一键**安装并启动**（`⇧⌘R`）。
  - 支持**图形化添加项目与自动探测**：点击「添加项目…」选择工程根目录，自动识别 Android（`gradlew` / `applicationId`）或鸿蒙（`build-profile.json5` / `bundleName` / `mainElement`），并支持**多项目一键切换**，无需手改 plist。
  - **构建后空闲定时回收**：Debug 构建保持 Gradle / Hvigor 守护进程热态加速并在空闲后自动回收（默认 15 分钟，可在设置中调整），Release 构建 3 分钟后快速释放内存，并自动裁剪超长构建日志。
  - 只想发包时，可单独打包，构建完成后一键在 Finder 中定位安装包，或通过产物目录菜单快速打开 Debug / Release / Mapping / 渠道包目录（支持可选的 Android 渠道重打包）。
  - 支持 Mac 菜单栏常驻图标与**菜单栏自定义（带实时预览）**：可在「设置」中自由配置是否显示主图标、5 种图标样式、左键行为（打开主窗口 / 展开快捷菜单）、状态徽标（仅图标 / 任务状态 / 设备数）以及健康倒计时菜单栏入口；支持**外观模式切换（跟随系统 / 浅色 / 深色，带圆形扩散过渡动效）**、**窗口底色不透明度调节**、双击顶栏放大/还原与无障碍（减弱动态效果 / 减弱透明度 / 增强对比度 / 键盘焦点）适配；支持登录时自动启动、**中英文界面**切换、按需显示鸿蒙模块及常见 macOS 快捷键（`⌘1`–`⌘8` / `⇧⌘[` / `⇧⌘]` 切换页面、`⇧⌘R` 安装并启动、`⌘.` 停止任务、`⌘K` 清空输出/日志、`⌘O` 添加项目、`⇧⌘D` 切换浅色/深色、`⌥⌘S` 折叠侧栏、`⌘R` 刷新设备、`⌃⌘F` 全屏、`⌘0` 恢复默认窗口大小等），退出应用时自动清理仍在运行的子任务。
- **构建输出与报错复制**
  - 底部「构建输出 / 执行输出」面板自适应占据页面剩余高度，支持流式输出、停止任务、一键复制完整输出或清空（带非阻塞提示）。
  - 构建失败时自动高亮报错行，提供**定位首条报错**与**复制给 AI**（自动汇总任务、命令、退出码、报错摘要及末尾上下文）。
- **手机截图、设备日志与无线设备**
  - **手机截图**：一键截取当前连接设备画面并自动复制到剪贴板，也支持将上一次截图保存到桌面。
  - **设备日志**：实时查看 `logcat` 与 `hilog`，启动时按设备当前时间跳过历史缓冲日志；默认开启**简洁显示**，支持按应用（`package:mine`）、标签（`tag:`）、级别（`level:`）或关键词筛选，支持 `⌘F` 页内查找与常用筛选收藏。
  - **无线设备**：支持 Android mDNS 局域网扫描、无线配对与连接，以及鸿蒙 `hdc` 无线调试（USB 一键转无线、手动 `IP:端口` 连接、历史设备重连 / 断开、换端口快速回填历史 IP 与未授权提醒）。
- **构建产物盘点与缓存清理**
  - **清理构建产物**：只读盘点各项目历史产物目录的大小与分布；采用反向 Git 校验与流式摘要加速扫描，支持动态分区扫描、运行进程提醒及按时间范围（全部 / 超过 7 天 / 默认超过 21 天）清理项目构建目录。
  - **清理缓存**：提供「预览日常清理」总览，支持分别预览和清理 **Codex**、**OpenCode**、**Android 编译错误日志**（`.kotlin/errors`）、**鸿蒙项目缓存**（`.hvigor/cache`、`.hvigor/project_caches`，项目缓存默认保留最近 21 天）以及单独预览的 **Gradle 全局构建缓存（磁盘紧张时）**。
  - **安全护栏**：所有清理操作均先预览可释放空间，在应用内**右滑确认**（命令行单独运行需输入 `CLEAN`）并复核目录状态后才**移入废纸篓**（不直接 `rm`）。
- **健康助手（护眼 · 久坐减压 · 喝水）**
  - 内置 **20-20-20 护眼**、**久坐起身减压**与**每日喝水**三环进度仪表盘，配合散光护眼与坐骨神经减压贴士，所有计时与统计仅保存在本机。
  - 支持**编译间隙护眼提醒**（构建超过 15 秒时轻柔提示远眺与眨眼）、**智能防打扰**（离开键鼠自动重置，Zoom / 腾讯会议 / 原生全屏自动顺延，或切换为忽略免打扰）以及 macOS 系统通知（含快捷操作按钮，未授权或无横幅样式时自动降级为屏幕右上角悬浮横幅加提示音兜底）。
- **发布与效率杂活**
  - **上传符号**：按版本号上传 Bugly Mapping 文件，支持默认 Release 目录或手动指定文件 / 文件夹；App Key 从 macOS 钥匙串读取，避免明文落盘。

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

### 方式二：下载预编译 Release 包（30 秒上手）

1. 前往仓库的 **Releases** 页面下载最新的 `DeveloperToolbox-*-macOS-universal.dmg`（或 `.zip`）。
2. 将应用拖入 `/Applications` 并打开（辅助脚本已内嵌在 `.app` 包内，可独立运行）。
3. 在「打包与运行」右上角点击 **「添加项目…」** 选择你的 Android 或鸿蒙工程目录，工具箱会自动识别包名和默认构建任务。

> [!TIP]
> 仅试用「手机截图」或「设备日志」时无需任何项目配置，连接已开启 USB 调试授权的真机即可直接使用。

### 方式三：手动从源码构建并启动

```sh
git clone https://github.com/LeonShannon/developer-toolbox-macos.git
cd developer-toolbox-macos
./build.sh
open 开发工具箱.app
```

`build.sh` 会自动将辅助脚本内嵌进应用包、编译 `Sources/*.swift`、对本地应用签名并运行自检。如需自行打包通用架构（Apple Silicon + Intel）`.dmg` / `.zip`，可运行 `./release.sh`。

---

## 配置自己的项目

需要打包、运行或清理自己的工程时，先从模板复制一份本地配置：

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
| `AndroidProject`、`AndroidPackage` | Android 项目根目录及应用包名（安装运行和 `package:mine` 日志筛选依赖包名）。 |
| `AndroidDebugTask`、`AndroidReleaseTask`、`AndroidDebugMetadata`、`AndroidReleaseMetadata` | Gradle 打包任务及对应的 `output-metadata.json` 相对路径（当前支持单 APK 输出）。 |
| `AndroidChannelTask`、`AndroidChannelDirectory`、`AndroidMappingDirectory` | 可选的渠道重打包任务、渠道包输出目录和 Mapping 目录。 |
| `HarmonyProject`、`HarmonyPackage`、`HarmonyAbility`、`HarmonyModule` | 鸿蒙项目根目录、包名、启动 Ability 和 Hvigor 模块标识。 |
| `HarmonyDebugProduct`、`HarmonyReleaseProduct`、`HarmonyDebugHap`、`HarmonyReleaseHap` | Debug / Release 对应的 product 名称与已签名 HAP 相对路径。 |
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

## 配置 Bugly 符号上传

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
├── Sources/                     # Swift 菜单栏与主窗口源码
├── 开发工具箱.app/               # macOS 应用包结构（./build.sh 编译输出至此）
├── build.sh                     # 编译、本地签名与自检脚本
├── toolbox.example.plist        # 项目配置模板（复制为 toolbox.local.plist 使用）
├── bugly.example.sh             # Bugly 上传配置模板（复制为 bugly.local.sh 使用）
├── toolbox-config.sh            # 供脚本读取配置的公共逻辑
├── *.command                    # 各功能对应的底层执行脚本（也可在终端/Finder 单独运行）
└── docs/images/                 # README 截图资源
```

---

## 更新日志

- **2026-12-11** · **新增健康助手与系统通知兜底**：新增「健康助手」页面（20-20-20 护眼、久坐减压、每日喝水三环仪表盘与减压贴士），支持编译间隙护眼联动、智能防打扰（离座自动重置、会议/全屏顺延或忽略免打扰）与 macOS 系统通知（投递失败或无横幅样式时自动降级为悬浮横幅加提示音兜底）。
- **2026-12-11** · **新增菜单栏自定义与实时预览**：在「设置」中新增菜单栏实时预览条，支持自定义主图标显示/隐藏、5 种图标样式、左键行为（打开窗口 / 展开快捷菜单）及状态徽标（仅图标 / 任务状态 / 设备数），并支持状态栏快捷菜单。
- **2026-12-08** · **新增深色 / 浅色 / 跟随系统主题切换、顶栏双击缩放与常见 macOS 快捷键**：在「设置 → 偏好设置」与菜单栏「显示 → 外观」新增外观模式切换（带圆形扩散过渡动效）；修复双击顶栏放大/还原并补全 `⌃⌘F` 全屏、`⌘.` 停止任务、`⌘K` 清空输出/日志、`⌘O` 添加项目、`⇧⌘[`/`⇧⌘]` 翻页、`⇧⌘D` 切主题、`⌘0` 恢复窗口大小等快捷键；同步更新双语演示动图。
- **2026-12-07** · **深色模式、原生材质分层与无障碍体验升级**：解锁系统浅色 / 深色外观与减弱透明度 / 增强对比度适配，补全 macOS 菜单栏窗口命令（`⇧⌘R` 安装并启动、`⌥⌘S` 折叠侧栏等），为微交互控件补齐键盘焦点、无障碍操作与 Toast 悬停暂停。
- **2026-12-07** · **原生微交互组件库与清理右滑确认**：新增旋转加载环、磁吸分段、右滑确认、唤醒滑块、液态开关与堆叠提示等原生 AppKit 组件；清理确认升级为右滑确认并补充复制操作非阻塞提示，同时统一卡片设计令牌并优化日志空闲负载与配置读取缓存。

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
