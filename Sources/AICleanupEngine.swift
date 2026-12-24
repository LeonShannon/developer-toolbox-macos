import CryptoKit
import Darwin
import Foundation

/// AI 空间专项清理、本机清理历史与合规安全护栏（纯原生 Swift 净室实现）：
/// - 覆盖 AI CLI 历史会话（24h 活跃保护）、Agent Git Worktree（严格安全锁）、本地大模型台账（Ollama 引用计数孤儿 Blob 回收）与 Skills 目录只读体检；
/// - 全部清理严格限定在 `$HOME` 白名单子目录内，经过符号链接拦截与右滑确认，且一律移入废纸篓，绝不触碰凭据、配置、Memory 或云盘同步目录。
enum AICleanupEngine {
    static let defaultSessionDays = 30
    static let activeSessionProtectionSeconds: TimeInterval = 24 * 60 * 60

    // MARK: - 合规安全护栏与敏感参数脱敏

    private static let protectedHomeRelativePrefixes: [String] = [
        ".ssh",
        "Library/Keychains",
        "Library/CloudStorage",
        "Library/Mobile Documents",
        "Library/Mail",
        "Library/Messages",
        "Pictures",
        "Desktop",
        "Documents",
        "Downloads",
    ]

    private static let protectedFileNames: Set<String> = [
        "settings.json",
        "settings.local.json",
        "auth.json",
        "credentials.json",
        "config.toml",
        "CLAUDE.md",
        "AGENTS.md",
        ".env",
        ".env.local",
    ]

    /// 校验目标路径严格位于用户主目录内且路径链中无符号链接，且不命中高敏受保护目录或凭据文件。
    static func isSafeUserTarget(_ url: URL, home: URL = Paths.home) -> Bool {
        let normalizedHome = home.standardizedFileURL.path
        let normalizedTarget = url.standardizedFileURL.path
        guard normalizedTarget.hasPrefix(normalizedHome + "/"),
              normalizedTarget != normalizedHome,
              !CleanupEngine.hasSymlinkInChain(url) else {
            return false
        }
        let relative = String(normalizedTarget.dropFirst(normalizedHome.count + 1))
        for prefix in protectedHomeRelativePrefixes {
            if relative == prefix || relative.hasPrefix(prefix + "/") {
                return false
            }
        }
        if protectedFileNames.contains(url.lastPathComponent) {
            return false
        }
        return true
    }

