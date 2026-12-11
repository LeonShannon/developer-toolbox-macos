import AppKit

// MARK: - 常量

/// 外部工具与项目相关的固定路径，集中维护，避免散落在各处。
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let adb = home.appendingPathComponent("Library/Android/sdk/platform-tools/adb")
    static let hdc = URL(fileURLWithPath: "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc")
    static let shell = URL(fileURLWithPath: "/bin/sh")
}

enum ToolboxConfig {
    private static let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? Paths.home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("DeveloperToolbox", isDirectory: true)
    }

    static var repoPlistURL: URL {
        bundleParent.appendingPathComponent("toolbox.local.plist")
    }

    static var supportPlistURL: URL {
        supportDirectory.appendingPathComponent("toolbox.local.plist")
    }

    /// 优先沿用仓库同级配置，否则回退到 Application Support（支持拖入 /Applications 独立运行）。
    static var activeConfigURL: URL {
        if FileManager.default.fileExists(atPath: repoPlistURL.path) {
            return repoPlistURL
        }
        return supportPlistURL
    }

    static var buglyConfigURL: URL {
        let repo = bundleParent.appendingPathComponent("bugly.local.sh")
        if FileManager.default.fileExists(atPath: repo.path) { return repo }
        return supportDirectory.appendingPathComponent("bugly.local.sh")
    }

    private static let cacheLock = NSLock()
    private static var cachedPath: String?
    private static var cachedMtime: Date?
    private static var cachedSize: UInt64?
    private static var cachedDict: [String: Any] = [:]

    static func loadDictionary() -> [String: Any] {
        if CommandLine.arguments.contains("--snapshot") { return [:] }
        let url = activeConfigURL
        let path = url.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let mtime = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.uint64Value
        cacheLock.lock()
        if cachedPath == path, cachedMtime == mtime, cachedSize == size, mtime != nil {
            let snapshot = cachedDict
            cacheLock.unlock()
            return snapshot
        }
        cacheLock.unlock()

        guard let data = try? Data(contentsOf: url),
              let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return [:]
        }
        cacheLock.lock()
        cachedPath = path
        cachedMtime = mtime
        cachedSize = size
        cachedDict = values
        cacheLock.unlock()
        return values
    }

    static func saveDictionary(_ values: [String: Any]) throws {
        let target = activeConfigURL
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try data.write(to: target, options: .atomic)
        let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
        let mtime = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.uint64Value
        cacheLock.lock()
        cachedPath = target.path
        cachedMtime = mtime
        cachedSize = size
        cachedDict = values
        cacheLock.unlock()
    }

    static func value(_ key: String) -> String? {
        guard let value = loadDictionary()[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    static func package(android: Bool) -> String? {
        value(android ? "AndroidPackage" : "HarmonyPackage")
    }
}

// MARK: - 多项目管理与自动探测

struct ProjectProfile: Codable, Equatable {
    enum Platform: String, Codable {
        case android
        case harmony
    }

    let platform: Platform
    var name: String
    var path: String
    var packageName: String
    // Android
    var debugTask: String?
    var releaseTask: String?
    var debugMetadata: String?
    var releaseMetadata: String?
    var mappingDirectory: String?
    // HarmonyOS
    var ability: String?
    var moduleName: String?
    var debugProduct: String?
    var releaseProduct: String?
    var debugHap: String?
    var releaseHap: String?
}

enum ProjectStore {
    private struct Storage: Codable {
        var android: [ProjectProfile] = []
        var harmony: [ProjectProfile] = []
        var selectedAndroidPath: String?
        var selectedHarmonyPath: String?
    }

    private static var storeURL: URL {
        ToolboxConfig.supportDirectory.appendingPathComponent("projects.json")
    }

    private static func loadStorage() -> Storage {
        if CommandLine.arguments.contains("--snapshot") { return Storage() }
        var storage = (try? Data(contentsOf: storeURL))
            .flatMap { try? JSONDecoder().decode(Storage.self, from: $0) } ?? Storage()

        // 自动导入已有 toolbox.local.plist 中的配置，保证老用户无缝迁移。
        let plist = ToolboxConfig.loadDictionary()
        if let path = plist["AndroidProject"] as? String, !path.isEmpty,
           !storage.android.contains(where: { $0.path == path }) {
            let name = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).lastPathComponent
            storage.android.insert(ProjectProfile(
                platform: .android,
                name: name,
                path: path,
                packageName: (plist["AndroidPackage"] as? String) ?? "",
                debugTask: plist["AndroidDebugTask"] as? String,
                releaseTask: plist["AndroidReleaseTask"] as? String,
                debugMetadata: plist["AndroidDebugMetadata"] as? String,
                releaseMetadata: plist["AndroidReleaseMetadata"] as? String,
                mappingDirectory: plist["AndroidMappingDirectory"] as? String
            ), at: 0)
            if storage.selectedAndroidPath == nil { storage.selectedAndroidPath = path }
        }
        if let path = plist["HarmonyProject"] as? String, !path.isEmpty,
           !storage.harmony.contains(where: { $0.path == path }) {
            let name = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).lastPathComponent
            storage.harmony.insert(ProjectProfile(
                platform: .harmony,
                name: name,
                path: path,
                packageName: (plist["HarmonyPackage"] as? String) ?? "",
                ability: plist["HarmonyAbility"] as? String,
                moduleName: plist["HarmonyModule"] as? String,
                debugProduct: plist["HarmonyDebugProduct"] as? String,
                releaseProduct: plist["HarmonyReleaseProduct"] as? String,
                debugHap: plist["HarmonyDebugHap"] as? String,
                releaseHap: plist["HarmonyReleaseHap"] as? String
            ), at: 0)
            if storage.selectedHarmonyPath == nil { storage.selectedHarmonyPath = path }
        }
        return storage
    }

    private static func saveStorage(_ storage: Storage) throws {
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(storage).write(to: storeURL, options: .atomic)
    }

    static func profiles(for platform: ProjectProfile.Platform) -> [ProjectProfile] {
        let storage = loadStorage()
        return platform == .android ? storage.android : storage.harmony
    }

    static func selectedProfile(for platform: ProjectProfile.Platform) -> ProjectProfile? {
        let storage = loadStorage()
        let list = platform == .android ? storage.android : storage.harmony
        let selected = platform == .android ? storage.selectedAndroidPath : storage.selectedHarmonyPath
        return list.first(where: { $0.path == selected }) ?? list.first
    }

    static func upsertAndSelect(_ profile: ProjectProfile) throws {
        var storage = loadStorage()
        if profile.platform == .android {
            if let idx = storage.android.firstIndex(where: { $0.path == profile.path }) {
                storage.android[idx] = profile
            } else {
                storage.android.append(profile)
            }
            storage.selectedAndroidPath = profile.path
        } else {
            if let idx = storage.harmony.firstIndex(where: { $0.path == profile.path }) {
                storage.harmony[idx] = profile
            } else {
                storage.harmony.append(profile)
            }
            storage.selectedHarmonyPath = profile.path
        }
        try saveStorage(storage)
        try syncToPlist(profile)
    }

    static func select(path: String, platform: ProjectProfile.Platform) throws {
        var storage = loadStorage()
        let list = platform == .android ? storage.android : storage.harmony
        guard let profile = list.first(where: { $0.path == path }) else { return }
        if platform == .android { storage.selectedAndroidPath = path }
        else { storage.selectedHarmonyPath = path }
        try saveStorage(storage)
        try syncToPlist(profile)
    }

    private static func syncToPlist(_ profile: ProjectProfile) throws {
        var dict = ToolboxConfig.loadDictionary()
        if profile.platform == .android {
            dict["AndroidProject"] = profile.path
            dict["AndroidPackage"] = profile.packageName
            dict["AndroidDebugTask"] = profile.debugTask ?? ":app:assembleDebug"
            dict["AndroidReleaseTask"] = profile.releaseTask ?? ":app:assembleRelease"
            dict["AndroidDebugMetadata"] = profile.debugMetadata ?? "app/build/outputs/apk/debug/output-metadata.json"
            dict["AndroidReleaseMetadata"] = profile.releaseMetadata ?? "app/build/outputs/apk/release/output-metadata.json"
            dict["AndroidMappingDirectory"] = profile.mappingDirectory ?? "app/build/outputs/mapping"
            if dict["AndroidHistoryDirectories"] == nil {
                dict["AndroidHistoryDirectories"] = ["app/build/outputs/apk", "app/build/outputs/bundle", "app/build/outputs/mapping"]
            }
            if dict["AndroidCleanupDirectories"] == nil { dict["AndroidCleanupDirectories"] = [String]() }
        } else {
            dict["HarmonyProject"] = profile.path
            dict["HarmonyPackage"] = profile.packageName
            dict["HarmonyAbility"] = profile.ability ?? "EntryAbility"
            dict["HarmonyModule"] = profile.moduleName ?? "entry@default"
            dict["HarmonyDebugProduct"] = profile.debugProduct ?? "default"
            dict["HarmonyReleaseProduct"] = profile.releaseProduct ?? "default"
            dict["HarmonyDebugHap"] = profile.debugHap ?? "entry/build/default/outputs/default/entry-default-signed.hap"
            dict["HarmonyReleaseHap"] = profile.releaseHap ?? "entry/build/default/outputs/default/entry-default-signed.hap"
            if dict["HarmonyHistoryDirectories"] == nil { dict["HarmonyHistoryDirectories"] = [String]() }
            if dict["HarmonyCleanupDirectories"] == nil { dict["HarmonyCleanupDirectories"] = [String]() }
        }
        try ToolboxConfig.saveDictionary(dict)
    }
}

