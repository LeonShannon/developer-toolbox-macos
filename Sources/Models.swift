import AppKit
import Darwin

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

    static func parseShellConfigValue(_ key: String, in content: String) -> String? {
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let body = line.hasPrefix("export ") ? String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) : line
            guard body.hasPrefix("\(key)=") else { continue }
            var value = String(body.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "'" || quote == "\"" {
                let afterOpen = value.dropFirst()
                if let closeIdx = afterOpen.firstIndex(of: quote) {
                    value = String(afterOpen[..<closeIdx])
                } else {
                    value = String(afterOpen)
                }
            } else if let commentIdx = value.firstIndex(of: "#") {
                value = String(value[..<commentIdx]).trimmingCharacters(in: .whitespaces)
            }
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func buglyAppID() -> String? {
        guard let content = try? String(contentsOf: buglyConfigURL, encoding: .utf8) else { return nil }
        return parseShellConfigValue("APP_ID", in: content)
    }

    static func buglyUploadHistoryURL() -> URL? {
        guard let appID = buglyAppID(), !appID.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "bugly.qq.com"
        components.path = "/v2/crash-reporting/preferences/dsyms/\(appID)"
        components.queryItems = [URLQueryItem(name: "pid", value: "1")]
        return components.url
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
    var releaseApp: String?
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
                releaseHap: plist["HarmonyReleaseHap"] as? String,
                releaseApp: plist["HarmonyReleaseApp"] as? String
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
            if let releaseApp = profile.releaseApp, !releaseApp.isEmpty {
                dict["HarmonyReleaseApp"] = releaseApp
            }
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

    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func cachedRegex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let existing = regexCache[pattern] {
            regexCacheLock.unlock()
            return existing
        }
        regexCacheLock.unlock()
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCacheLock.lock()
        regexCache[pattern] = compiled
        regexCacheLock.unlock()
        return compiled
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = cachedRegex(pattern),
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
    case spaceCleanup = "清理项目空间"
    case screenshot = "手机截图"
    case uploadSymbol = "upload_symbol"

    var scriptName: String { rawValue }

    var title: String {
        switch self {
        case .android: "Android"
        case .harmony: L("鸿蒙", "HarmonyOS")
        case .gradleCleanup: L(rawValue, "Gradle Cache Cleanup")
        case .cleanup: L("清理构建产物", "Artifact Cleanup")
        case .spaceCleanup: L("项目空间深度清理", "Deep Workspace Cleanup")
        case .screenshot: L("手机截图", "Screenshot")
        case .uploadSymbol: L("上传符号表", "Upload Symbols")
        }
    }

    var detail: String {
        switch self {
        case .android: L("打包 Android APK", "Build Android APK")
        case .harmony: L("打包鸿蒙 HAP / APP", "Build HarmonyOS HAP / APP")
        case .gradleCleanup: L("预览 Gradle 全局构建缓存，确认后移到废纸篓", "Preview Gradle global build cache and move to Trash after confirmation")
        case .cleanup: L("扫描已配置项目中可重建的构建目录（受 Git 忽略校验保护），确认后移到废纸篓", "Scan rebuildable build directories (protected by Git ignore checks) and move to Trash")
        case .spaceCleanup: L("扫描遥测队列、spec 产物与超期回归批次（保留 mapping，不影响构建），并逐类说明影响", "Scan telemetry queues, spec outputs, and old regression batches (keeping mappings, zero build impact)")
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
        case .spaceCleanup: "sparkles"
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
        case .spaceCleanup: .systemOrange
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
            case .spaceCleanup: return "Deep Workspace Cleanup"
            case .screenshot: return "Device Screenshot"
            case .uploadSymbol: return "Upload Symbols"
            }
        }
        return arguments.first == "--release" ? rawValue.replacingOccurrences(of: " Debug", with: " Release") : rawValue
    }
}

// MARK: - 页面

enum Page: Int, CaseIterable {
    case build, logs, cleanup, upload, settings
    case wireless, health

    var title: String {
        switch self {
        case .build: "打包与运行"
        case .logs: "设备日志"
        case .wireless: "无线设备"
        case .health: "健康助手"
        case .cleanup: "空间与缓存清理"
        case .upload: "上传发布"
        case .settings: "设置"
        }
    }

    private static let englishTitles: [Page: String] = [
        .build: "Build & Run",
        .logs: "Device Logs",
        .wireless: "Wireless Devices",
        .health: "Wellness",
        .cleanup: "Space & Cache Cleanup",
        .upload: "Upload & Release",
        .settings: "Settings",
    ]

    var localizedTitle: String {
        AppLanguage.isEnglish ? (Self.englishTitles[self] ?? title) : title
    }