    private static let redactionURLRegex = try! NSRegularExpression(pattern: #"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+):([^/\s@]+)@"#, options: [])
    private static let redactionBearerRegex = try! NSRegularExpression(pattern: #"(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, options: [])
    private static let redactionEnvRegex = try! NSRegularExpression(pattern: #"(?i)\b([A-Z0-9_]*(?:API_KEY|SECRET|TOKEN|PASSWORD|PASSWD|AUTH)[A-Z0-9_]*)=([^\s"'`]+)"#, options: [])
    private static let redactionFlagRegex = try! NSRegularExpression(pattern: #"(?i)(--?(?:api[-_]?key|token|secret|password)\s+)([^\s"'`]+)"#, options: [])
    private static let redactionPrefixRegex = try! NSRegularExpression(pattern: #"\b(sk-[A-Za-z0-9_-]{12,}|ghp_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{20,})\b"#, options: [])

    private static let bearerFastMatcher = FastTextMatcher("bearer")
    private static let flagFastMatchers: [FastTextMatcher] = [
        FastTextMatcher("key"), FastTextMatcher("token"), FastTextMatcher("secret"), FastTextMatcher("password"),
    ]

    /// 对进程命令行或日志片段中的密钥、Token 与 URL 账号密码做强制脱敏，防止凭据泄露。
    static func redactSensitiveText(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var text = raw
        if text.contains("://") && text.contains("@") {
            let range = NSRange(location: 0, length: text.utf16.count)
            text = redactionURLRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1***:***@")
        }
        if bearerFastMatcher.matches(text) {
            let range = NSRange(location: 0, length: text.utf16.count)
            text = redactionBearerRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1***")
        }
        if text.contains("=") {
            let range = NSRange(location: 0, length: text.utf16.count)
            text = redactionEnvRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1=***")
        }
        if text.contains("-") && flagFastMatchers.contains(where: { $0.matches(text) }) {
            let range = NSRange(location: 0, length: text.utf16.count)
            text = redactionFlagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1***")
        }
        if text.contains("sk-") || text.contains("ghp_") || text.contains("AIza") {
            let range = NSRange(location: 0, length: text.utf16.count)
            text = redactionPrefixRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "***")
        }
        return text
    }


    // MARK: - 本机清理历史与反弹检测（纯本地 JSON，保留 1 年，无遥测）

    struct CleanHistoryRecord: Codable {
        let scope: String
        let timestamp: TimeInterval
        let movedBytes: UInt64
        let movedCount: Int
    }

    enum CleanHistoryStore {
        private static let maxAgeSeconds: TimeInterval = 365 * 24 * 60 * 60
        private static let reboundWindowSeconds: TimeInterval = 14 * 24 * 60 * 60
        private static let lock = NSLock()

        static var defaultURL: URL {
            ToolboxConfig.supportDirectory.appendingPathComponent("clean-history.json")
        }

        static func load(from url: URL = defaultURL) -> [CleanHistoryRecord] {
            lock.lock()
            defer { lock.unlock() }
            guard let data = try? Data(contentsOf: url),
                  let records = try? JSONDecoder().decode([CleanHistoryRecord].self, from: data) else {
                return []
            }
            return records
        }

        static func record(
            scope: String,
            movedBytes: UInt64,
            movedCount: Int,
            now: Date = Date(),
            url: URL = defaultURL
        ) {
            guard movedBytes > 0 || movedCount > 0 else { return }
            lock.lock()
            defer { lock.unlock() }
            var records: [CleanHistoryRecord] = []
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([CleanHistoryRecord].self, from: data) {
                records = decoded
            }
            let cutoff = now.timeIntervalSince1970 - maxAgeSeconds
            records = records.filter { $0.timestamp >= cutoff }
            records.append(CleanHistoryRecord(
                scope: scope,
                timestamp: now.timeIntervalSince1970,
                movedBytes: movedBytes,
                movedCount: movedCount
            ))
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(records)
                try data.write(to: url, options: .atomic)
            } catch {
                AppLog.write("clean-history save failed: \(error.localizedDescription)", category: .app)
            }
        }

        static func reboundHint(
            scope: String,
            currentBytes: UInt64,
            now: Date = Date(),
            url: URL = defaultURL
        ) -> String? {
            let records = load(from: url)
            guard let last = records.last(where: { $0.scope == scope }) else { return nil }
            let elapsed = max(0, now.timeIntervalSince1970 - last.timestamp)
            let days = Int(elapsed / 86_400)
            let whenText: String
            if days == 0 {
                whenText = L("今天", "today")
            } else {
                whenText = L("\(days) 天前", "\(days)d ago")
            }
            let sizeText = CleanupEngine.formatSize(last.movedBytes)
            if elapsed <= reboundWindowSeconds,
               last.movedBytes > 0,
               currentBytes >= UInt64(Double(last.movedBytes) * 0.8) {
                return L(
                    "清理记录：上次于 \(whenText) 清理 \(sizeText)，两周内又长回来了。",
                    "History: cleaned \(sizeText) \(whenText); regrew within 2 weeks."
                )
            }
            return L(
                "清理记录：上次于 \(whenText) 清理 \(sizeText)。",
                "History: last cleaned \(sizeText) \(whenText)."
            )
        }
    }

    // MARK: - 统一调度入口（--ai <sessions|worktrees|models|skills>）

    static func run(arguments: [String], configURL: URL, ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        var mode: String?
        var preview = false
        var confirmStdin = false
        var days: Int?

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--ai":
                guard i + 1 < arguments.count else {
                    ctx.emit("缺少 --ai 子命令参数。\n", isError: true)
                    return 2
                }
                i += 1
                mode = arguments[i]
            case "--preview":
                preview = true
            case "--confirm-stdin":
                confirmStdin = true
            case "--days":
                guard i + 1 < arguments.count, let val = Int(arguments[i + 1]), val >= 0 else {
                    ctx.emit("--days 需要非负整数参数。\n", isError: true)
                    return 2
                }
                i += 1
                days = val
            default:
                ctx.emit("不支持的参数：\(arg)\n", isError: true)
                return 2
            }
            i += 1
        }

        switch mode {
        case "sessions":
            return runSessionsCleanup(days: days ?? defaultSessionDays, preview: preview, confirmStdin: confirmStdin, ctx: ctx)
        case "worktrees":
            return runWorktreesCleanup(configURL: configURL, preview: preview, confirmStdin: confirmStdin, ctx: ctx)
        case "models":
            return runModelsLedgerAndOrphanCleanup(preview: preview, confirmStdin: confirmStdin, ctx: ctx)
        case "skills":
            return runSkillsAudit(ctx: ctx)
        default:
            ctx.emit("不支持的 AI 清理模式：\(mode ?? "nil")。\n", isError: true)
            return 2
        }
    }

    // MARK: - O(1) 动态探测：本机是否存在 AI 空间条目

    static func hasAnyAISessions(home: URL = Paths.home) -> Bool {
        let roots = [
            home.appendingPathComponent(".claude/projects", isDirectory: true),
            home.appendingPathComponent(".codex/sessions", isDirectory: true),
            home.appendingPathComponent(".local/share/opencode/storage/session", isDirectory: true),
        ]
        return roots.contains { CleanupEngine.hasNonEmptyDirectory($0) }
    }

    static func hasAnyLocalModels(home: URL = Paths.home) -> Bool {
        let roots = [
            home.appendingPathComponent(".ollama/models/manifests", isDirectory: true),
            home.appendingPathComponent(".ollama/models/blobs", isDirectory: true),
            home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true),
            home.appendingPathComponent(".cache/lm-studio/models", isDirectory: true),
            home.appendingPathComponent(".lmstudio/models", isDirectory: true),
            home.appendingPathComponent("Library/Caches/llama.cpp", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Jan/data/models", isDirectory: true),
            home.appendingPathComponent("jan/models", isDirectory: true),
            home.appendingPathComponent("ComfyUI/models", isDirectory: true),
        ]
        return roots.contains { CleanupEngine.hasNonEmptyDirectory($0) }
    }

    static func hasAnySkillRoots(home: URL = Paths.home) -> Bool {
        let roots = skillRoots(home: home).map(\.url)
        return roots.contains { CleanupEngine.hasNonEmptyDirectory($0) }
    }

    // MARK: - 1. AI 历史会话清理（24 小时活跃保护 + 仅移入废纸篓）

    struct SessionCandidate {
        let toolName: String
        let url: URL
        let displayLabel: String
        let sizeBytes: UInt64
        let modifiedAt: Date
    }

    struct SessionScanResult {
        var candidates: [SessionCandidate] = []
        var activeProtectedCount: Int = 0
        var activeProtectedBytes: UInt64 = 0
        var recentSkippedCount: Int = 0
        var recentSkippedBytes: UInt64 = 0
    }

    static func scanAISessions(
        days: Int,
        home: URL = Paths.home,
        now: Date = Date(),
        isCancelled: () -> Bool = { false }
    ) -> SessionScanResult {
        var result = SessionScanResult()
        let activeCutoffSec = Int(now.addingTimeInterval(-activeSessionProtectionSeconds).timeIntervalSince1970)
        let retentionCutoffSec = Int(now.addingTimeInterval(-TimeInterval(max(1, days)) * 86_400).timeIntervalSince1970)

        let bufferSize = 128 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME)
        attrList.fileattr = UInt32(ATTR_FILE_ALLOCSIZE)

        func recordRegularFile(toolName: String, absPath: String, displayLabel: String, size: UInt64, mtimeSec: Int) {
            guard size > 0 else { return }
            // 强制 24 小时活跃保护：永不勾选最近 24 小时内修改的会话
            if mtimeSec >= activeCutoffSec {
                result.activeProtectedCount += 1
                result.activeProtectedBytes &+= size
                return
            }
            if mtimeSec >= retentionCutoffSec {
                result.recentSkippedCount += 1
                result.recentSkippedBytes &+= size
                return
            }
            result.candidates.append(SessionCandidate(
                toolName: toolName,
                url: URL(fileURLWithPath: absPath),
                displayLabel: displayLabel,
                sizeBytes: size,
                modifiedAt: Date(timeIntervalSince1970: TimeInterval(mtimeSec))
            ))
        }

        /// 单趟 APFS `getattrlistbulk` 扫描（`O_NOFOLLOW` 拒绝任何符号链接，根目录一次性 `isSafeUserTarget` 校验）。
        func scanTreeBulk(
            root: URL,
            toolName: String,
            extSuffix: String,
            maxDepth: Int?,
            skipHiddenTopDirs: Bool
        ) {
            guard isSafeUserTarget(root, home: home), CleanupEngine.isNonSymlinkDirectory(root) else { return }
            var pending: [(absPath: String, relPrefix: String, depth: Int)] = [(root.path, "", 0)]
            pending.reserveCapacity(64)

            while let (dirPath, relPrefix, depth) = pending.popLast() {
                if isCancelled() { return }
                let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if fd >= 0 {
                    var usedBulk = true
                    var batches = 0
                    while true {
                        if isCancelled() {
                            close(fd)
                            return
                        }
                        let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
                        if count == 0 { break }
                        if count < 0 {
                            if batches == 0 { usedBulk = false }
                            break
                        }
                        batches += 1
                        var cursor = rawBuffer
                        for _ in 0..<Int(count) {
                            let entryLen = cursor.loadUnaligned(as: UInt32.self)
                            if entryLen == 0 { break }
                            var field = cursor.advanced(by: MemoryLayout<UInt32>.size)
                            let returned = field.loadUnaligned(as: attribute_set_t.self)
                            field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                            var namePtr: UnsafeMutablePointer<CChar>?
                            if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                                let ref = field.loadUnaligned(as: attrreference_t.self)
                                namePtr = field.advanced(by: Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                                field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                            }
                            var objType: UInt32 = 0
                            if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                                objType = field.loadUnaligned(as: fsobj_type_t.self)
                                field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                            }
                            var mtimeSec = 0
                            if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                                let ts = field.loadUnaligned(as: timespec.self)
                                mtimeSec = ts.tv_sec
                                field = field.advanced(by: MemoryLayout<timespec>.size)
                            }
                            var allocSize: Int64 = 0
                            if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                                allocSize = field.loadUnaligned(as: off_t.self)
                            }

                            if let namePtr {
                                let name = String(cString: namePtr)
                                if name != "." && name != ".." {
                                    if objType == UInt32(VDIR.rawValue) {
                                        let canDescend = maxDepth.map { depth < $0 } ?? true
                                        if canDescend && !(skipHiddenTopDirs && depth == 0 && name.hasPrefix(".")) {
                                            let nextRel = relPrefix.isEmpty ? name : relPrefix + "/" + name
                                            pending.append((dirPath + "/" + name, nextRel, depth + 1))
                                        }
                                    } else if objType == UInt32(VREG.rawValue) {
                                        let depthAllowed = maxDepth.map { depth == $0 } ?? true
                                        if depthAllowed && name.count > extSuffix.count && name.hasSuffix(extSuffix) && !protectedFileNames.contains(name) {
                                            let label = relPrefix.isEmpty ? name : relPrefix + "/" + name
                                            recordRegularFile(
                                                toolName: toolName,
                                                absPath: dirPath + "/" + name,
                                                displayLabel: label,
                                                size: UInt64(max(0, allocSize)),
                                                mtimeSec: mtimeSec
                                            )
                                        }
                                    }
                                }
                            }
                            cursor = cursor.advanced(by: Int(entryLen))
                        }
                    }
                    close(fd)
                    if usedBulk { continue }
                }