enum ProjectDetector {
    static func detect(at directory: URL) -> ProjectProfile? {
        detectAndroid(at: directory) ?? detectHarmony(at: directory)
    }

    static func detectAndroid(at directory: URL) -> ProjectProfile? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent("gradlew").path) else { return nil }
        let candidates = [
            directory.appendingPathComponent("app/build.gradle.kts"),
            directory.appendingPathComponent("app/build.gradle"),
        ]
        var packageName = ""
        for file in candidates {
            if let content = try? String(contentsOf: file, encoding: .utf8),
               let found = firstCapture(in: content, pattern: #"applicationId\s*=?\s*["']([^"']+)["']"#) {
                packageName = found
                break
            }
        }
        return ProjectProfile(
            platform: .android,
            name: directory.lastPathComponent,
            path: directory.path,
            packageName: packageName,
            debugTask: ":app:assembleDebug",
            releaseTask: ":app:assembleRelease",
            debugMetadata: "app/build/outputs/apk/debug/output-metadata.json",
            releaseMetadata: "app/build/outputs/apk/release/output-metadata.json",
            mappingDirectory: "app/build/outputs/mapping"
        )
    }

    static func detectHarmony(at directory: URL) -> ProjectProfile? {
        let fm = FileManager.default
        let hasBuildProfile = fm.fileExists(atPath: directory.appendingPathComponent("build-profile.json5").path)
        let hasAppJson = fm.fileExists(atPath: directory.appendingPathComponent("AppScope/app.json5").path)
        guard hasBuildProfile || hasAppJson else { return nil }

        var bundleName = ""
        if let appJson = try? String(contentsOf: directory.appendingPathComponent("AppScope/app.json5"), encoding: .utf8),
           let found = firstCapture(in: appJson, pattern: #""bundleName"\s*:\s*"([^"]+)""#) {
            bundleName = found
        }
        var ability = "EntryAbility"
        if let moduleJson = try? String(contentsOf: directory.appendingPathComponent("entry/src/main/module.json5"), encoding: .utf8),
           let found = firstCapture(in: moduleJson, pattern: #""mainElement"\s*:\s*"([^"]+)""#) {
            ability = found
        }
        return ProjectProfile(
            platform: .harmony,
            name: directory.lastPathComponent,
            path: directory.path,
            packageName: bundleName,
            ability: ability,
            moduleName: "entry@default",
            debugProduct: "default",
            releaseProduct: "default",
            debugHap: "entry/build/default/outputs/default/entry-default-signed.hap",
            releaseHap: "entry/build/default/outputs/default/entry-default-signed.hap"
        )
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

enum ModuleVisibility {
    private static let harmonyKey = "showHarmonyModule"
    private static let buglyKey = "showBuglyModule"

    static var showHarmony: Bool {
        get {
            if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot") { return true }
            if UserDefaults.standard.object(forKey: harmonyKey) != nil {
                return UserDefaults.standard.bool(forKey: harmonyKey)
            }
            return FileManager.default.fileExists(atPath: "/Applications/DevEco-Studio.app")
                || ToolboxConfig.value("HarmonyProject") != nil
        }
        set { UserDefaults.standard.set(newValue, forKey: harmonyKey) }
    }

    static var showBugly: Bool {
        get {
            if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot") { return true }
            if UserDefaults.standard.object(forKey: buglyKey) != nil {
                return UserDefaults.standard.bool(forKey: buglyKey)
            }
            return FileManager.default.fileExists(atPath: ToolboxConfig.buglyConfigURL.path)
        }
        set { UserDefaults.standard.set(newValue, forKey: buglyKey) }
    }
}

// MARK: - 脚本工具

/// 与目录中 `.command` 脚本一一对应的工具。
enum Tool: String, CaseIterable {
    case android = "Android Debug"
    case harmony = "鸿蒙 Debug"
    case gradleCleanup = "清理 Gradle 缓存"
    case cleanup = "清理项目构建产物"
    case screenshot = "手机截图"
    case uploadSymbol = "upload_symbol"

    var scriptName: String { rawValue }

    var title: String {
        switch self {
        case .android: "Android"
        case .harmony: L("鸿蒙", "HarmonyOS")
        case .gradleCleanup: L(rawValue, "Gradle Cache Cleanup")
        case .cleanup: L("清理构建产物", "Artifact Cleanup")
        case .screenshot: L("手机截图", "Screenshot")
        case .uploadSymbol: L("上传符号表", "Upload Symbols")
        }
    }

    var detail: String {
        switch self {
        case .android: L("打包 Android APK", "Build Android APK")
        case .harmony: L("打包鸿蒙 HAP", "Build HarmonyOS HAP")
        case .gradleCleanup: L("预览 Gradle 全局构建缓存，确认后移到废纸篓", "Preview Gradle global build cache and move to Trash after confirmation")
        case .cleanup: L("扫描已配置项目中可重建的构建目录（受 Git 忽略校验保护），确认后移到废纸篓", "Scan rebuildable build directories (protected by Git ignore checks) and move to Trash")
        case .screenshot: L("截取 Android 或鸿蒙手机的当前屏幕，自动复制到剪贴板", "Capture the connected Android or HarmonyOS screen straight to clipboard")
        case .uploadSymbol: L("将指定版本的 mapping 上传到 Bugly", "Upload mapping files for a release version to Bugly")
        }
    }

    var project: String? {
        switch self {
        case .android: ToolboxConfig.value("AndroidProject")
        case .harmony: ToolboxConfig.value("HarmonyProject")
        default: nil
        }
    }

    var symbol: String {
        switch self {
        case .android: "hammer.fill"
        case .harmony: "shippingbox.fill"
        case .gradleCleanup: "externaldrive.fill"
        case .cleanup: "trash.fill"
        case .screenshot: "camera.viewfinder"
        case .uploadSymbol: "arrow.up.doc.fill"
        }
    }

    var tint: NSColor {
        switch self {
        case .android: .systemGreen
        case .harmony: .systemBlue
        case .gradleCleanup: .systemOrange
        case .cleanup: .systemOrange
        case .screenshot: .systemPurple
        case .uploadSymbol: .systemTeal
        }
    }

    /// Release 运行时在界面上显示的名字。
    func displayName(arguments: [String]) -> String {
        if self == .android, arguments == ["--rebuild-channel"] { return L("Android 渠道重打包", "Android Channel Repack") }
        if self == .cleanup, arguments == ["--history"] { return L("盘点历史构建", "History Inventory") }
        if self == .screenshot, arguments == ["--save-last"] { return L("保存上次截图到桌面", "Save Last Screenshot") }
        if AppLanguage.isEnglish {
            let release = arguments.first == "--release"
            switch self {
            case .android: return release ? "Android Release" : "Android Debug"
            case .harmony: return release ? "HarmonyOS Release" : "HarmonyOS Debug"
            case .gradleCleanup: return "Gradle Cache Cleanup"
            case .cleanup: return "Artifact Cleanup"
            case .screenshot: return "Device Screenshot"
            case .uploadSymbol: return "Upload Symbols"
            }
        }
        return arguments.first == "--release" ? rawValue.replacingOccurrences(of: " Debug", with: " Release") : rawValue
    }
}

// MARK: - 页面

enum Page: Int, CaseIterable {
    case build, screenshot, logs, cleanup, upload, settings, cacheCleanup
    case wireless, health

    var title: String {
        switch self {
        case .build: "打包与运行"
        case .screenshot: "手机截图"
        case .logs: "设备日志"
        case .wireless: "无线设备"
        case .health: "健康助手"
        case .cleanup: "清理构建产物"
        case .cacheCleanup: "清理缓存"
        case .upload: "上传符号"
        case .settings: "设置"
        }
    }

    private static let englishTitles: [Page: String] = [
        .build: "Build & Run",
        .screenshot: "Screenshot",
        .logs: "Device Logs",
        .wireless: "Wireless Devices",
        .health: "Wellness",
        .cleanup: "Build Artifacts",
        .cacheCleanup: "Cache Cleanup",
        .upload: "Upload Symbols",
        .settings: "Settings",
    ]

    var localizedTitle: String {
        AppLanguage.isEnglish ? (Self.englishTitles[self] ?? title) : title
    }

    var subtitle: String {
        switch self {
        case .build: "选择平台和包型生成安装包。要安装并启动，请使用顶部运行栏。"
        case .screenshot: "选择设备后截图，图片会自动复制到剪贴板。"
        case .logs: "实时查看 logcat / hilog，支持组合筛选与收藏。"
        case .wireless: "扫描局域网无线调试设备，一键连接或将 USB 设备切换为无线模式。"
        case .health: "20-20-20 护眼、久坐起身减压与喝水打卡，贴合编码与构建节奏。"
        case .cleanup: "释放磁盘空间，移动前会先列出清单等待确认。"
        case .cacheCleanup: "查看可重建缓存的占用空间，确认后移到废纸篓。"
        case .upload: "把混淆 mapping 上传到 Bugly，便于还原崩溃堆栈。"
        case .settings: "开发工具箱的偏好设置。"
        }
    }

    private static let englishSubtitles: [Page: String] = [
        .build: "Pick a platform and build variant. Use the top bar to install and launch on a device.",
        .screenshot: "Pick a connected device to capture its screen directly to your clipboard.",
        .logs: "Stream live logcat / hilog with combined filters and saved bookmarks.",
        .wireless: "Scan LAN wireless debugging devices, connect in one click, or switch USB devices to Wi-Fi.",
        .health: "20-20-20 eye rest, sciatica-friendly stand breaks, and hydration tracking tuned to your coding flow.",
        .cleanup: "Reclaim disk space safely—directories are previewed before moving to Trash.",
        .cacheCleanup: "Inspect rebuildable cache usage and move selected caches to Trash after confirmation.",
        .upload: "Upload obfuscation mapping files to Bugly for crash symbolication.",
        .settings: "Preferences for Developer Toolbox.",
    ]

    var localizedSubtitle: String {
        AppLanguage.isEnglish ? (Self.englishSubtitles[self] ?? subtitle) : subtitle
    }

    var symbol: String {
        switch self {
        case .build: "hammer.fill"
        case .screenshot: "camera.viewfinder"
        case .logs: "list.bullet.rectangle.fill"
        case .wireless: "wifi"
        case .health: "heart.fill"
        case .cleanup: "trash.fill"
        case .cacheCleanup: Tool.gradleCleanup.symbol
        case .upload: "arrow.up.doc.fill"
        case .settings: "gearshape.fill"
        }
    }

    var tint: NSColor {
        switch self {
        case .build: .systemGreen
        case .screenshot: .systemPurple
        case .logs: .systemIndigo
        case .wireless: .systemBlue
        case .health: .systemPink
        case .cleanup: .systemOrange
        case .cacheCleanup: Tool.gradleCleanup.tint
        case .upload: .systemTeal
        case .settings: .systemGray
        }
    }

    static func localizedSection(_ section: String) -> String {
        guard AppLanguage.isEnglish else { return section }
        switch section {
        case "构建与发布": return "BUILD & RELEASE"
        case "设备": return "DEVICES"
        case "健康": return "WELLNESS"
        case "维护": return "MAINTENANCE"
        default: return section
        }
    }

    /// 侧栏排列：分组标题与页面。
    static let sidebarLayout: [(section: String, pages: [Page])] = [
        ("构建与发布", [.build, .upload]),
        ("设备", [.screenshot, .logs, .wireless]),
        ("健康", [.health]),
        ("维护", [.cleanup, .cacheCleanup, .settings]),
    ]
}

// MARK: - 设备

struct Device: Equatable {
    enum Platform: String {
        case android = "Android"
        case harmony = "鸿蒙"

        var tint: NSColor { self == .android ? .systemGreen : .systemBlue }
        var localizedName: String { self == .android ? "Android" : L("鸿蒙", "HarmonyOS") }
    }

    let platform: Platform
    let serial: String
    let label: String

    var isAndroid: Bool { platform == .android }
    var isWireless: Bool { serial.contains(":") || serial.contains("._tcp") }
    var buildTool: Tool { isAndroid ? .android : .harmony }

    init(platform: Platform, serial: String, label: String) {
        self.platform = platform
        self.serial = serial
        self.label = label
    }

    /// 解析 `手机截图.command --list-devices` 的一行：平台\t序列号\t显示名。
    init?(fields: [String]) {
        guard fields.count == 3, let platform = Platform(rawValue: fields[0]) else { return nil }
        self.init(platform: platform, serial: fields[1], label: fields[2])
    }

    func identifies(_ other: Device) -> Bool {
        platform == other.platform && serial == other.serial
    }
}

// MARK: - 进程

enum ToolboxProcesses {
    private static let lock = NSLock()
    private static var active: [ObjectIdentifier: Process] = [:]
    private static var quitting = false

    static func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !quitting else { throw CocoaError(.userCancelled) }
        try process.run()
        active[ObjectIdentifier(process)] = process
    }

    static func finished(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        active.removeValue(forKey: ObjectIdentifier(process))
    }

    static func shutDown() {
        lock.lock()
        quitting = true
        let owned = active.values.filter(\.isRunning).map { process -> pid_t in
            let pid = process.processIdentifier
            return getpgid(pid) == pid ? -pid : pid
        }
        active.removeAll()
        lock.unlock()

        for target in owned { kill(target, SIGTERM) }
        for _ in 0..<20 {
            if !owned.contains(where: { kill($0, 0) == 0 }) { return }
            usleep(25_000)
        }
        for target in owned where kill(target, 0) == 0 { kill(target, SIGKILL) }
    }
}