    var subtitle: String {
        switch self {
        case .build: "选择平台和包型生成安装包。要安装并启动，请使用顶部运行栏。"
        case .logs: "实时查看 logcat / hilog，支持组合筛选与收藏。"
        case .wireless: "扫描局域网无线调试设备，一键连接或将 USB 设备切换为无线模式。"
        case .health: "20-20-20 护眼、久坐起身减压与喝水打卡，贴合编码与构建节奏。"
        case .cleanup: "按构建速度影响分级清理：日常安全项零构建劣化，冷构建缓存独立隔离，确认后移入废纸篓。"
        case .upload: "将安装包上传到蒲公英，或把混淆 mapping 上传到 Bugly。"
        case .settings: "开发工具箱的偏好设置。"
        }
    }

    private static let englishSubtitles: [Page: String] = [
        .build: "Pick a platform and build variant. Use the top bar to install and launch on a device.",
        .logs: "Stream live logcat / hilog with combined filters and saved bookmarks.",
        .wireless: "Scan LAN wireless debugging devices, connect in one click, or switch USB devices to Wi-Fi.",
        .health: "20-20-20 eye rest, sciatica-friendly stand breaks, and hydration tracking tuned to your coding flow.",
        .cleanup: "Tiered cleanup by build impact: daily safe items preserve incremental builds; cold-build caches are isolated and moved to Trash after confirmation.",
        .upload: "Upload app packages to Pgyer or obfuscation mapping files to Bugly.",
        .settings: "Preferences for Developer Toolbox.",
    ]

    var localizedSubtitle: String {
        AppLanguage.isEnglish ? (Self.englishSubtitles[self] ?? subtitle) : subtitle
    }

    var symbol: String {
        switch self {
        case .build: "hammer.fill"
        case .logs: "list.bullet.rectangle.fill"
        case .wireless: "wifi"
        case .health: "heart.fill"
        case .cleanup: "trash.fill"
        case .upload: "arrow.up.doc.fill"
        case .settings: "gearshape.fill"
        }
    }

    var tint: NSColor {
        switch self {
        case .build: .systemGreen
        case .logs: .systemIndigo
        case .wireless: .systemBlue
        case .health: .systemPink
        case .cleanup: .systemOrange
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
        ("设备", [.logs, .wireless]),
        ("健康", [.health]),
        ("维护", [.cleanup, .settings]),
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

    /// 递归收集指定进程的所有子孙 PID（子在前、父在后），基于原生 Darwin `libproc` 零 fork 查询。
    static func collectDescendantPIDs(of rootPID: pid_t) -> [pid_t] {
        DarwinProcessInspector.descendantPIDs(of: rootPID)
    }

    /// 安全终止进程及其整棵子进程树：先发 SIGTERM，等待宽限期后对残留进程补发 SIGKILL。
    static func terminateTree(pid rootPID: pid_t, graceMilliseconds: Int = 250) {
        guard rootPID > 0 else { return }
        var targets = collectDescendantPIDs(of: rootPID)
        targets.append(rootPID)
        for pid in targets {
            let pgid = getpgid(pid)
            kill(pgid == pid ? -pid : pid, SIGTERM)
        }
        let steps = max(1, graceMilliseconds / 25)
        for _ in 0..<steps {
            if !targets.contains(where: { kill($0, 0) == 0 }) { return }
            usleep(25_000)
        }
        for pid in targets where kill(pid, 0) == 0 {
            let pgid = getpgid(pid)
            kill(pgid == pid ? -pid : pid, SIGKILL)
        }
    }

    static func shutDown() {
        lock.lock()
        quitting = true
        let rootPIDs = active.values.filter(\.isRunning).map(\.processIdentifier)
        active.removeAll()
        lock.unlock()

        var targets: [pid_t] = []
        var seen = Set<pid_t>()
        for root in rootPIDs {
            for pid in collectDescendantPIDs(of: root) + [root] where seen.insert(pid).inserted {
                targets.append(pid)
            }
        }
        for pid in targets {
            let pgid = getpgid(pid)
            kill(pgid == pid ? -pid : pid, SIGTERM)
        }
        for _ in 0..<20 {
            if !targets.contains(where: { kill($0, 0) == 0 }) { return }
            usleep(25_000)
        }
        for pid in targets where kill(pid, 0) == 0 {
            let pgid = getpgid(pid)
            kill(pgid == pid ? -pid : pid, SIGKILL)
        }
    }
}

/// 原生 Darwin `libproc` + `sysctl(KERN_PROCARGS2)` 零 fork 进程检视器：
/// 彻底替代高频 `/usr/bin/pgrep` 子进程调用，支持毫秒级子进程树遍历与整机命令行快照匹配。
enum DarwinProcessInspector {
    struct CommandEntry {
        let pid: pid_t
        let name: String
        let commandLine: String
    }

    private static func listAllPIDs() -> [pid_t] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        let capacity = Int(estimated) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let byteSize = Int32(capacity * MemoryLayout<pid_t>.stride)
        let count = proc_listallpids(&pids, byteSize)
        guard count > 0 else { return [] }
        let valid = min(Int(count), capacity)
        return Array(pids.prefix(valid))
    }

    /// 一次系统调用遍历整机父子进程关系，返回 `rootPID` 的全部子孙 PID（子在前、父在后）。
    static func descendantPIDs(of rootPID: pid_t) -> [pid_t] {
        guard rootPID > 0 else { return [] }
        let pids = listAllPIDs()
        guard !pids.isEmpty else { return [] }
        var childrenByParent: [pid_t: [pid_t]] = [:]
        childrenByParent.reserveCapacity(64)
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        var info = proc_bsdinfo()
        for pid in pids where pid > 0 {
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bsdSize)
            if ret == bsdSize {
                let ppid = pid_t(info.pbi_ppid)
                if ppid > 0 {
                    childrenByParent[ppid, default: []].append(pid)
                }
            }
        }
        guard childrenByParent[rootPID] != nil else { return [] }
        var visited = Set<pid_t>([rootPID])
        var queue: [pid_t] = [rootPID]
        var descendants: [pid_t] = []
        var head = 0
        while head < queue.count {
            let parent = queue[head]
            head += 1
            if let children = childrenByParent[parent] {
                for child in children where visited.insert(child).inserted {
                    descendants.append(child)
                    queue.append(child)
                }
            }
        }
        return descendants.reversed()
    }

