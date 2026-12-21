import CryptoKit
import Darwin
import Foundation

/// 原生 Swift 并发清理与历史产物盘点引擎：
/// 替代 App 内的 Python / Shell 清理脚本调用，消除解释器冷启动与逐目录 `du` 子进程开销，
/// 并完整保留 Git 忽略反向校验、符号链接拦截、SHA256 目录快照复核与移入废纸篓安全护栏。
enum CleanupEngine {
    static let defaultProjectDays = 21
    static let androidCacheRoots = [".kotlin/errors", ".gradle/configuration-cache"]
    static let harmonyCacheRoots = [".hvigor/cache", ".hvigor/project_caches"]

    struct ProjectSpec {
        let name: String
        let root: URL
        let relativeRoots: [String]
    }

    struct TreeSnapshot: Equatable {
        let digest: Data
        let sizeBytes: UInt64
        let newestMtimeNs: Int64
    }

    struct CandidateItem {
        let relative: String
        let snapshot: TreeSnapshot?
        let sizeBytes: UInt64
    }

    struct SkippedItem {
        let relative: String
        let sizeBytes: UInt64
        let reason: String
    }

    struct ParsedOptions {
        var preview = false
        var confirmStdin = false
        var history = false
        var cacheScope: String?
        var days: Int?
    }

    // MARK: - 入口调度

    static func run(tool: Tool, arguments: [String], name: String, runner: ProcessRunner) {
        let commandDesc = "native://\(tool.scriptName) " + arguments.joined(separator: " ")
        let needsConfirmation = arguments.contains("--confirm-stdin")
        let configURL = ToolboxConfig.activeConfigURL

        runner.runNativeTask(name: name, commandLine: commandDesc, needsConfirmation: needsConfirmation) { ctx in
            switch tool {
            case .gradleCleanup:
                return runGradleCleanup(arguments: arguments, ctx: ctx)
            case .cleanup:
                return runProjectCleanup(arguments: arguments, configURL: configURL, ctx: ctx)
            default:
                ctx.emit("不支持的原生清理工具：\(tool.scriptName)\n", isError: true)
                return 1
            }
        }
    }

    // MARK: - 大小格式化