enum Shell {
    /// 同步执行并返回标准输出；启动失败或退出码非 0 时返回 nil。请在后台线程调用。
    static func capture(_ url: URL, _ arguments: [String]) -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? ToolboxProcesses.start(process)) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        ToolboxProcesses.finished(process)
        return process.terminationStatus == 0 ? data : nil
    }

    /// 同步执行并合并标准输出与错误输出，返回退出码与文本。请在后台线程调用。
    static func run(_ url: URL, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try ToolboxProcesses.start(process)
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        ToolboxProcesses.finished(process)
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// 解析 `pm list packages -U` 输出：包名 -> UID 集合。
    static func packageUIDs(_ listing: Data) -> [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        for line in String(decoding: listing, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first, first.hasPrefix("package:"),
                  let value = fields.first(where: { $0.hasPrefix("uid:") }),
                  let uid = Int(value.dropFirst(4)) else { continue }
            result[String(first.dropFirst(8)), default: []].insert(uid)
        }
        return result
    }
}

// MARK: - 日志筛选

struct LogQuery {
    private static let tokens = try! NSRegularExpression(pattern: #"(?:[^\s"]+|"[^"]*")+"#)
    static let levels = ["verbose": 1, "debug": 2, "info": 3, "warn": 4, "error": 5, "fatal": 6]
    var package = ""
    var tag = ""
    var level = 0
    var words: [String] = []
    var error: String?

    init(_ query: String, android: Bool, configuredPackage: String? = nil) {
        let source = query as NSString
        for match in Self.tokens.matches(in: query, range: NSRange(location: 0, length: source.length)) {
            let token = source.substring(with: match.range).replacingOccurrences(of: "\"", with: "")
            let pair = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else {
                if !token.isEmpty { words.append(token) }
                continue
            }
            let value = String(pair[1])
            switch pair[0].lowercased() {
            case "package":
                if value.lowercased() == "mine" {
                    package = configuredPackage ?? ToolboxConfig.package(android: android) ?? ""
                    if package.isEmpty { error = "请先在 toolbox.local.plist 中填写应用包名。" }
                } else {
                    package = value
                }
            case "tag":
                tag = value
            case "level":
                if let minimum = Self.levels[value.lowercased()] { level = minimum }
                else { error = "级别可用 verbose、debug、info、warn、error 或 fatal。" }
            case "message":
                if !value.isEmpty { words.append(value) }
            default:
                if !token.isEmpty { words.append(token) }
            }
        }
    }
}

struct LogLine {
    private static let header = try! NSRegularExpression(
        pattern: #"^\d{2}-\d{2}\s+\S+\s+(?:(\S+)\s+)?\d+\s+\d+\s+([VDIWEFA])\s+([^:]*):\s?(.*)$"#)
    private static let harmonyHeader = try! NSRegularExpression(
        pattern: #"^\d{2}-\d{2}\s+\S+\s+\d+\s+\d+\s+([DIWEF])\s+[^/\s]+/([^/\s]+)/([^:]*):\s?(.*)$"#)
    private static let priorities = ["V": 1, "D": 2, "I": 3, "W": 4, "E": 5, "F": 6, "A": 6]
    private static let colors: [NSColor] = [.textColor, .secondaryLabelColor, .systemBlue, .systemGreen,
                                            .systemOrange, .systemRed, .systemPurple]

    let raw: String
    var uid: Int?
    var processName = ""
    var level = 0
    var tag = ""
    var message: String
    private var priority = ""

    var color: NSColor { Self.colors[level] }

    init(_ raw: String, android: Bool) {
        self.raw = raw
        message = raw
        let line = raw as NSString
        let header = android ? Self.header : Self.harmonyHeader
        guard let match = header.firstMatch(in: raw, range: NSRange(location: 0, length: line.length)) else { return }
        if android {
            let uidRange = match.range(at: 1)
            if uidRange.location != NSNotFound {
                let token = line.substring(with: uidRange)
                uid = Int(token) ?? ["root": 0, "shell": 2000][token]
            }
        } else {
            processName = line.substring(with: match.range(at: 2))
        }
        priority = line.substring(with: match.range(at: android ? 2 : 1))
        level = Self.priorities[priority] ?? 0
        tag = line.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
        message = line.substring(with: match.range(at: 4))
    }

    func displayText(compact: Bool) -> String {
        guard compact, !priority.isEmpty else { return raw }
        let time = raw.split(maxSplits: 2, whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
        return "\(time) \(priority) \(tag): \(message)"
    }

    func matches(level minimum: Int, uids: Set<Int>?, tag exactTag: String, keyword: String,
                 processPackage: String = "") -> Bool {
        level >= minimum
            && (uids == nil || uid.map { uids?.contains($0) == true } == true)
            // HiLog 每行都带进程名，新 PID 无需额外查询。
            && (processPackage.isEmpty || processName == processPackage || processName.hasPrefix(processPackage + ":"))
            && (exactTag.isEmpty || tag == exactTag)
            && (keyword.isEmpty || message.localizedCaseInsensitiveContains(keyword))
    }

    /// 按完整筛选条件匹配。Android 用 UID 过滤包名，鸿蒙用进程名。
    func matches(_ query: LogQuery, android: Bool, uids: Set<Int>?) -> Bool {
        guard query.error == nil else { return false }
        return matches(level: query.level, uids: android && !query.package.isEmpty ? (uids ?? []) : nil,
                       tag: query.tag, keyword: "", processPackage: android ? "" : query.package)
            && query.words.allSatisfy { message.localizedCaseInsensitiveContains($0) }
    }
}

/// 后台线程写入、主线程定时取出的日志缓冲区，超过上限时丢弃较早的数据。
final class LogInbox {
    private let lock = NSLock()
    private var pending = Data()
    private var skipped = false
    private var status: Int32?
    private let limit = 256 * 1024

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        pending.append(chunk)
        if pending.count > limit {
            skipped = true
            pending = Data(pending.suffix(limit))
        }
    }

    func finish(_ status: Int32) {
        lock.lock()
        defer { lock.unlock() }
        self.status = status
    }

    func drain() -> (Data, Bool, Int32?) {
        lock.lock()
        defer { lock.unlock() }
        let result = (pending, skipped, status)
        pending = Data()
        skipped = false
        return result
    }
}

/// 按起始时间戳过滤历史日志：丢弃早于设备选择时刻的缓存行，进入实时流后零拷贝直通。
struct LogStartFilter {
    private let startTimestamp: String
    private let startMonth: Int
    private var reachedLive = false
    private var pending = Data()
    private var diagnostics = Data()

    init?(since timestamp: String?) {
        guard let timestamp, Self.isValidTimestamp(timestamp),
              let month = Int(timestamp.prefix(2)) else { return nil }
        self.startTimestamp = timestamp
        self.startMonth = month
    }

    static func isValidTimestamp(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 18 else { return false }
        let digitIndices = [0, 1, 3, 4, 6, 7, 9, 10, 12, 13, 15, 16, 17]
        return bytes[2] == 45 && bytes[5] == 32 && bytes[8] == 58 && bytes[11] == 58 && bytes[14] == 46
            && digitIndices.allSatisfy { bytes[$0] >= 48 && bytes[$0] <= 57 }
    }

    static func parseDeviceTimestamp(_ output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: " ")
        if isValidTimestamp(trimmed) { return trimmed }
        if trimmed.count == 14 {
            let candidate = trimmed + ".000"
            if isValidTimestamp(candidate) { return candidate }
        }
        return nil
    }

    static func isLineAtOrAfter(_ line: String, startTimestamp: String, startMonth: Int) -> Bool? {
        guard line.count >= 18 else { return nil }
        let prefix = String(line.prefix(18))
        guard isValidTimestamp(prefix), let lineMonth = Int(prefix.prefix(2)) else { return nil }
        if lineMonth == 1 && startMonth == 12 { return true }
        if lineMonth == 12 && startMonth == 1 { return false }
        return prefix >= startTimestamp
    }

    mutating func filter(_ chunk: Data) -> Data {
        if reachedLive { return chunk }
        pending.append(chunk)
        guard let lastNewline = pending.lastIndex(of: 10) else {
            if pending.count > 256 * 1024 { pending.removeAll(keepingCapacity: true) }
            return Data()
        }
        let complete = pending[...lastNewline]
        pending = Data(pending.suffix(from: lastNewline + 1))

        var output = Data()
        var lineStart = complete.startIndex
        while lineStart < complete.endIndex {
            let lineEnd = complete[lineStart...].firstIndex(of: 10) ?? complete.endIndex
            let lineSlice = complete[lineStart..<lineEnd]
            let nextStart = lineEnd < complete.endIndex ? complete.index(after: lineEnd) : complete.endIndex
            let text = String(decoding: lineSlice, as: UTF8.self)
            if let atOrAfter = Self.isLineAtOrAfter(text, startTimestamp: startTimestamp, startMonth: startMonth) {
                if atOrAfter {
                    reachedLive = true
                    diagnostics.removeAll(keepingCapacity: false)
                    output.append(complete[lineStart..<complete.endIndex])
                    if !pending.isEmpty {
                        output.append(pending)
                        pending.removeAll(keepingCapacity: false)
                    }
                    break
                }
            } else if !text.hasPrefix("--------- beginning of "), diagnostics.count < 16 * 1024 {
                diagnostics.append(complete[lineStart..<nextStart])
            }
            lineStart = nextStart
        }
        return output
    }

    mutating func finishDiagnostics(exitCode: Int32) -> Data {
        guard !reachedLive, exitCode != 0 else { return Data() }
        var result = diagnostics
        if !pending.isEmpty { result.append(pending) }
        return result
    }
}