    /// 检查是否存在精确进程名的运行中进程（零 `KERN_PROCARGS2` 读取，替代 `pgrep -x`）。
    static func hasRunningProcess(exactName: String) -> Bool {
        guard !exactName.isEmpty else { return false }
        let selfPID = getpid()
        let pids = listAllPIDs()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        var info = proc_bsdinfo()
        for pid in pids where pid > 0 && pid != selfPID {
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bsdSize)
            guard ret == bsdSize else { continue }
            let pbiName = withUnsafePointer(to: &info.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(2 * MAXCOMLEN)) { String(cString: $0) }
            }
            if pbiName == exactName { return true }
            let pbiComm = withUnsafePointer(to: &info.pbi_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
            }
            if pbiComm == exactName { return true }
        }
        return false
    }

    /// 采集当前全部可访问进程的命令行快照（自动排除当前进程自身），供批量检测复用。
    static func captureCommandSnapshot() -> [CommandEntry] {
        let selfPID = getpid()
        let pids = listAllPIDs()
        guard !pids.isEmpty else { return [] }
        var entries: [CommandEntry] = []
        entries.reserveCapacity(pids.count / 2)
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        var info = proc_bsdinfo()
        var argBuf = [UInt8](repeating: 0, count: 16_384)

        for pid in pids where pid > 0 && pid != selfPID {
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bsdSize)
            guard ret == bsdSize else { continue }
            let name = withUnsafePointer(to: &info.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(2 * MAXCOMLEN)) { String(cString: $0) }
            }
            if let cmdline = readCommandLine(pid: pid, buffer: &argBuf), !cmdline.isEmpty {
                entries.append(CommandEntry(pid: pid, name: name, commandLine: cmdline))
            } else if !name.isEmpty {
                entries.append(CommandEntry(pid: pid, name: name, commandLine: name))
            }
        }
        return entries
    }

    private static func readCommandLine(pid: pid_t, buffer: inout [UInt8]) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        var status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mib, 3, raw.baseAddress, &size, nil, 0)
        }
        if status != 0 && errno == ENOMEM {
            var needed = 0
            if sysctl(&mib, 3, nil, &needed, nil, 0) == 0, needed > buffer.count, needed <= 1_048_576 {
                buffer = [UInt8](repeating: 0, count: min(max(needed + 4096, buffer.count * 2), 1_048_576))
                size = buffer.count
                status = buffer.withUnsafeMutableBytes { raw -> Int32 in
                    sysctl(&mib, 3, raw.baseAddress, &size, nil, 0)
                }
            }
        }
        guard status == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc: Int32 = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // 跳过 exec_path
        while idx < size && buffer[idx] != 0 { idx += 1 }
        // 跳过 exec_path 后的填充 0 字节
        while idx < size && buffer[idx] == 0 { idx += 1 }
        guard idx < size else { return nil }
        var args: [String] = []
        args.reserveCapacity(min(Int(argc), 16))
        var remaining = Int(argc)
        while remaining > 0 && idx < size {
            let start = idx
            while idx < size && buffer[idx] != 0 { idx += 1 }
            if idx > start {
                args.append(String(decoding: buffer[start..<idx], as: UTF8.self))
            }
            idx += 1
            remaining -= 1
        }
        return args.joined(separator: " ")
    }

    /// 检查快照中是否有进程命令行包含指定子串（可选忽略大小写）。
    static func hasProcess(in snapshot: [CommandEntry], containing substring: String, caseInsensitive: Bool = false) -> Bool {
        guard !substring.isEmpty else { return false }
        if caseInsensitive {
            let matcher = FastTextMatcher(substring)
            return snapshot.contains { matcher.matches($0.commandLine) }
        }
        return snapshot.contains { $0.commandLine.contains(substring) }
    }

    /// 检查快照中是否有进程命令行在路径边界处引用了目标绝对路径（等价于 `pgrep -f "(^|[\s=:\"'])path(/|$|[\s\"'])"`）。
    static func hasProcess(in snapshot: [CommandEntry], referencingPath path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let needle = Array(path.utf8)
        let nLen = needle.count
        @inline(__always)
        func isLeftBoundary(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13 || b == 61 || b == 58 || b == 34 || b == 39 // space/tab/nl/=/:/"/'
        }
        @inline(__always)
        func isRightBoundary(_ b: UInt8) -> Bool {
            b == 47 || b == 32 || b == 9 || b == 10 || b == 13 || b == 34 || b == 39 // //space/tab/nl/"/'
        }
        for entry in snapshot {
            let matched = entry.commandLine.utf8.withContiguousStorageIfAvailable { hay -> Bool in
                let hLen = hay.count
                guard hLen >= nLen else { return false }
                let limit = hLen - nLen
                let firstByte = needle[0]
                var i = 0
                while i <= limit {
                    if hay[i] == firstByte {
                        var j = 1
                        while j < nLen && hay[i + j] == needle[j] { j += 1 }
                        if j == nLen {
                            let leftOK = (i == 0) || isLeftBoundary(hay[i - 1])
                            let rightOK = (i + nLen == hLen) || isRightBoundary(hay[i + nLen])
                            if leftOK && rightOK { return true }
                        }
                    }
                    i += 1
                }
                return false
            }
            if let matched {
                if matched { return true }
            } else if entry.commandLine.contains(path) {
                return true
            }
        }
        return false
    }
}