    static func formatSize(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if bytes >= 1024 * 1024 * 1024 {
            return String(format: "%.2f GiB", value / Double(1024 * 1024 * 1024))
        }
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MiB", value / Double(1024 * 1024))
        }
        if bytes >= 1024 {
            return String(format: "%.1f KiB", value / 1024.0)
        }
        return "\(bytes) B"
    }

    private static func padLeft(_ text: String, width: Int) -> String {
        if text.count >= width { return text }
        return String(repeating: " ", count: width - text.count) + text
    }

    // MARK: - POSIX 快速磁盘遍历与状态快照

    /// 检测路径本身或任一祖先路径是否为符号链接。
    static func hasSymlinkInChain(_ url: URL) -> Bool {
        var current = url.standardizedFileURL
        while true {
            var st = stat()
            if lstat(current.path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    return true
                }
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return false
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func isNonSymlinkDirectory(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func mtimeNanoseconds(_ st: stat) -> Int64 {
        Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    private static func ctimeNanoseconds(_ st: stat) -> Int64 {
        Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
    }

    /// 统计单个文件或目录树的实际磁盘占用（与 `du -sk` 口径一致：按 `st_blocks * 512` 统计，硬链接按 dev+ino 去重）。
    static func diskUsageBytes(at rootPath: String, isCancelled: () -> Bool = { false }) -> UInt64 {
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else { return 0 }
        let rootType = rootStat.st_mode & S_IFMT
        if rootType != S_IFDIR {
            return UInt64(max(0, rootStat.st_blocks)) * 512
        }

        struct DevIno: Hashable {
            let dev: dev_t
            let ino: ino_t
        }

        var seenHardLinks = Set<DevIno>()
        var totalBlocks: UInt64 = UInt64(max(0, rootStat.st_blocks))
        var pending = [rootPath]
        pending.reserveCapacity(128)

        while let dirPath = pending.popLast() {
            if isCancelled() { return totalBlocks * 512 }
            guard let dir = opendir(dirPath) else { continue }
            defer { closedir(dir) }

            while let entryPtr = readdir(dir) {
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                let childPath = dirPath + "/" + name
                var st = stat()
                guard lstat(childPath, &st) == 0 else { continue }
                let ftype = st.st_mode & S_IFMT
                if ftype == S_IFDIR {
                    totalBlocks &+= UInt64(max(0, st.st_blocks))
                    pending.append(childPath)
                } else {
                    if st.st_nlink > 1 {
                        let key = DevIno(dev: st.st_dev, ino: st.st_ino)
                        if !seenHardLinks.insert(key).inserted { continue }
                    }
                    totalBlocks &+= UInt64(max(0, st.st_blocks))
                }
            }
        }
        return totalBlocks * 512
    }

    /// 流式扫描目录大小、最新修改时间，并可选计算确定性 SHA256 状态快照，用于清理前复核。
    static func inspectTreeState(
        project: URL,
        relative: String,
        protectedSample: String?,
        snapshot: Bool,
        isCancelled: () -> Bool = { false }
    ) -> (snapshot: TreeSnapshot?, sizeBytes: UInt64, newestMtimeNs: Int64, skipReason: String?) {
        let root = project.appendingPathComponent(relative)
        if hasSymlinkInChain(root) {
            return (nil, 0, 0, "路径包含符号链接")
        }
        var rootStat = stat()
        guard lstat(root.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return (nil, 0, 0, "目录不存在")
        }
        if let protectedSample {
            return (nil, 0, 0, "含未被 Git 忽略的文件（如 \(protectedSample)）")
        }

        var hasher = snapshot ? SHA256() : nil
        if snapshot {
            var header = "D:\(rootStat.st_dev):\(rootStat.st_ino):\(rootStat.st_mode):\(mtimeNanoseconds(rootStat))\0"
            header.withUTF8 { hasher?.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }

        var pending: [(absPath: String, relPrefix: String)] = [(root.path, "")]
        pending.reserveCapacity(128)
        var sizeBytes: UInt64 = 0
        var fileCount = 0
        var newestMtimeNs: Int64 = 0

        while let (currentAbs, currentRel) = pending.popLast() {
            if isCancelled() {
                return (nil, sizeBytes, newestMtimeNs, "任务已取消")
            }
            guard let dir = opendir(currentAbs) else {
                return (nil, 0, 0, "扫描期间目录发生变化")
            }
            var names: [String] = []
            while let entryPtr = readdir(dir) {
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                names.append(name)
            }
            closedir(dir)

            if snapshot {
                names.sort()
            }

            for name in names {
                let childAbs = currentAbs + "/" + name
                let childRel = currentRel.isEmpty ? name : currentRel + "/" + name
                var st = stat()
                guard lstat(childAbs, &st) == 0 else {
                    return (nil, 0, 0, "扫描期间目录发生变化")
                }
                let ftype = st.st_mode & S_IFMT
                let mtimeNs = mtimeNanoseconds(st)
                if ftype == S_IFDIR {
                    pending.append((childAbs, childRel))
                } else if ftype == S_IFREG || ftype == S_IFLNK {
                    fileCount += 1
                    if ftype == S_IFREG {
                        sizeBytes &+= UInt64(max(0, st.st_size))
                    }
                    if mtimeNs > newestMtimeNs {
                        newestMtimeNs = mtimeNs
                    }
                } else {
                    return (nil, sizeBytes, newestMtimeNs, "包含特殊设备/管道文件")
                }

                if snapshot {
                    var record = "\(childRel):\(st.st_dev):\(st.st_ino):\(st.st_mode):\(st.st_size):\(mtimeNs):\(ctimeNanoseconds(st))\0"
                    record.withUTF8 { hasher?.update(bufferPointer: UnsafeRawBufferPointer($0)) }
                }
            }
        }

        if fileCount == 0 {
            return (nil, 0, 0, "目录为空")
        }
        let digest = hasher.map { Data($0.finalize()) } ?? Data()
        return (TreeSnapshot(digest: digest, sizeBytes: sizeBytes, newestMtimeNs: newestMtimeNs), sizeBytes, newestMtimeNs, nil)
    }

    // MARK: - 配置解析与校验

    private static func parseArguments(_ arguments: [String]) throws -> ParsedOptions {
        var opts = ParsedOptions()
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--preview":
                opts.preview = true
            case "--confirm-stdin":
                opts.confirmStdin = true
            case "--history":
                opts.history = true
            case "--cache":
                guard i + 1 < arguments.count else { throw CleanupError.message("--cache 缺少参数值。") }
                i += 1
                let scope = arguments[i]
                guard ["all", "codex", "opencode", "android", "harmony"].contains(scope) else {
                    throw CleanupError.message("不支持的 --cache 范围：\(scope)")
                }
                opts.cacheScope = scope
            case "--days":
                guard i + 1 < arguments.count, let value = Int(arguments[i + 1]) else {
                    throw CleanupError.message("--days 需要整数参数。")
                }
                guard value >= 0 else { throw CleanupError.message("--days 不能为负数。") }
                i += 1
                opts.days = value
            default:
                throw CleanupError.message("不支持的参数：\(arg)")
            }
            i += 1
        }
        if opts.history && opts.cacheScope != nil {
            throw CleanupError.message("--history 和 --cache 不能一起使用。")
        }
        return opts
    }

    private static func loadPlistDictionary(from url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return [:]
        }
        return values
    }

    private static func validatedProjectURL(_ rawPath: String, keyName: String) throws -> URL {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let components = expanded.split(separator: "/")
        guard expanded.hasPrefix("/"),
              !components.contains(".."),
              expanded != "/" else {
            throw CleanupError.message("\(keyName)Project 必须指向具体项目的绝对路径。")
        }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    private static func validatedRelativeRoots(_ rawRoots: Any?, keyLabel: String) throws -> [String] {
        guard let list = rawRoots as? [String] else {
            if rawRoots == nil { return [] }
            throw CleanupError.message("\(keyLabel) 必须是项目内的相对目录列表。")
        }
        var seen = Set<String>()
        var result: [String] = []
        for root in list {
            let parts = root.split(separator: "/")
            guard !root.isEmpty,
                  !root.hasPrefix("/"),
                  !parts.isEmpty,
                  !parts.contains(where: { $0 == "." || $0 == ".." || $0 == ".git" }) else {
                throw CleanupError.message("\(keyLabel) 必须是项目内的相对目录列表。")
            }
            if seen.insert(root).inserted {
                result.append(root)
            }
        }
        return result
    }

    private static func configuredProjects(configURL: URL, mode: String, selected: String? = nil) throws -> [ProjectSpec] {
        let values = loadPlistDictionary(from: configURL)
        guard !values.isEmpty else { return [] }
        var specs: [ProjectSpec] = []

        for name in ["Android", "Harmony", "Extra"] {
            guard let location = values["\(name)Project"] as? String, !location.isEmpty else { continue }
            let project = try validatedProjectURL(location, keyName: name)
            let roots: [String]

            if mode == "Cache" {
                if selected == "Android" {
                    if name == "Harmony" { continue }
                    if name == "Extra", !androidCacheRoots.contains(where: { isRealDirectory(project.appendingPathComponent($0)) }) {
                        continue
                    }
                    roots = androidCacheRoots
                } else if selected == "Harmony" {
                    if name == "Android" { continue }
                    if name == "Extra", !harmonyCacheRoots.contains(where: { isRealDirectory(project.appendingPathComponent($0)) }) {
                        continue
                    }
                    roots = harmonyCacheRoots
                } else {
                    if name == "Android" {
                        roots = androidCacheRoots
                    } else if name == "Harmony" {
                        roots = harmonyCacheRoots
                    } else {
                        roots = (androidCacheRoots + harmonyCacheRoots).filter { isRealDirectory(project.appendingPathComponent($0)) }
                    }
                }
            } else {
                if let selected, name != selected { continue }
                roots = try validatedRelativeRoots(values["\(name)\(mode)Directories"], keyLabel: "\(name)\(mode)Directories")
            }

            if !roots.isEmpty {
                specs.append(ProjectSpec(name: name, root: project, relativeRoots: roots))
            }
        }
        return specs
    }

    private static func agentCaches(scope: String) -> [ProjectSpec] {
        let home = Paths.home
        if scope == "opencode" {
            let envHome = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? ""
            let cacheHome: URL
            if envHome.hasPrefix("/"), envHome != "/", !envHome.split(separator: "/").contains("..") {
                cacheHome = URL(fileURLWithPath: envHome, isDirectory: true)
            } else {
                cacheHome = home.appendingPathComponent(".cache", isDirectory: true)
            }
            return [ProjectSpec(name: "OpenCode", root: cacheHome, relativeRoots: ["opencode"])]
        }

        if scope == "codex" {
            let root = home.appendingPathComponent("Library/Application Support/Codex", isDirectory: true)
            var profiles = ["", "Default", "codex-browser-app"]
            let partitions = root.appendingPathComponent("Default/Partitions", isDirectory: true)
            if isNonSymlinkDirectory(partitions), let dir = opendir(partitions.path) {
                var partitionNames: [String] = []
                while let entryPtr = readdir(dir) {
                    let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." { continue }
                    let child = partitions.appendingPathComponent(name)
                    if isNonSymlinkDirectory(child) {
                        partitionNames.append(name)
                    }
                }
                closedir(dir)
                for pName in partitionNames.sorted() {
                    profiles.append("Default/Partitions/\(pName)")
                }
            }
            let caches = [
                "Cache", "Code Cache", "GPUCache",
                "DawnGraphiteCache", "DawnWebGPUCache",
                "GraphiteDawnCache", "GPUPersistentCache",
            ]
            var seen = Set<String>()
            var roots: [String] = []
            for profile in profiles {
                for cache in caches {
                    let rel = profile.isEmpty ? cache : "\(profile)/\(cache)"
                    if seen.insert(rel).inserted {
                        roots.append(rel)
                    }
                }
            }
            return [ProjectSpec(name: "Codex", root: root, relativeRoots: roots)]
        }

        return []
    }

    // MARK: - Git 反向忽略校验

    private static func unignoredSamplesByRoot(project: URL, roots: [String], isCancelled: () -> Bool = { false }) throws -> [String: String] {
        if isCancelled() { return [:] }
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        let topResult = Shell.run(gitURL, ["-C", project.path, "rev-parse", "--show-toplevel"], timeout: 10.0)
        guard topResult.status == 0 else {
            throw CleanupError.message("无法校验 Git 仓库：\(project.path)")
        }
        let topPath = topResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTop = URL(fileURLWithPath: topPath).resolvingSymlinksInPath().standardizedFileURL
        let resolvedProject = project.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedTop == resolvedProject else {
            throw CleanupError.message("项目路径必须是 Git 工作树根目录：\(project.path)")
        }

        var protected: [String: String] = [:]
        let flagSets: [[String]] = [["--cached"], ["--others", "--exclude-standard"]]
        for flags in flagSets {
            if isCancelled() { return protected }
            guard let data = Shell.capture(gitURL, ["-C", project.path, "ls-files", "-z"] + flags + ["--"] + roots, timeout: 15.0) else {
                throw CleanupError.message("git ls-files 执行失败：\(project.path)")
            }
            for chunk in data.split(separator: 0) where !chunk.isEmpty {
                let rel = String(decoding: chunk, as: UTF8.self)
                for candidate in roots {
                    let trimmed = candidate.hasSuffix("/") ? String(candidate.dropLast()) : candidate
                    if rel == trimmed || rel.hasPrefix(trimmed + "/") {
                        if protected[candidate] == nil {
                            protected[candidate] = rel
                        }
                    }
                }
            }
        }
        return protected
    }

    private static func runningProcessWarning(scope: String?) -> String? {
        guard let scope else { return nil }
        let map: [String: (pattern: String, label: String)] = [
            "codex": ("Codex", "Codex"),
            "opencode": ("opencode", "OpenCode"),
            "android": ("GradleDaemon", "Gradle 守护进程"),
            "harmony": ("hvigor", "Hvigor 构建进程"),
        ]
        guard let target = map[scope] else { return nil }
        let result = Shell.run(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-f", target.pattern], timeout: 5.0)
        if result.status == 0 {
            return "检测到 \(target.label) 正在运行，建议先退出后再清理。"
        }
        return nil
    }

    // MARK: - 并发扫描候选目录

    private static func scanCacheCandidates(
        project: URL,
        roots: [String],
        days: Int,
        requireGit: Bool,
        snapshot: Bool,
        isCancelled: @escaping () -> Bool
    ) throws -> (candidates: [CandidateItem], skipped: [SkippedItem]) {
        let existing = roots.filter { isRealDirectory(project.appendingPathComponent($0)) }
        if existing.isEmpty { return ([], []) }

        let protected = requireGit ? try unignoredSamplesByRoot(project: project, roots: existing, isCancelled: isCancelled) : [:]
        let nowNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let cutoffNs: Int64? = days > 0 ? nowNs - Int64(days) * 86_400 * 1_000_000_000 : nil

        // 对候选目录并发遍历，按原顺序收集结果。
        var results = Array<(relative: String, snap: TreeSnapshot?, size: UInt64, newestNs: Int64, reason: String?)?>(
            repeating: nil,
            count: existing.count
        )
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: existing.count) { idx in
            if isCancelled() { return }
            let relative = existing[idx]
            let state = inspectTreeState(
                project: project,
                relative: relative,
                protectedSample: protected[relative],
                snapshot: snapshot,
                isCancelled: isCancelled
            )
            lock.lock()
            results[idx] = (relative, state.snapshot, state.sizeBytes, state.newestMtimeNs, state.skipReason)
            lock.unlock()
        }

        var candidates: [CandidateItem] = []
        var skipped: [SkippedItem] = []
        for entry in results {
            guard let entry else { continue }
            if entry.snap == nil {
                if let reason = entry.reason, reason != "目录为空", reason != "任务已取消" {
                    skipped.append(SkippedItem(relative: entry.relative, sizeBytes: entry.size, reason: reason))
                }
                continue
            }
            if let cutoffNs, entry.newestNs >= cutoffNs {
                let ageDays = max(0.0, Double(nowNs - entry.newestNs) / Double(86_400 * 1_000_000_000))
                let reason = String(format: "%.1f 天前修改，未满 %d 天", ageDays, days)
                skipped.append(SkippedItem(relative: entry.relative, sizeBytes: entry.size, reason: reason))
                continue
            }
            candidates.append(CandidateItem(relative: entry.relative, snapshot: entry.snap, sizeBytes: entry.size))
        }
        return (candidates, skipped)
    }

    // MARK: - 历史构建产物盘点（并发替代 du -sk）

    private static func previewHistory(projects: [ProjectSpec], ctx: ProcessRunner.NativeTaskContext) {
        for spec in projects {
            if ctx.isCancelled { return }
            ctx.emit("\(spec.name)  ·  \(spec.root.path)\n")
            guard isRealDirectory(spec.root) else {
                ctx.emit("  项目目录不存在或无权访问。\n")
                continue
            }

            // 收集待统计条目，保持排序顺序，然后并发统计每个条目的磁盘占用。
            var itemsToMeasure: [(url: URL, displayRelative: String)] = []
            for relative in spec.relativeRoots {
                let root = spec.root.appendingPathComponent(relative)
                if hasSymlinkInChain(root) || !isRealDirectory(root) { continue }
                guard let dir = opendir(root.path) else { continue }
                var names: [String] = []
                while let entryPtr = readdir(dir) {
                    let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name.hasPrefix(".") { continue }
                    names.append(name)
                }
                closedir(dir)

                for name in names.sorted() {
                    let itemURL = root.appendingPathComponent(name)
                    var st = stat()
                    guard lstat(itemURL.path, &st) == 0 else { continue }
                    let ftype = st.st_mode & S_IFMT
                    guard ftype == S_IFDIR || ftype == S_IFREG else { continue }
                    let displayRel = relative.hasSuffix("/") ? "\(relative)\(name)" : "\(relative)/\(name)"
                    itemsToMeasure.append((itemURL, displayRel))
                }
            }

            var sizes = Array<UInt64>(repeating: 0, count: itemsToMeasure.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: itemsToMeasure.count) { idx in
                if ctx.isCancelled { return }
                let bytes = diskUsageBytes(at: itemsToMeasure[idx].url.path, isCancelled: { ctx.isCancelled })
                lock.lock()
                sizes[idx] = bytes
                lock.unlock()
            }

            if ctx.isCancelled { return }
            var found = false
            for idx in itemsToMeasure.indices {
                let kib = (sizes[idx] + 1023) / 1024
                if kib == 0 { continue }
                let sizeText = padLeft(formatSize(kib * 1024), width: 12)
                ctx.emit("  \(sizeText)  \(itemsToMeasure[idx].displayRelative)\n")
                found = true
            }
            if !found {
                ctx.emit("  未发现占用磁盘空间的历史产物。\n")
            }
        }
        ctx.emit("清单包含当前输出。核对对应版本的安装包、符号表及验收记录后再处理。\n")
    }

    // MARK: - 日常清理总览（多区块并发扫描）

    private static func previewAllCaches(configURL: URL, projectDays: Int, ctx: ProcessRunner.NativeTaskContext) throws {
        struct SectionDef {
            let title: String
            let projects: [ProjectSpec]
            let requireGit: Bool
        }
        let sections: [SectionDef] = [
            SectionDef(title: "Codex", projects: agentCaches(scope: "codex"), requireGit: false),
            SectionDef(title: "OpenCode", projects: agentCaches(scope: "opencode"), requireGit: false),
            SectionDef(title: "Android 项目", projects: try configuredProjects(configURL: configURL, mode: "Cache", selected: "Android"), requireGit: true),
            SectionDef(title: "鸿蒙项目", projects: try configuredProjects(configURL: configURL, mode: "Cache", selected: "Harmony"), requireGit: true),
        ]

        struct SectionResult {
            let output: String
            let bytes: UInt64
            let groups: Int
        }

        var results = Array<SectionResult?>(repeating: nil, count: sections.count)
        let lock = NSLock()

        DispatchQueue.concurrentPerform(iterations: sections.count) { idx in
            if ctx.isCancelled { return }
            let section = sections[idx]
            if section.projects.isEmpty {
                lock.lock()
                results[idx] = SectionResult(output: "\(section.title)：未配置\n", bytes: 0, groups: 0)
                lock.unlock()
                return
            }

            var sectionBytes: UInt64 = 0
            var sectionGroups = 0
            var details: [String] = []
            for spec in section.projects {
                if ctx.isCancelled { return }
                guard isRealDirectory(spec.root) else { continue }
                do {
                    let (candidates, skipped) = try scanCacheCandidates(
                        project: spec.root,
                        roots: spec.relativeRoots,
                        days: section.requireGit ? projectDays : 0,
                        requireGit: section.requireGit,
                        snapshot: false,
                        isCancelled: { ctx.isCancelled }
                    )
                    for item in candidates {
                        let label = section.projects.count > 1 ? "\(spec.name)/\(item.relative)" : item.relative
                        details.append("  \(padLeft(formatSize(item.sizeBytes), width: 10))  \(label)")
                        sectionBytes &+= item.sizeBytes
                        sectionGroups += 1
                    }
                    for item in skipped {
                        let label = section.projects.count > 1 ? "\(spec.name)/\(item.relative)" : item.relative
                        let sizeHint = item.sizeBytes > 0 ? "（\(formatSize(item.sizeBytes))）" : ""
                        details.append("  [跳过] \(label)\(sizeHint)：\(item.reason)")
                    }
                } catch {
                    details.append("  无法扫描 \(spec.name)：\(error.localizedDescription)")
                }
            }

            var text = ""
            if sectionGroups == 0 && details.isEmpty {
                text = "\(section.title)：无可清理缓存\n"
            } else {
                text = "\(section.title)：\(sectionGroups) 组，共 \(formatSize(sectionBytes))\n"
                for line in details {
                    text += "\(line)\n"
                }
            }
            lock.lock()
            results[idx] = SectionResult(output: text, bytes: sectionBytes, groups: sectionGroups)
            lock.unlock()
        }

        if ctx.isCancelled { return }
        var grandTotal: UInt64 = 0
        var grandGroups = 0
        for result in results {
            guard let result else { continue }
            ctx.emit(result.output)
            grandTotal &+= result.bytes
            grandGroups += result.groups
        }
        ctx.emit("\n日常清理合计：\(grandGroups) 组，预计可释放约 \(formatSize(grandTotal))。\n")
        ctx.emit("影响说明：以上均为可重建缓存（Codex/OpenCode 需退出后清理，下次启动会重新生成；项目缓存移走后仅首次构建变慢，不影响源码与安装包）。\n")
        ctx.emit("Gradle 全局构建缓存单独预览，仅在磁盘紧张时手动清理。\n")
    }

    private static func emitImpactNote(scope: String?, ctx: ProcessRunner.NativeTaskContext) {
        switch scope {
        case "codex":
            ctx.emit("影响说明：[仅影响首次启动速度 · 可重建] 清理 Codex 浏览器/渲染缓存，不影响会话与配置；请先完全退出 Codex。\n")
        case "opencode":
            ctx.emit("影响说明：[仅影响首次启动速度 · 可重建] 清理 OpenCode 本地缓存，下次启动自动重建；请先退出 OpenCode。\n")
        case "android":
            ctx.emit("影响说明：[仅影响下次构建速度 · 可重建] 清理 .kotlin/errors 与 .gradle/configuration-cache，下次编译需重新配置任务，不影响源码与安装包。\n")
        case "harmony":
            ctx.emit("影响说明：[仅影响下次构建速度 · 可重建] 清理 .hvigor/cache 与 project_caches，下次编译会退化为冷构建（必要时需重新 Sync），不影响源码与产物。\n")
        default:
            ctx.emit("影响说明：[仅影响下次构建速度 · 可完全重建] 仅清理各模块 intermediates/generated/kotlin/kspCaches/tmp 等中间态（不含安装包、渠道包与 mapping），下次编译会退化为冷构建，IDE 可能短暂重新索引。\n")
        }
    }

    // MARK: - 主流程：项目构建产物 / 缓存清理

    private static func runProjectCleanup(arguments: [String], configURL: URL, ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        do {
            let opts = try parseArguments(arguments)
            let projectDays = opts.days ?? defaultProjectDays

            if opts.cacheScope == "all" {
                guard opts.preview else {
                    throw CleanupError.message("--cache all 仅支持 --preview 模式。")
                }
                try previewAllCaches(configURL: configURL, projectDays: projectDays, ctx: ctx)
                return ctx.isCancelled ? 130 : 0
            }

            let projectCacheMap = ["android": "Android", "harmony": "Harmony"]
            let projectCache = opts.cacheScope.flatMap { projectCacheMap[$0] }
            let agentCache = opts.cacheScope != nil && projectCache == nil

            let projects: [ProjectSpec]
            if let scope = opts.cacheScope, agentCache {
                projects = agentCaches(scope: scope)
            } else if let projectCache {
                projects = try configuredProjects(configURL: configURL, mode: "Cache", selected: projectCache)
            } else {
                projects = try configuredProjects(configURL: configURL, mode: opts.history ? "History" : "Cleanup")
            }

            if projects.isEmpty {
                if let projectCache {
                    ctx.emit("请在 toolbox.local.plist 中配置 \(projectCache)Project。\n")
                } else {
                    ctx.emit("请在 toolbox.local.plist 中配置项目路径和对应的目录列表。\n")
                }
                return 0
            }

            if opts.history {
                previewHistory(projects: projects, ctx: ctx)
                return ctx.isCancelled ? 130 : 0
            }

            let days = agentCache ? 0 : projectDays
            let needSnapshot = !opts.preview
            var plan: [(projectName: String, projectRoot: URL, relative: String, snapshot: TreeSnapshot)] = []
            var totalBytes: UInt64 = 0
            var totalSkippedBytes: UInt64 = 0
            var totalSkippedCount = 0

            for spec in projects {
                if ctx.isCancelled { return 130 }
                guard isRealDirectory(spec.root) else {
                    ctx.emit("找不到或无权访问项目，跳过 \(spec.name)。\n")
                    continue
                }
                do {
                    let (candidates, skipped) = try scanCacheCandidates(
                        project: spec.root,
                        roots: spec.relativeRoots,
                        days: days,
                        requireGit: !agentCache,
                        snapshot: needSnapshot,
                        isCancelled: { ctx.isCancelled }
                    )
                    if ctx.isCancelled { return 130 }
                    let suffix = opts.cacheScope != nil ? " · \(spec.root.path)" : ""
                    ctx.emit("\(spec.name)：\(candidates.count) 组\(suffix)\n")
                    for item in candidates {
                        ctx.emit("  \(padLeft(formatSize(item.sizeBytes), width: 10))  \(item.relative)\n")
                        totalBytes &+= item.sizeBytes
                        if let snap = item.snapshot {
                            plan.append((spec.name, spec.root, item.relative, snap))
                        }
                    }
                    for item in skipped {
                        let sizeHint = item.sizeBytes > 0 ? "（\(formatSize(item.sizeBytes))）" : ""
                        ctx.emit("  [跳过] \(item.relative)\(sizeHint)：\(item.reason)\n")
                        totalSkippedBytes &+= item.sizeBytes
                        totalSkippedCount += 1
                    }
                } catch {
                    ctx.emit("无法扫描 \(spec.name)：\(error.localizedDescription)\n")
                }
            }

            if plan.isEmpty {
                if totalSkippedCount > 0 {
                    ctx.emit("没有符合条件的目录（另有 \(totalSkippedCount) 组共 \(formatSize(totalSkippedBytes)) 因条件限制被跳过）。\n")
                } else {
                    ctx.emit("没有符合条件的目录。\n")
                }
                return 0
            }

            ctx.emit("共 \(plan.count) 组，文件大小约 \(formatSize(totalBytes))。\n")
            emitImpactNote(scope: opts.cacheScope, ctx: ctx)
            if opts.preview {
                return 0
            }

            if let warning = runningProcessWarning(scope: opts.cacheScope) {
                ctx.emit("提示：\(warning)\n")
            }
            if agentCache {
                ctx.emit("请完全退出对应的 Agent 工具及其后台进程。下次启动可能需要重新生成或下载缓存。\n")
            } else {
                ctx.emit("请先结束相关项目正在运行的构建和 IDE 同步。移动后下次构建可能变慢。\n")
            }

            guard opts.confirmStdin else {
                ctx.emit("没有交互终端，本次仅预览。\n")
                return 0
            }

            let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 移到废纸篓，直接回车取消：\n")
            if ctx.isCancelled { return 130 }
            guard confirmed else {
                ctx.emit("已取消。\n")
                return 0
            }

            let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            guard isNonSymlinkDirectory(trash) else {
                throw CleanupError.message("无法使用废纸篓：\(trash.path)")
            }

            var batchURL: URL?
            var moved = 0
            let groupedByProject = Dictionary(grouping: plan, by: \.projectName)
            let orderedNames = projects.map(\.name)

            for projectName in orderedNames {
                guard let entries = groupedByProject[projectName], let firstRoot = entries.first?.projectRoot else { continue }
                let roots = entries.map(\.relative)
                let protected = agentCache ? [:] : try unignoredSamplesByRoot(project: firstRoot, roots: roots, isCancelled: { ctx.isCancelled })

                for entry in entries {
                    if ctx.isCancelled { return 130 }
                    let current = inspectTreeState(
                        project: entry.projectRoot,
                        relative: entry.relative,
                        protectedSample: protected[entry.relative],
                        snapshot: true,
                        isCancelled: { ctx.isCancelled }
                    )
                    guard current.snapshot == entry.snapshot else {
                        ctx.emit("扫描后有变化，跳过 \(entry.projectName)/\(entry.relative)\n")
                        continue
                    }

                    if batchURL == nil {
                        let prefix = opts.cacheScope != nil ? "\(entry.projectName)-缓存-" : "项目构建产物-"
                        let created = try createTempDirectory(prefix: prefix, in: trash)
                        batchURL = created
                        ctx.emit("废纸篓批次：\(created.lastPathComponent)。\n")
                    }
                    guard let batch = batchURL else { continue }
                    let source = entry.projectRoot.appendingPathComponent(entry.relative)
                    let destination = batch.appendingPathComponent(entry.projectName).appendingPathComponent(entry.relative)
                    do {
                        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if rename(source.path, destination.path) != 0 {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        moved += 1
                    } catch {
                        ctx.emit("移动失败：\(source.path)（\(error.localizedDescription)）\n")
                    }
                }
            }

            ctx.emit("已移动 \(moved)/\(plan.count) 组。清空对应的废纸篓批次后才会释放空间。\n")
            return 0
        } catch {
            ctx.emit("清理停止：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    // MARK: - 原生 Gradle 全局缓存清理

    private static func runGradleCleanup(arguments: [String], ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        var preview = false
        var confirmStdin = false
        for arg in arguments {
            switch arg {
            case "--preview": preview = true
            case "--confirm-stdin": confirmStdin = true
            default:
                ctx.emit("不支持的参数：\(arg)\n", isError: true)
                return 2
            }
        }
        let envGradle = ProcessInfo.processInfo.environment["GRADLE_USER_HOME"] ?? ""
        let gradleHome = envGradle.isEmpty ? Paths.home.appendingPathComponent(".gradle").path : envGradle
        let cacheURL = URL(fileURLWithPath: gradleHome, isDirectory: true)
            .appendingPathComponent("caches/build-cache-1", isDirectory: true)

        var st = stat()
        guard lstat(cacheURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            ctx.emit("找不到可清理的构建缓存：\(cacheURL.path)\n")
            return 0
        }

        // 检查目录是否为空
        guard let dir = opendir(cacheURL.path) else {
            ctx.emit("无法读取缓存目录：\(cacheURL.path)\n", isError: true)
            return 1
        }
        var hasEntries = false
        while let entryPtr = readdir(dir) {
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                hasEntries = true
                break
            }
        }
        closedir(dir)

        guard hasEntries else {
            ctx.emit("构建缓存目录为空：\(cacheURL.path)\n")
            return 0
        }

        let identity = "\(st.st_dev):\(st.st_ino):\(st.st_mtimespec.tv_sec):\(st.st_ctimespec.tv_sec)"
        let bytes = diskUsageBytes(at: cacheURL.path, isCancelled: { ctx.isCancelled })
        if ctx.isCancelled { return 130 }
        ctx.emit("\(formatSize(bytes))\t\(cacheURL.path)\n")
        ctx.emit("影响说明：[仅影响跨分支/首次构建速度 · 可重建] 清理 Gradle 全局任务输出缓存，不影响已下载的依赖库（jars/poms）与源码；移走后下次构建无法命中本地缓存，会明显变慢。\n")

        if preview {
            return 0
        }

        ctx.emit("请先结束正在运行的 Gradle 构建和 IDE 同步。移动后，下次构建可能变慢。\n")
        guard confirmStdin else {
            ctx.emit("没有交互终端，本次仅预览。\n")
            return 0
        }

        let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 移到废纸篓，直接回车取消：\n")
        if ctx.isCancelled { return 130 }
        guard confirmed else {
            ctx.emit("已取消。\n")
            return 0
        }

        var checkStat = stat()
        guard lstat(cacheURL.path, &checkStat) == 0,
              (checkStat.st_mode & S_IFMT) == S_IFDIR,
              "\(checkStat.st_dev):\(checkStat.st_ino):\(checkStat.st_mtimespec.tv_sec):\(checkStat.st_ctimespec.tv_sec)" == identity else {
            ctx.emit("缓存目录有变化，请重新预览。\n", isError: true)
            return 1
        }

        let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
        var trashStat = stat()
        guard lstat(trash.path, &trashStat) == 0, (trashStat.st_mode & S_IFMT) == S_IFDIR else {
            ctx.emit("无法使用废纸篓：\(trash.path)\n", isError: true)
            return 1
        }
        guard trashStat.st_dev == checkStat.st_dev else {
            ctx.emit("缓存和废纸篓位于不同磁盘。\n", isError: true)
            return 1
        }

        do {
            let batch = try createTempDirectory(prefix: "Gradle-build-cache.", in: trash)
            let dest = batch.appendingPathComponent(cacheURL.lastPathComponent)
            if rename(cacheURL.path, dest.path) != 0 {
                try? FileManager.default.removeItem(at: batch)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            ctx.emit("已移到废纸篓：\(batch.path)\n清空对应的废纸篓批次后才会释放空间。\n")
            return 0
        } catch {
            ctx.emit("移动失败：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    private static func createTempDirectory(prefix: String, in parent: URL) throws -> URL {
        let template = parent.appendingPathComponent(prefix + "XXXXXXXX").path
        var buffer = Array(template.utf8CString)
        guard let created = mkdtemp(&buffer) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return URL(fileURLWithPath: String(cString: created), isDirectory: true)
    }

    private enum CleanupError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    // MARK: - 单元自检

    static func runUnitSelfTest() -> Bool {
        // 1. 大小格式化检查
        guard formatSize(512) == "512 B",
              formatSize(2048) == "2.0 KiB",
              formatSize(3 * 1024 * 1024) == "3.0 MiB",
              formatSize(2 * 1024 * 1024 * 1024) == "2.00 GiB" else {
            return false
        }

        // 2. 临时目录扫描、SHA256 快照复核、符号链接拦截与磁盘占用检查
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-cleanup-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        do {
            let buildDir = tempBase.appendingPathComponent("app/build", isDirectory: true)
            try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
            let sampleFile = buildDir.appendingPathComponent("sample.bin")
            try Data(repeating: 0xAB, count: 4096).write(to: sampleFile)

            let first = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            guard let snap1 = first.snapshot,
                  first.sizeBytes == 4096,
                  first.skipReason == nil,
                  diskUsageBytes(at: buildDir.path) >= 4096 else {
                return false
            }

            // 相同状态下快照必须一致
            let second = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            guard second.snapshot == snap1 else { return false }

            // 修改文件后快照必须发生变化，防止误删变更后的目录
            try Data(repeating: 0xCD, count: 8192).write(to: sampleFile)
            let third = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            guard let snap3 = third.snapshot, snap3 != snap1, third.sizeBytes == 8192 else {
                return false
            }

            // 未忽略文件保护检查
            let guarded = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: "app/build/tracked.txt", snapshot: true)
            guard guarded.snapshot == nil, guarded.skipReason?.contains("tracked.txt") == true else {
                return false
            }

            // 符号链接拦截检查
            let linkDir = tempBase.appendingPathComponent("link-build")
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: buildDir)
            let linked = inspectTreeState(project: tempBase, relative: "link-build", protectedSample: nil, snapshot: true)
            guard linked.snapshot == nil, linked.skipReason == "路径包含符号链接" else {
                return false
            }

            // 空目录检查
            let emptyDir = tempBase.appendingPathComponent("empty-build", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            let emptyResult = inspectTreeState(project: tempBase, relative: "empty-build", protectedSample: nil, snapshot: false)
            guard emptyResult.snapshot == nil, emptyResult.skipReason == "目录为空" else {
                return false
            }

            // 参数与路径校验检查
            let parsed = try parseArguments(["--preview", "--cache", "all", "--days", "7"])
            guard parsed.preview, parsed.cacheScope == "all", parsed.days == 7 else { return false }
            guard (try? parseArguments(["--history", "--cache", "codex"])) == nil,
                  (try? parseArguments(["--days", "-1"])) == nil,
                  (try? validatedRelativeRoots(["../escape"], keyLabel: "Test")) == nil,
                  (try? validatedRelativeRoots([".git/objects"], keyLabel: "Test")) == nil,
                  (try? validatedRelativeRoots(["/abs/path"], keyLabel: "Test")) == nil else {
                return false
            }
        } catch {
            return false
        }

        return true
    }
}