                // 非 APFS 回退路径（绝不跟随符号链接）
                guard let dir = opendir(dirPath) else { continue }
                defer { closedir(dir) }
                while let entryPtr = readdir(dir) {
                    if isCancelled() { return }
                    let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if name == "." || name == ".." { continue }
                    let childPath = dirPath + "/" + name
                    var st = stat()
                    guard lstat(childPath, &st) == 0 else { continue }
                    let ftype = st.st_mode & S_IFMT
                    if ftype == S_IFDIR {
                        let canDescend = maxDepth.map { depth < $0 } ?? true
                        if canDescend && !(skipHiddenTopDirs && depth == 0 && name.hasPrefix(".")) {
                            let nextRel = relPrefix.isEmpty ? name : relPrefix + "/" + name
                            pending.append((childPath, nextRel, depth + 1))
                        }
                    } else if ftype == S_IFREG {
                        let depthAllowed = maxDepth.map { depth == $0 } ?? true
                        if depthAllowed && name.count > extSuffix.count && name.hasSuffix(extSuffix) && !protectedFileNames.contains(name) {
                            let label = relPrefix.isEmpty ? name : relPrefix + "/" + name
                            recordRegularFile(
                                toolName: toolName,
                                absPath: childPath,
                                displayLabel: label,
                                size: UInt64(max(0, st.st_blocks)) * 512,
                                mtimeSec: st.st_mtimespec.tv_sec
                            )
                        }
                    }
                }
            }
        }

        // 1) Claude Code: ~/.claude/projects/<project>/*.jsonl
        scanTreeBulk(
            root: home.appendingPathComponent(".claude/projects", isDirectory: true),
            toolName: "Claude Code",
            extSuffix: ".jsonl",
            maxDepth: 1,
            skipHiddenTopDirs: true
        )

        // 2) Codex CLI: ~/.codex/sessions/<YYYY>/<MM>/<DD>/*.jsonl
        scanTreeBulk(
            root: home.appendingPathComponent(".codex/sessions", isDirectory: true),
            toolName: "Codex CLI",
            extSuffix: ".jsonl",
            maxDepth: nil,
            skipHiddenTopDirs: false
        )

        // 3) OpenCode: ~/.local/share/opencode/storage/session/**/*.json
        scanTreeBulk(
            root: home.appendingPathComponent(".local/share/opencode/storage/session", isDirectory: true),
            toolName: "OpenCode",
            extSuffix: ".json",
            maxDepth: nil,
            skipHiddenTopDirs: false
        )

        result.candidates.sort { $0.sizeBytes > $1.sizeBytes }
        return result
    }

    private static func runSessionsCleanup(
        days: Int,
        preview: Bool,
        confirmStdin: Bool,
        ctx: ProcessRunner.NativeTaskContext
    ) -> Int32 {
        let effectiveDays = max(1, days)
        ctx.emit("正在扫描 AI 工具历史会话（保留最近 \(effectiveDays) 天，强制保护 24 小时内活跃会话）…\n")
        let scan = scanAISessions(days: effectiveDays, isCancelled: { ctx.isCancelled })
        if ctx.isCancelled { return 130 }

        let totalBytes = scan.candidates.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
        let grouped = Dictionary(grouping: scan.candidates, by: \.toolName)
        for toolName in grouped.keys.sorted() {
            let list = grouped[toolName] ?? []
            let toolBytes = list.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
            ctx.emit("\(toolName)：\(list.count) 个过期会话，共 \(CleanupEngine.formatSize(toolBytes))\n")
            for item in list.prefix(12) {
                let ageDays = Int(max(0, Date().timeIntervalSince(item.modifiedAt)) / 86_400)
                ctx.emit("  \(padLeft(CleanupEngine.formatSize(item.sizeBytes), width: 10))  \(item.displayLabel)  (\(ageDays) 天前)\n")
            }
            if list.count > 12 {
                ctx.emit("  … 其余 \(list.count - 12) 个过期会话已省略\n")
            }
        }

        if scan.activeProtectedCount > 0 {
            ctx.emit("[保护跳过] \(scan.activeProtectedCount) 个最近 24 小时活跃会话（\(CleanupEngine.formatSize(scan.activeProtectedBytes))）\n")
        }
        if scan.recentSkippedCount > 0 {
            ctx.emit("[阈值跳过] \(scan.recentSkippedCount) 个未满 \(effectiveDays) 天会话（\(CleanupEngine.formatSize(scan.recentSkippedBytes))）\n")
        }

        if let hint = CleanHistoryStore.reboundHint(scope: "ai-sessions", currentBytes: totalBytes) {
            ctx.emit("\(hint)\n")
        }

        if scan.candidates.isEmpty {
            ctx.emit("未发现超过 \(effectiveDays) 天的过期 AI 会话。\n")
            return 0
        }

        ctx.emit("共 \(scan.candidates.count) 个过期会话，可移入废纸篓约 \(CleanupEngine.formatSize(totalBytes))。\n")
        ctx.emit("恢复说明：[不可自动重建 · 移入废纸篓可还原] 仅清理过期对话记录，绝不触碰 settings/凭据/Memory/Skills。\n")

        if preview { return 0 }
        guard confirmStdin else {
            ctx.emit("没有交互终端，本次仅预览。\n")
            return 0
        }

        let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 将上述过期 AI 会话移到废纸篓，直接回车取消：\n")
        if ctx.isCancelled { return 130 }
        guard confirmed else {
            ctx.emit("已取消。\n")
            return 0
        }

        do {
            let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            guard CleanupEngine.isNonSymlinkDirectory(trash) else {
                ctx.emit("无法使用废纸篓：\(trash.path)\n", isError: true)
                return 1
            }
            let batch = try createTempDirectory(prefix: "AI-会话历史-", in: trash)
            ctx.emit("废纸篓批次：\(batch.lastPathComponent)。\n")

            let activeCutoff = Date().addingTimeInterval(-activeSessionProtectionSeconds)
            var movedCount = 0
            var movedBytes: UInt64 = 0
            for item in scan.candidates {
                if ctx.isCancelled { return 130 }
                guard isSafeUserTarget(item.url) else { continue }
                var st = stat()
                guard lstat(item.url.path, &st) == 0 else { continue }
                let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                if mtime >= activeCutoff {
                    ctx.emit("扫描后变为活跃会话，跳过 \(item.displayLabel)\n")
                    continue
                }
                let dest = batch.appendingPathComponent(item.toolName).appendingPathComponent(item.displayLabel)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if rename(item.url.path, dest.path) == 0 {
                    movedCount += 1
                    movedBytes &+= item.sizeBytes
                } else {
                    ctx.emit("移动失败：\(item.displayLabel)\n")
                }
            }
            CleanHistoryStore.record(scope: "ai-sessions", movedBytes: movedBytes, movedCount: movedCount)
            ctx.emit("已移入废纸篓 \(movedCount)/\(scan.candidates.count) 个会话（约 \(CleanupEngine.formatSize(movedBytes))）。清空废纸篓后释放空间。\n")
            return 0
        } catch {
            ctx.emit("AI 会话清理失败：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    // MARK: - 2. Agent Git Worktree 清理（严格安全锁 + 先移废纸篓再 prune）

    struct WorktreeInfo {
        let repoName: String
        let repoRoot: URL
        let path: URL
        let branch: String
        let sizeBytes: UInt64
        let idleDays: Int
        let lockReasons: [String]
        var isSafeToClean: Bool { lockReasons.isEmpty }
    }

    private static func discoverConfiguredGitRepos(configURL: URL) -> [(name: String, root: URL)] {
        var seen = Set<String>()
        var repos: [(String, URL)] = []

        func addRepo(name: String, rawPath: String) {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), expanded != "/" else { return }
            let url = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard CleanupEngine.isRealDirectory(url), seen.insert(url.path).inserted else { return }
            repos.append((name, url))
        }

        if let data = try? Data(contentsOf: configURL),
           let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            for key in ["Android", "Harmony", "Extra"] {
                if let p = dict["\(key)Project"] as? String, !p.isEmpty {
                    addRepo(name: URL(fileURLWithPath: (p as NSString).expandingTildeInPath).lastPathComponent, rawPath: p)
                }
            }
        }
        for profile in ProjectStore.profiles(for: .android) + ProjectStore.profiles(for: .harmony) {
            addRepo(name: profile.name, rawPath: profile.path)
        }
        return repos
    }

    static func scanWorktrees(configURL: URL, ctx: ProcessRunner.NativeTaskContext? = nil, isCancelled: @escaping () -> Bool = { false }) -> [WorktreeInfo] {
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        let repos = discoverConfiguredGitRepos(configURL: configURL)
        // 一次性采集本机进程表，替代每个 worktree 单独 fork pgrep -f
        let processSnapshot = DarwinProcessInspector.captureCommandSnapshot()
        var all: [WorktreeInfo] = []

        for (repoName, repoRoot) in repos {
            if ctx?.isCancelled == true || isCancelled() { break }
            let listRes = Shell.run(gitURL, ["-C", repoRoot.path, "worktree", "list", "--porcelain"], timeout: 10.0, cancelContext: ctx)
            guard listRes.status == 0 else { continue }

            // 解析 porcelain 输出；第一条为主工作树，跳过不列
            var entries: [(path: String, branch: String, detached: Bool, locked: Bool)] = []
            var curPath: String?
            var curBranch = "(detached)"
            var curDetached = false
            var curLocked = false

            func flush() {
                if let p = curPath {
                    entries.append((p, curBranch, curDetached, curLocked))
                }
                curPath = nil
                curBranch = "(detached)"
                curDetached = false
                curLocked = false
            }

            for line in listRes.output.components(separatedBy: .newlines) {
                if line.isEmpty {
                    flush()
                } else if line.hasPrefix("worktree ") {
                    curPath = String(line.dropFirst("worktree ".count))
                } else if line.hasPrefix("branch refs/heads/") {
                    curBranch = String(line.dropFirst("branch refs/heads/".count))
                } else if line == "detached" {
                    curDetached = true
                } else if line.hasPrefix("locked") {
                    curLocked = true
                }
            }
            flush()

            guard entries.count > 1 else { continue }
            let linkedEntries = Array(entries.dropFirst())
            let allPaths = entries.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }

            func inspectLinkedWorktree(_ item: (path: String, branch: String, detached: Bool, locked: Bool)) -> WorktreeInfo? {
                if ctx?.isCancelled == true || isCancelled() { return nil }
                let wtURL = URL(fileURLWithPath: item.path, isDirectory: true).standardizedFileURL
                guard CleanupEngine.isRealDirectory(wtURL) else { return nil }

                var locks: [String] = []
                if !isSafeUserTarget(wtURL) {
                    locks.append("路径不在用户主目录白名单或含软链")
                }
                if item.locked {
                    locks.append("Git 已锁定 (git worktree lock)")
                }
                // 嵌套 worktree 检查
                if allPaths.contains(where: { $0 != wtURL.path && $0.hasPrefix(wtURL.path + "/") }) {
                    locks.append("目录内包含其他嵌套 worktree")
                }
                // 活跃进程检查（内存快照边界匹配，零子进程开销）
                if DarwinProcessInspector.hasProcess(in: processSnapshot, referencingPath: wtURL.path) {
                    locks.append("检测到关联进程正在运行")
                }
                // Git 操作中间态检查（rebase/merge/cherry-pick/revert）
                let gitDirRes = Shell.run(gitURL, ["-C", wtURL.path, "rev-parse", "--git-dir"], timeout: 5.0, cancelContext: ctx)
                if gitDirRes.status == 0 {
                    let gitDirRaw = gitDirRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let gitDirURL = gitDirRaw.hasPrefix("/") ? URL(fileURLWithPath: gitDirRaw) : wtURL.appendingPathComponent(gitDirRaw)
                    for marker in ["rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "index.lock"] {
                        if FileManager.default.fileExists(atPath: gitDirURL.appendingPathComponent(marker).path) {
                            locks.append("存在未完成的 Git 操作（\(marker)）")
                            break
                        }
                    }
                }
                // 子模块检查
                if FileManager.default.fileExists(atPath: wtURL.appendingPathComponent(".gitmodules").path) {
                    locks.append("包含 Git 子模块")
                }
                // 游离 HEAD 且提交不在任何分支上
                if item.detached {
                    let containsRes = Shell.run(gitURL, ["-C", wtURL.path, "branch", "--contains", "HEAD"], timeout: 5.0, cancelContext: ctx)
                    if containsRes.status != 0 || containsRes.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        locks.append("游离 HEAD 含不在任何分支上的提交")
                    }
                }
                // 暂存区 / 工作区未提交改动检查
                let statusRes = Shell.run(gitURL, ["-C", wtURL.path, "status", "--porcelain"], timeout: 8.0, cancelContext: ctx)
                if statusRes.status == 0 {
                    let dirtyLines = statusRes.output.split(separator: "\n").filter { !$0.isEmpty }
                    if !dirtyLines.isEmpty {
                        locks.append("含 \(dirtyLines.count) 处未提交改动")
                    }
                } else {
                    locks.append("无法校验 Git 状态")
                }

                let size = CleanupEngine.diskUsageBytes(at: wtURL.path, isCancelled: { ctx?.isCancelled == true || isCancelled() })
                var st = stat()
                let idleDays: Int
                if lstat(wtURL.path, &st) == 0 {
                    let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                    idleDays = Int(max(0, Date().timeIntervalSince(mtime)) / 86_400)
                } else {
                    idleDays = 0
                }

                return WorktreeInfo(
                    repoName: repoName,
                    repoRoot: repoRoot,
                    path: wtURL,
                    branch: item.branch,
                    sizeBytes: size,
                    idleDays: idleDays,
                    lockReasons: locks
                )
            }

            if linkedEntries.count >= 2 {
                var slots = [WorktreeInfo?](repeating: nil, count: linkedEntries.count)
                let slotLock = NSLock()
                DispatchQueue.concurrentPerform(iterations: linkedEntries.count) { idx in
                    let info = inspectLinkedWorktree(linkedEntries[idx])
                    slotLock.lock()
                    slots[idx] = info
                    slotLock.unlock()
                }
                for info in slots.compactMap({ $0 }) {
                    all.append(info)
                }
            } else {
                for item in linkedEntries {
                    if let info = inspectLinkedWorktree(item) {
                        all.append(info)
                    }
                }
            }
        }
        return all
    }

    private static func runWorktreesCleanup(
        configURL: URL,
        preview: Bool,
        confirmStdin: Bool,
        ctx: ProcessRunner.NativeTaskContext
    ) -> Int32 {
        ctx.emit("正在扫描已配置仓库的 Agent Git Worktree…\n")
        let items = scanWorktrees(configURL: configURL, ctx: ctx)
        if ctx.isCancelled { return 130 }

        if items.isEmpty {
            ctx.emit("未在已配置仓库中发现额外的 Git Worktree。\n")
            return 0
        }

        let cleanable = items.filter(\.isSafeToClean)
        let locked = items.filter { !$0.isSafeToClean }
        let cleanableBytes = cleanable.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }

        for item in cleanable {
            ctx.emit("  [可清理] \(padLeft(CleanupEngine.formatSize(item.sizeBytes), width: 10))  \(item.repoName) · \(item.branch)  (\(item.idleDays) 天未动)  \(item.path.path)\n")
        }
        for item in locked {
            let reason = item.lockReasons.joined(separator: "；")
            ctx.emit("  [锁定跳过] \(padLeft(CleanupEngine.formatSize(item.sizeBytes), width: 10))  \(item.repoName) · \(item.branch)  原因：\(reason)\n")
        }

        if let hint = CleanHistoryStore.reboundHint(scope: "ai-worktrees", currentBytes: cleanableBytes) {
            ctx.emit("\(hint)\n")
        }

        if cleanable.isEmpty {
            ctx.emit("所有 Worktree 均处于活跃或未提交保护状态，无安全可清理项。\n")
            return 0
        }

        ctx.emit("共 \(cleanable.count) 个干净 Worktree 可清理（约 \(CleanupEngine.formatSize(cleanableBytes))），另有 \(locked.count) 个已锁定保护。\n")
        ctx.emit("恢复说明：[分支与已提交内容保留在主仓库 · 目录移入废纸篓可还原] 清理后自动执行 git worktree prune 解绑记录。\n")

        if preview { return 0 }
        guard confirmStdin else {
            ctx.emit("没有交互终端，本次仅预览。\n")
            return 0
        }

        let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 将上述干净 Worktree 移到废纸篓并解绑 Git 记录，直接回车取消：\n")
        if ctx.isCancelled { return 130 }
        guard confirmed else {
            ctx.emit("已取消。\n")
            return 0
        }

        do {
            let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            guard CleanupEngine.isNonSymlinkDirectory(trash) else {
                ctx.emit("无法使用废纸篓：\(trash.path)\n", isError: true)
                return 1
            }
            let batch = try createTempDirectory(prefix: "AI-Worktree-", in: trash)
            ctx.emit("废纸篓批次：\(batch.lastPathComponent)。\n")

            let gitURL = URL(fileURLWithPath: "/usr/bin/git")
            var movedCount = 0
            var movedBytes: UInt64 = 0
            var touchedRepos = Set<URL>()

            for (idx, item) in cleanable.enumerated() {
                if ctx.isCancelled { return 130 }
                guard isSafeUserTarget(item.path) else { continue }
                // 确认后再次复核工作区是否干净，防止等待确认期间产生未提交改动
                let recheck = Shell.run(gitURL, ["-C", item.path.path, "status", "--porcelain"], timeout: 8.0, cancelContext: ctx)
                if recheck.status != 0 || !recheck.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ctx.emit("确认后状态发生变化，跳过 \(item.path.path)\n")
                    continue
                }
                var dest = batch.appendingPathComponent("\(item.repoName)-\(item.path.lastPathComponent)")
                if FileManager.default.fileExists(atPath: dest.path) {
                    dest = batch.appendingPathComponent("\(item.repoName)-\(item.path.lastPathComponent)-\(idx)")
                }
                if movePathToTrashDestination(from: item.path, to: dest) {
                    movedCount += 1
                    movedBytes &+= item.sizeBytes
                    touchedRepos.insert(item.repoRoot)
                } else {
                    ctx.emit("移动失败：\(item.path.path)\n")
                }
            }
            for repoRoot in touchedRepos {
                _ = Shell.run(gitURL, ["-C", repoRoot.path, "worktree", "prune"], timeout: 10.0, cancelContext: ctx)
            }
            CleanHistoryStore.record(scope: "ai-worktrees", movedBytes: movedBytes, movedCount: movedCount)
            ctx.emit("已移入废纸篓并解绑 \(movedCount)/\(cleanable.count) 个 Worktree（约 \(CleanupEngine.formatSize(movedBytes))）。清空废纸篓后释放空间。\n")
            return 0
        } catch {
            ctx.emit("Worktree 清理失败：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    // MARK: - 3. 本地大模型台账与 Ollama 孤儿 Blob 安全回收

    struct ModelEntry {
        let store: String
        let name: String
        let sizeBytes: UInt64
        let modifiedAt: Date?
    }

    struct OllamaAuditResult {
        var models: [ModelEntry] = []
        var orphanBlobs: [(url: URL, sizeBytes: UInt64)] = []
        var unreadableManifests: [String] = []
    }

    /// 使用 `getattrlistbulk` 单趟建立 `blobs/` 目录下的常规文件大小索引，避免逐个 Blob `lstat`。
    private static func indexRegularFileSizes(in dir: URL, isCancelled: () -> Bool) -> [String: UInt64] {
        var sizes: [String: UInt64] = [:]
        guard CleanupEngine.isNonSymlinkDirectory(dir) else { return sizes }

        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd >= 0 {
            defer { close(fd) }
            let bufferSize = 128 * 1024
            let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
            defer { rawBuffer.deallocate() }
            var attrList = attrlist()
            attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE)
            attrList.fileattr = UInt32(ATTR_FILE_ALLOCSIZE)

            var usedBulk = true
            var batches = 0
            while true {
                if isCancelled() { return sizes }
                let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
                if count == 0 { break }
                if count < 0 {
                    if batches == 0 { usedBulk = false }
                    break
                }
                batches += 1
                var cursor = rawBuffer
                for _ in 0..<Int(count) {
                    let entryLen = cursor.loadUnaligned(as: UInt32.self)
                    if entryLen == 0 { break }
                    var field = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    let returned = field.loadUnaligned(as: attribute_set_t.self)
                    field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                    var namePtr: UnsafeMutablePointer<CChar>?
                    if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                        let ref = field.loadUnaligned(as: attrreference_t.self)
                        namePtr = field.advanced(by: Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                        field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                    }
                    var objType: UInt32 = 0
                    if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                        objType = field.loadUnaligned(as: fsobj_type_t.self)
                        field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }
                    var allocSize: Int64 = 0
                    if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                        allocSize = field.loadUnaligned(as: off_t.self)
                    }
                    if objType == UInt32(VREG.rawValue), let namePtr {
                        let name = String(cString: namePtr)
                        if !name.hasPrefix(".") {
                            sizes[name] = UInt64(max(0, allocSize))
                        }
                    }
                    cursor = cursor.advanced(by: Int(entryLen))
                }
            }
            if usedBulk { return sizes }
        }

        guard let d = opendir(dir.path) else { return sizes }
        defer { closedir(d) }
        while let entryPtr = readdir(d) {
            if isCancelled() { return sizes }
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name.hasPrefix(".") { continue }
            var st = stat()
            if lstat(dir.path + "/" + name, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                sizes[name] = UInt64(max(0, st.st_blocks)) * 512
            }
        }
        return sizes
    }

    /// 严格引用计数审计 Ollama 模型与孤儿 Blob：若任一 manifest 无法解析，记录错误并禁止删除任何 Blob（Fail-Closed）。
    static func auditOllamaModels(ollamaRoot: URL, isCancelled: () -> Bool = { false }) -> OllamaAuditResult {
        var result = OllamaAuditResult()
        let manifestsDir = ollamaRoot.appendingPathComponent("manifests", isDirectory: true)
        let blobsDir = ollamaRoot.appendingPathComponent("blobs", isDirectory: true)
        guard CleanupEngine.isNonSymlinkDirectory(ollamaRoot) else { return result }

        let blobSizes = indexRegularFileSizes(in: blobsDir, isCancelled: isCancelled)
        if isCancelled() { return result }

        let fm = FileManager.default
        var referencedDigests = Set<String>()

        if CleanupEngine.isNonSymlinkDirectory(manifestsDir),
           let enumerator = fm.enumerator(at: manifestsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            while let fileURL = enumerator.nextObject() as? URL {
                if isCancelled() { return result }
                var st = stat()
                guard lstat(fileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }

                guard let data = try? Data(contentsOf: fileURL),
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    result.unreadableManifests.append(fileURL.path)
                    continue
                }

                var modelDigests = Set<String>()
                if let config = json["config"] as? [String: Any], let digest = config["digest"] as? String {
                    modelDigests.insert(digest)
                }
                if let layers = json["layers"] as? [[String: Any]] {
                    for layer in layers {
                        if let digest = layer["digest"] as? String {
                            modelDigests.insert(digest)
                        }
                    }
                }
                if modelDigests.isEmpty {
                    result.unreadableManifests.append(fileURL.path)
                    continue
                }

                referencedDigests.formUnion(modelDigests)
                var modelBytes: UInt64 = 0
                for digest in modelDigests {
                    let blobName = digest.replacingOccurrences(of: ":", with: "-")
                    if let bytes = blobSizes[blobName] {
                        modelBytes &+= bytes
                    }
                }

                let rel = fileURL.path.replacingOccurrences(of: manifestsDir.path + "/", with: "")
                let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                result.models.append(ModelEntry(store: "Ollama", name: rel, sizeBytes: modelBytes, modifiedAt: mtime))
            }
        }

        // 查找 blobs 目录下未被任何 manifest 引用的完整孤儿文件（严格 64 位十六进制，跳过 *-partial 等下载中临时文件）
        if result.unreadableManifests.isEmpty {
            for (fileName, bytes) in blobSizes {
                if isCancelled() { return result }
                guard isCompleteSha256BlobName(fileName) else { continue }
                let digest = "sha256:" + String(fileName.dropFirst("sha256-".count))
                if !referencedDigests.contains(digest) {
                    result.orphanBlobs.append((blobsDir.appendingPathComponent(fileName), bytes))
                }
            }
        }

        result.models.sort { $0.sizeBytes > $1.sizeBytes }
        result.orphanBlobs.sort { $0.sizeBytes > $1.sizeBytes }
        return result
    }

    static func scanOtherLocalModels(home: URL = Paths.home, isCancelled: () -> Bool) -> [ModelEntry] {
        var entries: [ModelEntry] = []
        let fm = FileManager.default

        // Hugging Face Hub: ~/.cache/huggingface/hub/models--*
        let hfHub = home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        if CleanupEngine.isNonSymlinkDirectory(hfHub),
           let children = try? fm.contentsOfDirectory(at: hfHub, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for child in children where child.lastPathComponent.hasPrefix("models--") {
                if isCancelled() { break }
                let size = CleanupEngine.diskUsageBytes(at: child.path, isCancelled: isCancelled)
                guard size > 0 else { continue }
                let displayName = child.lastPathComponent
                    .replacingOccurrences(of: "models--", with: "")
                    .replacingOccurrences(of: "--", with: "/")
                var st = stat()
                let mtime = lstat(child.path, &st) == 0 ? Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)) : nil
                entries.append(ModelEntry(store: "Hugging Face", name: displayName, sizeBytes: size, modifiedAt: mtime))
            }
        }

        // 其他本地模型目录（只读盘点）
        let simpleStores: [(store: String, relPath: String)] = [
            ("LM Studio", ".cache/lm-studio/models"),
            ("LM Studio", ".lmstudio/models"),
            ("llama.cpp", "Library/Caches/llama.cpp"),
            ("Jan", "Library/Application Support/Jan/data/models"),
            ("Jan", "jan/models"),
            ("ComfyUI", "ComfyUI/models"),
        ]
        for item in simpleStores {
            if isCancelled() { break }
            let dir = home.appendingPathComponent(item.relPath, isDirectory: true)
            guard CleanupEngine.isNonSymlinkDirectory(dir),
                  let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                if isCancelled() { break }
                let size = CleanupEngine.diskUsageBytes(at: child.path, isCancelled: isCancelled)
                guard size > 0 else { continue }
                var st = stat()
                let mtime = lstat(child.path, &st) == 0 ? Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)) : nil
                entries.append(ModelEntry(store: item.store, name: child.lastPathComponent, sizeBytes: size, modifiedAt: mtime))
            }
        }

        entries.sort { $0.sizeBytes > $1.sizeBytes }
        return entries
    }

    private static func runModelsLedgerAndOrphanCleanup(
        preview: Bool,
        confirmStdin: Bool,
        ctx: ProcessRunner.NativeTaskContext
    ) -> Int32 {
        ctx.emit("正在盘点本机大模型权重与 Ollama 孤儿 Blob…\n")
        let ollamaRoot = Paths.home.appendingPathComponent(".ollama/models", isDirectory: true)
        let ollama = auditOllamaModels(ollamaRoot: ollamaRoot, isCancelled: { ctx.isCancelled })
        let others = scanOtherLocalModels(isCancelled: { ctx.isCancelled })
        if ctx.isCancelled { return 130 }

        let allModels = (ollama.models + others).sorted { $0.sizeBytes > $1.sizeBytes }
        let totalModelBytes = allModels.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }

        if allModels.isEmpty && ollama.orphanBlobs.isEmpty && ollama.unreadableManifests.isEmpty {
            ctx.emit("未在本机常见目录发现本地大模型权重。\n")
            return 0
        }

        if !allModels.isEmpty {
            ctx.emit("本地模型台账（只读盘点，默认永不自动删除）：共 \(allModels.count) 个，约 \(CleanupEngine.formatSize(totalModelBytes))\n")
            for model in allModels.prefix(25) {
                let ageText: String
                if let mtime = model.modifiedAt {
                    let days = Int(max(0, Date().timeIntervalSince(mtime)) / 86_400)
                    ageText = days == 0 ? "今天" : "\(days) 天前"
                } else {
                    ageText = "--"
                }
                ctx.emit("  \(padLeft(CleanupEngine.formatSize(model.sizeBytes), width: 10))  [\(model.store)] \(model.name)  (\(ageText))\n")
            }
            if allModels.count > 25 {
                ctx.emit("  … 其余 \(allModels.count - 25) 个模型已省略\n")
            }
        }

        if !ollama.unreadableManifests.isEmpty {
            ctx.emit("⚠️ 安全中止：检测到 \(ollama.unreadableManifests.count) 个无法解析的 Ollama manifest，已禁止回收任何 Blob：\n")
            for path in ollama.unreadableManifests.prefix(5) {
                ctx.emit("  - \(path)\n")
            }
            return 0
        }

        let orphanBytes = ollama.orphanBlobs.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
        if ollama.orphanBlobs.isEmpty {
            ctx.emit("未发现未被任何模型引用的 Ollama 孤儿 Blob。\n")
            ctx.emit("恢复说明：[模型权重需重新联网下载] 模型本体请按需在对应工具（如 ollama rm）中手动移除。\n")
            return 0
        }

        ctx.emit("\n发现 \(ollama.orphanBlobs.count) 个零引用 Ollama 孤儿 Blob，可安全回收 \(CleanupEngine.formatSize(orphanBytes))：\n")
        for blob in ollama.orphanBlobs.prefix(10) {
            ctx.emit("  \(padLeft(CleanupEngine.formatSize(blob.sizeBytes), width: 10))  \(blob.url.lastPathComponent)\n")
        }
        ctx.emit("恢复说明：[零引用残留 · 移入废纸篓可还原] 仅移走未被任何 Ollama manifest 引用的孤儿权重块，不影响现有可用模型。\n")

        if preview { return 0 }
        if DarwinProcessInspector.hasRunningProcess(exactName: "ollama") {
            ctx.emit("提示：检测到 Ollama 正在运行，若正在拉取模型建议等待完成后再清理。\n")
        }
        guard confirmStdin else {
            ctx.emit("没有交互终端，本次仅预览。\n")
            return 0
        }

        let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 将上述 Ollama 孤儿 Blob 移到废纸篓，直接回车取消：\n")
        if ctx.isCancelled { return 130 }
        guard confirmed else {
            ctx.emit("已取消。\n")
            return 0
        }

        do {
            let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            guard CleanupEngine.isNonSymlinkDirectory(trash) else {
                ctx.emit("无法使用废纸篓：\(trash.path)\n", isError: true)
                return 1
            }
            let batch = try createTempDirectory(prefix: "Ollama-孤儿Blob-", in: trash)
            ctx.emit("废纸篓批次：\(batch.lastPathComponent)。\n")

            var movedCount = 0
            var movedBytes: UInt64 = 0
            for blob in ollama.orphanBlobs {
                if ctx.isCancelled { return 130 }
                guard isSafeUserTarget(blob.url) else { continue }
                let dest = batch.appendingPathComponent(blob.url.lastPathComponent)
                if rename(blob.url.path, dest.path) == 0 {
                    movedCount += 1
                    movedBytes &+= blob.sizeBytes
                } else {
                    ctx.emit("移动失败：\(blob.url.lastPathComponent)\n")
                }
            }
            CleanHistoryStore.record(scope: "ai-models-orphan", movedBytes: movedBytes, movedCount: movedCount)
            ctx.emit("已移入废纸篓 \(movedCount)/\(ollama.orphanBlobs.count) 个孤儿 Blob（约 \(CleanupEngine.formatSize(movedBytes))）。清空废纸篓后释放空间。\n")
            return 0
        } catch {
            ctx.emit("Ollama 孤儿 Blob 清理失败：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    // MARK: - 4. AI Skills 目录只读健康体检

    struct SkillRootSpec {
        let toolName: String
        let url: URL
    }

    struct SkillAuditReport {
        var rootSummaries: [(toolName: String, path: String, count: Int, bytes: UInt64)] = []
        var brokenSymlinks: [(toolName: String, name: String, path: String)] = []
        var identicalDuplicates: [(name: String, locations: [String])] = []
        var divergedDuplicates: [(name: String, locations: [String])] = []
    }

    static func skillRoots(home: URL = Paths.home) -> [SkillRootSpec] {
        [
            SkillRootSpec(toolName: "Shared (~/.agents)", url: home.appendingPathComponent(".agents/skills", isDirectory: true)),
            SkillRootSpec(toolName: "Claude Code", url: home.appendingPathComponent(".claude/skills", isDirectory: true)),
            SkillRootSpec(toolName: "Codex", url: home.appendingPathComponent(".codex/skills", isDirectory: true)),
            SkillRootSpec(toolName: "Gemini CLI", url: home.appendingPathComponent(".gemini/skills", isDirectory: true)),
            SkillRootSpec(toolName: "OpenCode", url: home.appendingPathComponent(".config/opencode/skills", isDirectory: true)),
            SkillRootSpec(toolName: "Cursor", url: home.appendingPathComponent(".cursor/skills", isDirectory: true)),
        ]
    }

    private static func skillFingerprint(at dir: URL) -> String {
        let skillMD = dir.appendingPathComponent("SKILL.md")
        if let data = try? Data(contentsOf: skillMD) {
            let digest = SHA256.hash(data: data)
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        return "no-skill-md:\(dir.lastPathComponent)"
    }

    static func auditSkills(home: URL = Paths.home, isCancelled: () -> Bool = { false }) -> SkillAuditReport {
        var report = SkillAuditReport()
        let fm = FileManager.default
        var byName: [String: [(location: String, realPath: String, hash: String)]] = [:]

        for spec in skillRoots(home: home) {
            if isCancelled() { break }
            var rootStat = stat()
            guard stat(spec.url.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR,
                  let entries = try? fm.contentsOfDirectory(at: spec.url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            let totalBytes = CleanupEngine.diskUsageBytes(at: spec.url.path, isCancelled: isCancelled)
            var validCount = 0

            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if isCancelled() { break }
                var lst = stat()
                guard lstat(entry.path, &lst) == 0 else { continue }
                let isLink = (lst.st_mode & S_IFMT) == S_IFLNK
                var st = stat()
                if isLink && stat(entry.path, &st) != 0 {
                    report.brokenSymlinks.append((spec.toolName, entry.lastPathComponent, entry.path))
                    continue
                }
                guard stat(entry.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                validCount += 1
                let resolved = entry.resolvingSymlinksInPath().standardizedFileURL.path
                let hash = skillFingerprint(at: entry)
                byName[entry.lastPathComponent, default: []].append(("\(spec.toolName):\(entry.path)", resolved, hash))
            }

            report.rootSummaries.append((spec.toolName, spec.url.path, validCount, totalBytes))
        }

        for (name, items) in byName.sorted(by: { $0.key < $1.key }) where items.count > 1 {
            // 若全部软链指向同一个真实目录，不算重复副本
            let uniqueRealPaths = Set(items.map(\.realPath))
            if uniqueRealPaths.count <= 1 { continue }
            let uniqueHashes = Set(items.map(\.hash))
            let locs = items.map(\.location)
            if uniqueHashes.count == 1 {
                report.identicalDuplicates.append((name, locs))
            } else {
                report.divergedDuplicates.append((name, locs))
            }
        }
        return report
    }

    private static func runSkillsAudit(ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        ctx.emit("正在巡检本机 AI Skills 目录（只读体检，不修改任何文件）…\n\n")
        let report = auditSkills(isCancelled: { ctx.isCancelled })
        if ctx.isCancelled { return 130 }

        if report.rootSummaries.isEmpty {
            ctx.emit("未在本机常见位置发现 AI Skills 目录。\n")
            return 0
        }

        for root in report.rootSummaries {
            ctx.emit("  \(padLeft(CleanupEngine.formatSize(root.bytes), width: 10))  \(root.toolName)（\(root.count) 个技能）  \(root.path)\n")
        }

        if !report.brokenSymlinks.isEmpty {
            ctx.emit("\n⚠️ 失效软链（\(report.brokenSymlinks.count) 个）：\n")
            for item in report.brokenSymlinks {
                ctx.emit("  - [\(item.toolName)] \(item.name)  (\(item.path))\n")
            }
        }
        if !report.divergedDuplicates.isEmpty {
            ctx.emit("\n⚠️ 内容已分叉的同名技能（\(report.divergedDuplicates.count) 组，建议人工核对后再合并）：\n")
            for item in report.divergedDuplicates {
                ctx.emit("  - \(item.name)：\(item.locations.joined(separator: " | "))\n")
            }
        }
        if !report.identicalDuplicates.isEmpty {
            ctx.emit("\nℹ️ 内容一致的重复副本（\(report.identicalDuplicates.count) 组，可按需改为软链复用）：\n")
            for item in report.identicalDuplicates {
                ctx.emit("  - \(item.name)：\(item.locations.joined(separator: " | "))\n")
            }
        }
        if report.brokenSymlinks.isEmpty && report.divergedDuplicates.isEmpty && report.identicalDuplicates.isEmpty {
            ctx.emit("\n所有已发现的 AI Skills 目录状态健康，无失效软链或分叉副本。\n")
        }
        return 0
    }

    // MARK: - 辅助工具

    /// 校验 Ollama Blob 文件名是否为完整的 `sha256-<64位小写十六进制>`，跳过 `-partial` 等下载中临时文件。
    static func isCompleteSha256BlobName(_ name: String) -> Bool {
        guard name.hasPrefix("sha256-") else { return false }
        let hex = name.dropFirst("sha256-".count)
        guard hex.count == 64 else { return false }
        return hex.allSatisfy { ch in
            (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")
        }
    }

    /// 将路径移入废纸篓批次目录，同卷走原子 `rename`，跨卷（EXDEV）回退 `FileManager.moveItem`。
    static func movePathToTrashDestination(from source: URL, to destination: URL) -> Bool {
        if rename(source.path, destination.path) == 0 {
            return true
        }
        if errno == EXDEV {
            do {
                try FileManager.default.moveItem(at: source, to: destination)
                return true
            } catch {
                return false
            }
        }
        return false
    }

    private static func padLeft(_ text: String, width: Int) -> String {
        if text.count >= width { return text }
        return String(repeating: " ", count: width - text.count) + text
    }

    private static func createTempDirectory(prefix: String, in parent: URL) throws -> URL {
        let template = parent.appendingPathComponent(prefix + "XXXXXXXX").path
        var buffer = Array(template.utf8CString)
        guard let created = mkdtemp(&buffer) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return URL(fileURLWithPath: String(cString: created), isDirectory: true)
    }

    // MARK: - 单元自检

    static func runUnitSelfTest() -> Bool {
        // 1. 敏感参数脱敏测试
        let rawCmd = "OPENAI_API_KEY=sk-1234567890abcdef curl -H 'Authorization: Bearer eyJhbGciOiJIUzI1NiJ9' https://alice:s3cr3t@proxy.local --token mysecret123"
        let redacted = redactSensitiveText(rawCmd)
        guard !redacted.contains("sk-1234567890abcdef"),
              !redacted.contains("eyJhbGciOiJIUzI1NiJ9"),
              !redacted.contains("s3cr3t"),
              !redacted.contains("mysecret123") else {
            return false
        }

        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-ai-cleanup-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: tempHome, withIntermediateDirectories: true)

            // 2. 高敏目录与凭据文件拦截测试
            guard !isSafeUserTarget(tempHome.appendingPathComponent(".ssh/id_rsa"), home: tempHome),
                  !isSafeUserTarget(tempHome.appendingPathComponent("Library/CloudStorage/iCloud"), home: tempHome),
                  !isSafeUserTarget(tempHome.appendingPathComponent(".claude/settings.json"), home: tempHome),
                  !isSafeUserTarget(tempHome.appendingPathComponent(".codex/auth.json"), home: tempHome),
                  isSafeUserTarget(tempHome.appendingPathComponent(".claude/projects/demo/old.jsonl"), home: tempHome) else {
                return false
            }

            // 3. 本地清理历史与反弹检测测试
            let historyURL = tempHome.appendingPathComponent("clean-history.json")
            let now = Date()
            let threeDaysAgo = now.addingTimeInterval(-3 * 86_400)
            CleanHistoryStore.record(scope: "codex", movedBytes: 1000, movedCount: 2, now: threeDaysAgo, url: historyURL)
            guard let rebound = CleanHistoryStore.reboundHint(scope: "codex", currentBytes: 900, now: now, url: historyURL),
                  rebound.contains("3") else {
                return false
            }

            // 4. AI 会话 24 小时活跃保护测试
            let claudeProj = tempHome.appendingPathComponent(".claude/projects/demo", isDirectory: true)
            try fm.createDirectory(at: claudeProj, withIntermediateDirectories: true)
            let activeFile = claudeProj.appendingPathComponent("active.jsonl")
            let oldFile = claudeProj.appendingPathComponent("old.jsonl")
            try Data(repeating: 0x41, count: 4096).write(to: activeFile)
            try Data(repeating: 0x42, count: 4096).write(to: oldFile)
            let oldDate = now.addingTimeInterval(-45 * 86_400)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)

            let sessionScan = scanAISessions(days: 30, home: tempHome, now: now)
            guard sessionScan.activeProtectedCount == 1,
                  sessionScan.candidates.count == 1,
                  sessionScan.candidates.first?.url.lastPathComponent == "old.jsonl" else {
                return false
            }

            // 5. Ollama 引用计数与 Fail-Closed 测试
            let ollamaRoot = tempHome.appendingPathComponent(".ollama/models", isDirectory: true)
            let manifestDir = ollamaRoot.appendingPathComponent("manifests/registry.ollama.ai/library/qwen", isDirectory: true)
            let blobsDir = ollamaRoot.appendingPathComponent("blobs", isDirectory: true)
            try fm.createDirectory(at: manifestDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)

            let usedHex = String(repeating: "a", count: 64)
            let orphanHex = String(repeating: "b", count: 64)
            let partialName = "sha256-" + String(repeating: "c", count: 64) + "-partial"
            let usedBlob = blobsDir.appendingPathComponent("sha256-" + usedHex)
            let orphanBlob = blobsDir.appendingPathComponent("sha256-" + orphanHex)
            let partialBlob = blobsDir.appendingPathComponent(partialName)
            try Data(repeating: 0x11, count: 4096).write(to: usedBlob)
            try Data(repeating: 0x22, count: 4096).write(to: orphanBlob)
            try Data(repeating: 0x33, count: 4096).write(to: partialBlob)

            let manifestJSON = "{\"config\":{\"digest\":\"sha256:\(usedHex)\"},\"layers\":[{\"digest\":\"sha256:\(usedHex)\"}]}"
            try Data(manifestJSON.utf8).write(to: manifestDir.appendingPathComponent("latest"))

            let okAudit = auditOllamaModels(ollamaRoot: ollamaRoot)
            guard okAudit.unreadableManifests.isEmpty,
                  okAudit.models.count == 1,
                  okAudit.orphanBlobs.count == 1,
                  okAudit.orphanBlobs.first?.url.lastPathComponent == "sha256-" + orphanHex,
                  !isCompleteSha256BlobName(partialName) else {
                return false
            }

            // 写入损坏 manifest，验证 Fail-Closed（绝不返回任何可删孤儿 Blob）
            try Data("{invalid-json".utf8).write(to: manifestDir.appendingPathComponent("broken"))
            let failClosedAudit = auditOllamaModels(ollamaRoot: ollamaRoot)
            guard failClosedAudit.unreadableManifests.count == 1,
                  failClosedAudit.orphanBlobs.isEmpty else {
                return false
            }

            // 6. Skills 健康体检测试（失效软链 + 同名重复 + 分叉副本）
            let s1 = tempHome.appendingPathComponent(".agents/skills/demo-skill", isDirectory: true)
            let s2 = tempHome.appendingPathComponent(".claude/skills/demo-skill", isDirectory: true)
            let d1 = tempHome.appendingPathComponent(".agents/skills/fork-skill", isDirectory: true)
            let d2 = tempHome.appendingPathComponent(".codex/skills/fork-skill", isDirectory: true)
            try fm.createDirectory(at: s1, withIntermediateDirectories: true)
            try fm.createDirectory(at: s2, withIntermediateDirectories: true)
            try fm.createDirectory(at: d1, withIntermediateDirectories: true)
            try fm.createDirectory(at: d2, withIntermediateDirectories: true)
            try Data("# Same".utf8).write(to: s1.appendingPathComponent("SKILL.md"))
            try Data("# Same".utf8).write(to: s2.appendingPathComponent("SKILL.md"))
            try Data("# Version A".utf8).write(to: d1.appendingPathComponent("SKILL.md"))
            try Data("# Version B".utf8).write(to: d2.appendingPathComponent("SKILL.md"))
            try fm.createSymbolicLink(
                at: tempHome.appendingPathComponent(".claude/skills/broken-link"),
                withDestinationURL: tempHome.appendingPathComponent("does-not-exist")
            )

            let skillAudit = auditSkills(home: tempHome)
            guard skillAudit.brokenSymlinks.count == 1,
                  skillAudit.identicalDuplicates.count == 1,
                  skillAudit.divergedDuplicates.count == 1 else {
                return false
            }

            return true
        } catch {
            return false
        }
    }
}