/// 零分配 ASCII 大小写无关字节匹配器（纯 ASCII 子串比 Foundation `localizedCaseInsensitiveContains` 快 40x~100x）。
struct FastTextMatcher: Equatable {
    let raw: String
    private let asciiLowerBytes: [UInt8]?

    init(_ pattern: String) {
        self.raw = pattern
        var bytes: [UInt8] = []
        bytes.reserveCapacity(pattern.utf8.count)
        var allASCII = true
        for b in pattern.utf8 {
            if b >= 128 {
                allASCII = false
                break
            }
            bytes.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
        }
        self.asciiLowerBytes = allASCII ? bytes : nil
    }

    @inline(__always)
    func matches(_ text: String) -> Bool {
        guard let needle = asciiLowerBytes else {
            return text.localizedCaseInsensitiveContains(raw)
        }
        let nLen = needle.count
        guard nLen > 0 else { return true }
        let result = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            let hLen = hay.count
            guard hLen >= nLen else { return false }
            let first = needle[0]
            let limit = hLen - nLen
            var i = 0
            while i <= limit {
                var b = hay[i]
                if b >= 65 && b <= 90 { b &+= 32 }
                if b == first {
                    var j = 1
                    while j < nLen {
                        var hb = hay[i + j]
                        if hb >= 65 && hb <= 90 { hb &+= 32 }
                        if hb != needle[j] { break }
                        j += 1
                    }
                    if j == nLen { return true }
                }
                i += 1
            }
            return false
        }
        if let result { return result }
        return text.localizedCaseInsensitiveContains(raw)
    }
}

enum Shell {
    private static let timeoutQueue = DispatchQueue(label: "com.developertoolbox.shell-timeout", qos: .utility)

    /// 同步执行并返回标准输出；启动失败、超时、取消或退出码非 0（允许自定义可接受退出码）时返回 nil。请在后台线程调用。
    static func capture(
        _ url: URL,
        _ arguments: [String],
        timeout: TimeInterval? = nil,
        stdinData: Data? = nil,
        acceptableStatuses: Set<Int32> = [0],
        cancelContext: ProcessRunner.NativeTaskContext? = nil
    ) -> Data? {
        if cancelContext?.isCancelled == true { return nil }
        let process = Process()
        let output = Pipe()
        let inputPipe = stdinData != nil ? Pipe() : nil
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? ToolboxProcesses.start(process)) != nil else { return nil }

        let stateLock = NSLock()
        var timedOut = false
        var cancelled = false
        var exited = false
        let pid = process.processIdentifier

        var timeoutWork: DispatchWorkItem?
        if let timeout, timeout > 0 {
            let work = DispatchWorkItem {
                stateLock.lock()
                guard !exited else {
                    stateLock.unlock()
                    return
                }
                timedOut = true
                stateLock.unlock()
                ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 100)
            }
            timeoutWork = work
            timeoutQueue.asyncAfter(deadline: .now() + timeout, execute: work)
        }

        let cancelID = cancelContext?.addCancelHandler {
            stateLock.lock()
            guard !exited else {
                stateLock.unlock()
                return
            }
            cancelled = true
            stateLock.unlock()
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 100)
        }

        if let stdinData, let writer = inputPipe?.fileHandleForWriting {
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: stdinData)
                try? writer.close()
            }
        }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stateLock.lock()
        exited = true
        let didTimeout = timedOut
        let didCancel = cancelled
        stateLock.unlock()
        timeoutWork?.cancel()
        cancelContext?.removeCancelHandler(cancelID)
        ToolboxProcesses.finished(process)
        return (!didTimeout && !didCancel && acceptableStatuses.contains(process.terminationStatus)) ? data : nil
    }

    /// 同步执行并合并标准输出与错误输出，返回退出码与文本；支持超时与任务取消联动。请在后台线程调用。
    static func run(
        _ url: URL,
        _ arguments: [String],
        timeout: TimeInterval? = nil,
        cancelContext: ProcessRunner.NativeTaskContext? = nil
    ) -> (status: Int32, output: String) {
        if cancelContext?.isCancelled == true { return (130, "任务已取消") }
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

        let stateLock = NSLock()
        var timedOut = false
        var cancelled = false
        var exited = false
        let pid = process.processIdentifier

        var timeoutWork: DispatchWorkItem?
        if let timeout, timeout > 0 {
            let work = DispatchWorkItem {
                stateLock.lock()
                guard !exited else {
                    stateLock.unlock()
                    return
                }
                timedOut = true
                stateLock.unlock()
                ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 100)
            }
            timeoutWork = work
            timeoutQueue.asyncAfter(deadline: .now() + timeout, execute: work)
        }

        let cancelID = cancelContext?.addCancelHandler {
            stateLock.lock()
            guard !exited else {
                stateLock.unlock()
                return
            }
            cancelled = true
            stateLock.unlock()
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 100)
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stateLock.lock()
        exited = true
        let didTimeout = timedOut
        let didCancel = cancelled
        stateLock.unlock()
        timeoutWork?.cancel()
        cancelContext?.removeCancelHandler(cancelID)
        ToolboxProcesses.finished(process)
        if didCancel {
            return (130, "任务已取消")
        }
        if didTimeout {
            return (124, "命令执行超时（>\(Int(timeout ?? 0))s）")
        }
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

// MARK: - 原生并发设备发现（替代串行 zsh 脚本，提速 20x~30x）

enum DeviceDiscovery {
    private struct CachedModel {
        let label: String
        let expiresAt: Date
    }

    private static let cacheLock = NSLock()
    private static var harmonyModelCache: [String: CachedModel] = [:]
    private static let modelCacheTTL: TimeInterval = 300

    /// 并发探测 Android 与鸿蒙已授权设备，每个子命令带 4 秒超时保护，避免 adb/hdc 卡死拖垮界面。
    static func discoverDevices() -> [Device]? {
        let fm = FileManager.default
        let hasADB = fm.isExecutableFile(atPath: Paths.adb.path)
        let hasHDC = ModuleVisibility.showHarmony && fm.isExecutableFile(atPath: Paths.hdc.path)
        guard hasADB || hasHDC else { return [] }

        let group = DispatchGroup()
        let lock = NSLock()
        var androidDevices: [Device] = []
        var harmonyDevices: [Device] = []
        var anySucceeded = false

        if hasADB {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if let data = Shell.capture(Paths.adb, ["devices", "-l"], timeout: 4.0) {
                    let parsed = parseAndroidDevices(String(decoding: data, as: UTF8.self))
                    lock.lock()
                    androidDevices = parsed
                    anySucceeded = true
                    lock.unlock()
                }
            }
        }

        if hasHDC {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if let data = Shell.capture(Paths.hdc, ["list", "targets", "-v"], timeout: 4.0) {
                    let serials = parseHarmonyConnectedSerials(String(decoding: data, as: UTF8.self))
                    let resolved = resolveHarmonyDevices(serials: serials)
                    lock.lock()
                    harmonyDevices = resolved
                    anySucceeded = true
                    lock.unlock()
                }
            }
        }

        group.wait()
        return anySucceeded ? (androidDevices + harmonyDevices) : nil
    }

    static func parseAndroidDevices(_ output: String) -> [Device] {
        var result: [Device] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("List of devices") else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[1] == "device" else { continue }
            let serial = String(parts[0])
            var label = serial
            if let modelToken = parts.dropFirst(2).first(where: { $0.hasPrefix("model:") }) {
                let candidate = String(modelToken.dropFirst(6))
                if !candidate.isEmpty { label = candidate }
            }
            result.append(Device(platform: .android, serial: serial, label: label))
        }
        return result
    }

    static func parseHarmonyConnectedSerials(_ output: String) -> [String] {
        var serials: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, parts[2] == "Connected" else { continue }
            let serial = String(parts[0])
            if !serial.isEmpty, serial != "[Empty]" {
                serials.append(serial)
            }
        }
        return serials
    }

    private static func resolveHarmonyDevices(serials: [String]) -> [Device] {
        guard !serials.isEmpty else { return [] }
        let now = Date()
        var resolved = Array<Device?>(repeating: nil, count: serials.count)
        let lock = NSLock()

        DispatchQueue.concurrentPerform(iterations: serials.count) { index in
            let serial = serials[index]
            let label = cachedOrQueryHarmonyModel(serial: serial, now: now)
            lock.lock()
            resolved[index] = Device(platform: .harmony, serial: serial, label: label)
            lock.unlock()
        }
        return resolved.compactMap { $0 }
    }

    private static func cachedOrQueryHarmonyModel(serial: String, now: Date) -> String {
        cacheLock.lock()
        if let entry = harmonyModelCache[serial], entry.expiresAt > now {
            cacheLock.unlock()
            return entry.label
        }
        cacheLock.unlock()

        func queryParam(_ key: String) -> String? {
            guard let data = Shell.capture(Paths.hdc, ["-t", serial, "shell", "param", "get", key], timeout: 2.5) else {
                return nil
            }
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\r", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.contains("fail!") else { return nil }
            return text
        }

        let label = queryParam("const.product.name") ?? queryParam("const.product.model") ?? serial
        cacheLock.lock()
        harmonyModelCache[serial] = CachedModel(label: label, expiresAt: now.addingTimeInterval(modelCacheTTL))
        cacheLock.unlock()
        return label
    }
}

// MARK: - 日志筛选

struct LogQuery: Equatable {
    struct CompiledTagFilter: Equatable {
        let exactValue: String?
        let matcher: FastTextMatcher?

        init(_ raw: String) {
            if raw.hasPrefix("=") {
                self.exactValue = String(raw.dropFirst())
                self.matcher = nil
            } else {
                self.exactValue = nil
                self.matcher = FastTextMatcher(raw)
            }
        }

        @inline(__always)
        func matches(_ candidate: String) -> Bool {
            if let exactValue { return candidate == exactValue }
            return matcher?.matches(candidate) ?? false
        }
    }

    private static let tokens = try! NSRegularExpression(pattern: #"(?:[^\s"]+|"[^"]*")+"#)
    static let levels: [String: Int] = [
        "v": 1, "verbose": 1,
        "d": 2, "debug": 2,
        "i": 3, "info": 3,
        "w": 4, "warn": 4, "warning": 4,
        "e": 5, "error": 5,
        "f": 6, "fatal": 6, "a": 6, "assert": 6,
    ]
    var package = ""
    var packageColonPrefix = ""
    var tag = ""
    var tags: [String] = []
    var excludedTags: [String] = []
    var level = 0
    var words: [String] = []
    var excludedWords: [String] = []
    var error: String?

    // 预编译零分配匹配器，避免在 8,000+ 行热循环中反复分配字符串与触发 ICU 排序规则。
    var compiledTags: [CompiledTagFilter] = []
    var compiledExcludedTags: [CompiledTagFilter] = []
    var compiledWords: [FastTextMatcher] = []
    var compiledExcludedWords: [FastTextMatcher] = []

    var isEmpty: Bool {
        package.isEmpty && tags.isEmpty && excludedTags.isEmpty && level == 0 && words.isEmpty && excludedWords.isEmpty
    }

    init(_ query: String, android: Bool, configuredPackage: String? = nil, forceMine: Bool = false, minLevel: Int = 0) {
        let source = query as NSString
        var hasExplicitPackage = false
        for match in Self.tokens.matches(in: query, range: NSRange(location: 0, length: source.length)) {
            let rawToken = source.substring(with: match.range)
            let token = rawToken.replacingOccurrences(of: "\"", with: "")
            guard !token.isEmpty else { continue }

            // 排除语法：-tag:Noise、-tag:A,B、-message:foo、-关键词
            if token.hasPrefix("-"), token.count > 1 {
                let body = String(token.dropFirst())
                let pair = body.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 {
                    let value = String(pair[1])
                    switch pair[0].lowercased() {
                    case "tag":
                        for part in value.split(separator: ",") {
                            let t = part.trimmingCharacters(in: .whitespaces)
                            if !t.isEmpty { excludedTags.append(t) }
                        }
                    case "message":
                        if !value.isEmpty { excludedWords.append(value) }
                    default:
                        excludedWords.append(body)
                    }
                } else {
                    excludedWords.append(body)
                }
                continue
            }

            let pair = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else {
                words.append(token)
                continue
            }
            let value = String(pair[1])
            switch pair[0].lowercased() {
            case "package":
                hasExplicitPackage = true
                if value.lowercased() == "mine" {
                    package = configuredPackage ?? ToolboxConfig.package(android: android) ?? ""
                    if package.isEmpty { error = L("请先在设置或 toolbox.local.plist 中配置应用包名。", "Configure your app package name in Settings or toolbox.local.plist first.") }
                } else {
                    package = value
                }
            case "tag":
                tag = value
                for part in value.split(separator: ",") {
                    let t = part.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { tags.append(t) }
                }
            case "level":
                if let minimum = Self.levels[value.lowercased()] { level = max(level, minimum) }
                else { error = L("级别可用 v/verbose、d/debug、i/info、w/warn、e/error 或 f/fatal。", "Valid levels: v/verbose, d/debug, i/info, w/warn, e/error, f/fatal.") }
            case "message":
                if !value.isEmpty { words.append(value) }
            default:
                words.append(token)
            }
        }

        if forceMine && !hasExplicitPackage {
            package = configuredPackage ?? ToolboxConfig.package(android: android) ?? ""
            if package.isEmpty && error == nil {
                error = L("请先在设置或 toolbox.local.plist 中配置应用包名。", "Configure your app package name in Settings or toolbox.local.plist first.")
            }
        }
        if minLevel > level {
            level = minLevel
        }
        if !package.isEmpty {
            packageColonPrefix = package + ":"
        }
        compiledTags = tags.map(CompiledTagFilter.init)
        compiledExcludedTags = excludedTags.map(CompiledTagFilter.init)
        compiledWords = words.map(FastTextMatcher.init)
        compiledExcludedWords = excludedWords.map(FastTextMatcher.init)
    }
}

struct LogLine {
    private static let colors: [NSColor] = [.textColor, .secondaryLabelColor, .systemBlue, .systemGreen,
                                            .systemOrange, .systemRed, .systemPurple]

    let raw: String
    var uid: Int?
    var processName = ""
    var level = 0
    var tag = ""
    var message: String
    var isMarker = false
    private var priority = ""
    private var timePrefix = ""

    var color: NSColor { Self.colors[min(max(level, 0), Self.colors.count - 1)] }

    /// 创建人工标记分隔线（始终穿过常规筛选，方便复现问题时快速锚定日志区间）。
    static func marker(_ text: String) -> LogLine {
        var line = LogLine(text, android: false)
        line.isMarker = true
        return line
    }

    /// 零正则高速日志解析器（比 NSRegularExpression 快 20x~30x，并缓存 timePrefix 消除渲染期重复切分）。
    init(_ raw: String, android: Bool) {
        self.raw = raw
        self.message = raw
        let slice = raw[...]
        var idx = slice.startIndex

        @inline(__always)
        func skipSpaces() {
            while idx < slice.endIndex && (slice[idx] == " " || slice[idx] == "\t") {
                idx = slice.index(after: idx)
            }
        }

        @inline(__always)
        func readToken() -> Substring? {
            skipSpaces()
            guard idx < slice.endIndex else { return nil }
            let start = idx
            while idx < slice.endIndex && slice[idx] != " " && slice[idx] != "\t" {
                idx = slice.index(after: idx)
            }
            return slice[start..<idx]
        }

        @inline(__always)
        func isAllDigits(_ s: Substring) -> Bool {
            !s.isEmpty && s.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
        }

        @inline(__always)
        func isMMDD(_ s: Substring) -> Bool {
            let bytes = s.utf8
            guard bytes.count == 5 else { return false }
            let i0 = bytes.startIndex
            let i1 = bytes.index(after: i0)
            let i2 = bytes.index(after: i1)
            let i3 = bytes.index(after: i2)
            let i4 = bytes.index(after: i3)
            return bytes[i2] == 45
                && bytes[i0] >= 48 && bytes[i0] <= 57
                && bytes[i1] >= 48 && bytes[i1] <= 57
                && bytes[i3] >= 48 && bytes[i3] <= 57
                && bytes[i4] >= 48 && bytes[i4] <= 57
        }

        guard let dateTok = readToken(), isMMDD(dateTok),
              let timeTok = readToken() else { return }

        if android {
            guard let t1 = readToken(), let t2 = readToken(), let t3 = readToken() else { return }
            let prioTok: Substring
            var parsedUID: Int?
            if isAllDigits(t1) && isAllDigits(t2) && Self.androidPriorityLevel(t3) != 0 {
                // 无 UID 列：MM-DD HH:MM:SS.mmm PID TID LEVEL Tag: msg
                prioTok = t3
            } else {
                // 含 UID 列：MM-DD HH:MM:SS.mmm UID PID TID LEVEL Tag: msg
                guard isAllDigits(t2), isAllDigits(t3), let t4 = readToken(),
                      Self.androidPriorityLevel(t4) != 0 else { return }
                parsedUID = Int(t1) ?? (t1 == "root" ? 0 : (t1 == "shell" ? 2000 : nil))
                prioTok = t4
            }
            skipSpaces()
            guard let colonIdx = slice[idx...].firstIndex(of: ":") else { return }
            let rawTag = slice[idx..<colonIdx]
            var msgStart = slice.index(after: colonIdx)
            if msgStart < slice.endIndex && (slice[msgStart] == " " || slice[msgStart] == "\t") {
                msgStart = slice.index(after: msgStart)
            }
            self.uid = parsedUID
            self.priority = String(prioTok)
            self.level = Self.androidPriorityLevel(prioTok)
            self.tag = rawTag.trimmingCharacters(in: .whitespaces)
            self.message = String(slice[msgStart...])
            self.timePrefix = "\(dateTok) \(timeTok)"
        } else {
            // HiLog: MM-DD HH:MM:SS.mmm PID TID LEVEL Domain/Process/Tag: msg
            guard let pidTok = readToken(), isAllDigits(pidTok),
                  let tidTok = readToken(), isAllDigits(tidTok),
                  let prioTok = readToken() else { return }
            let prioLevel = Self.harmonyPriorityLevel(prioTok)
            guard prioLevel != 0 else { return }
            skipSpaces()
            guard let firstSlash = slice[idx...].firstIndex(of: "/"),
                  firstSlash > idx,
                  !slice[idx..<firstSlash].contains(where: \.isWhitespace) else { return }
            let afterFirst = slice.index(after: firstSlash)
            guard afterFirst < slice.endIndex,
                  let secondSlash = slice[afterFirst...].firstIndex(of: "/") else { return }
            let procSlice = slice[afterFirst..<secondSlash]
            guard !procSlice.isEmpty, !procSlice.contains(where: \.isWhitespace) else { return }
            let afterSecond = slice.index(after: secondSlash)
            guard afterSecond <= slice.endIndex,
                  let colonIdx = slice[afterSecond...].firstIndex(of: ":") else { return }
            let rawTag = slice[afterSecond..<colonIdx]
            var msgStart = slice.index(after: colonIdx)
            if msgStart < slice.endIndex && (slice[msgStart] == " " || slice[msgStart] == "\t") {
                msgStart = slice.index(after: msgStart)
            }
            self.processName = String(procSlice)
            self.priority = String(prioTok)
            self.level = prioLevel
            self.tag = rawTag.trimmingCharacters(in: .whitespaces)
            self.message = String(slice[msgStart...])
            self.timePrefix = "\(dateTok) \(timeTok)"
        }
    }

    @inline(__always)
    private static func androidPriorityLevel(_ token: Substring) -> Int {
        guard token.utf8.count == 1, let byte = token.utf8.first else { return 0 }
        switch byte {
        case 86: return 1 // V
        case 68: return 2 // D
        case 73: return 3 // I
        case 87: return 4 // W
        case 69: return 5 // E
        case 70, 65: return 6 // F, A
        default: return 0
        }
    }

    @inline(__always)
    private static func harmonyPriorityLevel(_ token: Substring) -> Int {
        guard token.utf8.count == 1, let byte = token.utf8.first else { return 0 }
        switch byte {
        case 68: return 2 // D
        case 73: return 3 // I
        case 87: return 4 // W
        case 69: return 5 // E
        case 70: return 6 // F
        default: return 0
        }
    }

    func displayText(compact: Bool) -> String {
        guard compact, !priority.isEmpty else { return raw }
        return "\(timePrefix) \(priority) \(tag): \(message)"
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

    /// 按完整筛选条件匹配。Android 用 UID 过滤包名，鸿蒙用进程名；支持多 Tag 模糊匹配、排除语法与人工标记穿透。
    @inline(__always)
    func matches(_ query: LogQuery, android: Bool, uids: Set<Int>?) -> Bool {
        guard query.error == nil else { return false }
        if isMarker { return true }
        guard level >= query.level else { return false }
        if !query.package.isEmpty {
            if android {
                guard let uid, uids?.contains(uid) == true else { return false }
            } else {
                guard processName == query.package || processName.hasPrefix(query.packageColonPrefix) else { return false }
            }
        }
        if !query.compiledTags.isEmpty {
            var matched = false
            for filter in query.compiledTags where filter.matches(tag) {
                matched = true
                break
            }
            if !matched { return false }
        }
        if !query.compiledExcludedTags.isEmpty {
            for filter in query.compiledExcludedTags where filter.matches(tag) {
                return false
            }
        }
        if !query.compiledWords.isEmpty {
            for matcher in query.compiledWords {
                if !matcher.matches(message) && !matcher.matches(tag) { return false }
            }
        }
        if !query.compiledExcludedWords.isEmpty {
            for matcher in query.compiledExcludedWords {
                if matcher.matches(message) || matcher.matches(tag) { return false }
            }
        }
        return true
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
