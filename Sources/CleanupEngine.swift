import CryptoKit
import Darwin
import Foundation

/// 原生 Swift 高速并发清理与历史产物盘点引擎：
/// - 使用 macOS APFS `getattrlistbulk` 批量读取目录项元数据，在大扁平目录（如 Gradle build-cache-1 / Codex 缓存）上比逐文件 `readdir + lstat` 快 5x~20x；
/// - 严格按构建速度影响分级：日常安全清理绝不触碰配置缓存、KSP/增量编译缓存与全局构建缓存；
/// - 统一接管构建产物清理、缓存清理、Gradle 全局缓存清理与项目空间垃圾清理（保留 JSONL 还原账本）；
/// - 全程流式进度输出 + 内层步长取消检查 + 子进程取消联动，点击「停止」毫秒级响应。
enum CleanupEngine {
    static let defaultProjectDays = 21
    /// 零构建影响：Android 编译错误日志与诊断报告
    static let androidLogRoots = [
        ".kotlin/errors",
        "build/reports/configuration-cache",
        "build/reports/problems",
        "build/reports/profile",
    ]
    /// 冷构建级：Android Gradle 配置缓存（独立隔离，不进日常清理）
    static let androidConfigCacheRoots = [".gradle/configuration-cache"]
    /// 冷构建级：鸿蒙项目构建缓存（独立隔离，不进日常清理）
    static let harmonyCacheRoots = [".hvigor/cache", ".hvigor/project_caches"]

    private static let forbiddenSpaceParts: Set<String> = [".git", "src", "Sources", "oh_modules", "node_modules"]

    struct ProjectSpec {
        let name: String
        let root: URL
        let relativeRoots: [String]
    }

    struct DailySafeItem {
        let scope: String
        let title: String
        let note: String
        let tool: Tool
        let arguments: [String]
        let actionName: String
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
            case .spaceCleanup:
                return runSpaceCleanup(arguments: arguments, configURL: configURL, ctx: ctx)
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

    // MARK: - POSIX & APFS `getattrlistbulk` 高速目录扫描

    /// 检测路径本身或任一祖先路径是否为符号链接。
    /// 按路径段正向逐级 `lstat`，避免 `URL.deletingLastPathComponent()` 在根目录 `/` 下生成 `/..` 死循环。
    static func hasSymlinkInChain(_ url: URL) -> Bool {
        let normalized = url.standardizedFileURL.path
        guard !normalized.isEmpty else { return false }
        var current = ""
        for component in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            current += "/" + component
            var st = stat()
            if lstat(current, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return true
            }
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

    /// O(1) 检测目录是否存在且至少包含一个子项（不递归，毫秒级用于动态展示/隐藏 UI 项）。
    static func hasNonEmptyDirectory(_ url: URL) -> Bool {
        guard isNonSymlinkDirectory(url), let dir = opendir(url.path) else { return false }
        defer { closedir(dir) }
        while let entryPtr = readdir(dir) {
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                return true
            }
        }
        return false
    }

    private static func mtimeNanoseconds(_ st: stat) -> Int64 {
        Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    private static func ctimeNanoseconds(_ st: stat) -> Int64 {
        Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
    }

    private static func timespecNanoseconds(_ ts: timespec) -> Int64 {
        Int64(ts.tv_sec) * 1_000_000_000 + Int64(ts.tv_nsec)
    }

    /// 统计单个文件或目录树的实际磁盘占用（与 `du -sk` 口径一致：按实际分配块统计，硬链接按 dev+ino 去重）。
    /// 优先使用 `getattrlistbulk` 批量系统调用，显著加速大扁平目录，并在每批次响应取消。
    static func diskUsageBytes(at rootPath: String, isCancelled: () -> Bool = { false }) -> UInt64 {
        diskUsageStats(at: rootPath, isCancelled: isCancelled).bytes
    }

    private struct DiskUsageDevIno: Hashable {
        let dev: Int32
        let ino: UInt64
    }

    private struct DiskUsagePartial {
        var bytes: UInt64 = 0
        var fileCount: Int = 0
        var hardLinks: [DiskUsageDevIno: UInt64] = [:]
    }

    private static func scanDiskUsageSubtree(
        roots: [String],
        isCancelled: () -> Bool
    ) -> DiskUsagePartial {
        var partial = DiskUsagePartial()
        var pending = roots
        pending.reserveCapacity(max(64, roots.count * 2))

        let bufferSize = 256 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FILEID)
        attrList.fileattr = UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_ALLOCSIZE)

        while let dirPath = pending.popLast() {
            if isCancelled() { return partial }

            let fd = open(dirPath, O_RDONLY | O_DIRECTORY)
            if fd >= 0 {
                var usedBulk = true
                var bulkBatches = 0
                while true {
                    if isCancelled() {
                        close(fd)
                        return partial
                    }
                    let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
                    if count == 0 { break }
                    if count < 0 {
                        if bulkBatches == 0 { usedBulk = false }
                        break
                    }
                    bulkBatches += 1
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
                        var devID: Int32 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
                            devID = field.loadUnaligned(as: dev_t.self)
                            field = field.advanced(by: MemoryLayout<dev_t>.size)
                        }
                        var objType: UInt32 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                            objType = field.loadUnaligned(as: fsobj_type_t.self)
                            field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                        }
                        var fileID: UInt64 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
                            fileID = field.loadUnaligned(as: UInt64.self)
                            field = field.advanced(by: MemoryLayout<UInt64>.size)
                        }
                        var linkCount: UInt32 = 1
                        if (returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT)) != 0 {
                            linkCount = field.loadUnaligned(as: UInt32.self)
                            field = field.advanced(by: MemoryLayout<UInt32>.size)
                        }
                        var allocSize: Int64 = 0
                        if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                            allocSize = field.loadUnaligned(as: off_t.self)
                        }

                        if objType == UInt32(VDIR.rawValue) {
                            if let namePtr {
                                let name = String(cString: namePtr)
                                if name != "." && name != ".." {
                                    pending.append(dirPath + "/" + name)
                                }
                            }
                        } else if objType == UInt32(VREG.rawValue) {
                            partial.fileCount += 1
                            let sz = UInt64(max(0, allocSize))
                            if linkCount > 1 {
                                let key = DiskUsageDevIno(dev: devID, ino: fileID)
                                if partial.hardLinks[key] == nil {
                                    partial.hardLinks[key] = sz
                                }
                            } else {
                                partial.bytes &+= sz
                            }
                        } else if objType == UInt32(VLNK.rawValue) {
                            partial.fileCount += 1
                        }

                        cursor = cursor.advanced(by: Int(entryLen))
                    }
                }
                close(fd)
                if usedBulk { continue }
            }

            // 回退路径（非 APFS 或 getattrlistbulk 不支持的文件系统）
            guard let dir = opendir(dirPath) else { continue }
            defer { closedir(dir) }
            var iterCount = 0
            while let entryPtr = readdir(dir) {
                iterCount += 1
                if (iterCount & 255) == 0 && isCancelled() { return partial }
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
                    partial.bytes &+= UInt64(max(0, st.st_blocks)) * 512
                    pending.append(childPath)
                } else {
                    partial.fileCount += 1
                    let sz = UInt64(max(0, st.st_blocks)) * 512
                    if st.st_nlink > 1 {
                        let key = DiskUsageDevIno(dev: st.st_dev, ino: UInt64(st.st_ino))
                        if partial.hardLinks[key] == nil {
                            partial.hardLinks[key] = sz
                        }
                    } else {
                        partial.bytes &+= sz
                    }
                }
            }
        }
        return partial
    }

    static func diskUsageStats(at rootPath: String, isCancelled: () -> Bool = { false }) -> (bytes: UInt64, fileCount: Int) {
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else { return (0, 0) }
        let rootType = rootStat.st_mode & S_IFMT
        if rootType != S_IFDIR {
            return (UInt64(max(0, rootStat.st_blocks)) * 512, 1)
        }

        var totalBytes: UInt64 = UInt64(max(0, rootStat.st_blocks)) * 512
        var fileCount = 0
        var globalHardLinks: [DiskUsageDevIno: UInt64] = [:]
        var topSubdirs: [String] = []

        // 首层扫描：收集顶层子目录；若子目录 >= 2 则并发多核扇出（每个 worker 独占 256KB buffer，零锁竞争）。
        let fd = open(rootPath, O_RDONLY | O_DIRECTORY)
        if fd >= 0 {
            let bufferSize = 256 * 1024
            let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
            defer { rawBuffer.deallocate() }
            var attrList = attrlist()
            attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FILEID)
            attrList.fileattr = UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_ALLOCSIZE)

            var usedBulk = true
            var batches = 0
            while true {
                if isCancelled() {
                    close(fd)
                    return (totalBytes, fileCount)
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
                    var devID: Int32 = 0
                    if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
                        devID = field.loadUnaligned(as: dev_t.self)
                        field = field.advanced(by: MemoryLayout<dev_t>.size)
                    }
                    var objType: UInt32 = 0
                    if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                        objType = field.loadUnaligned(as: fsobj_type_t.self)
                        field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }
                    var fileID: UInt64 = 0
                    if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
                        fileID = field.loadUnaligned(as: UInt64.self)
                        field = field.advanced(by: MemoryLayout<UInt64>.size)
                    }
                    var linkCount: UInt32 = 1
                    if (returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT)) != 0 {
                        linkCount = field.loadUnaligned(as: UInt32.self)
                        field = field.advanced(by: MemoryLayout<UInt32>.size)
                    }
                    var allocSize: Int64 = 0
                    if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                        allocSize = field.loadUnaligned(as: off_t.self)
                    }

                    if objType == UInt32(VDIR.rawValue) {
                        if let namePtr {
                            let name = String(cString: namePtr)
                            if name != "." && name != ".." {
                                topSubdirs.append(rootPath + "/" + name)
                            }
                        }
                    } else if objType == UInt32(VREG.rawValue) {
                        fileCount += 1
                        let sz = UInt64(max(0, allocSize))
                        if linkCount > 1 {
                            let key = DiskUsageDevIno(dev: devID, ino: fileID)
                            if globalHardLinks[key] == nil { globalHardLinks[key] = sz }
                        } else {
                            totalBytes &+= sz
                        }
                    } else if objType == UInt32(VLNK.rawValue) {
                        fileCount += 1
                    }
                    cursor = cursor.advanced(by: Int(entryLen))
                }
            }
            close(fd)
            if !usedBulk {
                let fallback = scanDiskUsageSubtree(roots: [rootPath], isCancelled: isCancelled)
                var bytes = totalBytes &+ fallback.bytes
                for sz in fallback.hardLinks.values { bytes &+= sz }
                return (bytes, fallback.fileCount)
            }
        } else {
            let fallback = scanDiskUsageSubtree(roots: [rootPath], isCancelled: isCancelled)
            var bytes = totalBytes &+ fallback.bytes
            for sz in fallback.hardLinks.values { bytes &+= sz }
            return (bytes, fallback.fileCount)
        }

        if topSubdirs.count >= 2 && !isCancelled() {
            let workerCount = min(topSubdirs.count, max(2, min(8, ProcessInfo.processInfo.activeProcessorCount)))
            var partials = [DiskUsagePartial](repeating: DiskUsagePartial(), count: workerCount)
            partials.withUnsafeMutableBufferPointer { buf in
                let base = buf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: workerCount) { workerIdx in
                    var chunk: [String] = []
                    var i = workerIdx
                    while i < topSubdirs.count {
                        chunk.append(topSubdirs[i])
                        i += workerCount
                    }
                    base[workerIdx] = scanDiskUsageSubtree(roots: chunk, isCancelled: isCancelled)
                }
            }
            for p in partials {
                totalBytes &+= p.bytes
                fileCount += p.fileCount
                for (k, sz) in p.hardLinks where globalHardLinks[k] == nil {
                    globalHardLinks[k] = sz
                }
            }
        } else if !topSubdirs.isEmpty && !isCancelled() {
            let p = scanDiskUsageSubtree(roots: topSubdirs, isCancelled: isCancelled)
            totalBytes &+= p.bytes
            fileCount += p.fileCount
            for (k, sz) in p.hardLinks where globalHardLinks[k] == nil {
                globalHardLinks[k] = sz
            }
        }

        for sz in globalHardLinks.values {
            totalBytes &+= sz
        }
        return (totalBytes, fileCount)
    }

    /// 预览模式专用极速遍历（不计算 SHA256）：用 `getattrlistbulk` 批量获取文件大小、数量与最新 mtime。
    private static func fastPreviewTreeState(
        root: URL,
        isCancelled: () -> Bool
    ) -> (sizeBytes: UInt64, fileCount: Int, newestMtimeNs: Int64, skipReason: String?) {
        var pending = [root.path]
        pending.reserveCapacity(128)
        var sizeBytes: UInt64 = 0
        var fileCount = 0
        var newestMtimeNs: Int64 = 0

        let bufferSize = 64 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_MODTIME)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        while let dirPath = pending.popLast() {
            if isCancelled() {
                return (sizeBytes, fileCount, newestMtimeNs, "任务已取消")
            }

            let fd = open(dirPath, O_RDONLY | O_DIRECTORY)
            if fd >= 0 {
                var usedBulk = true
                var bulkBatches = 0
                while true {
                    if isCancelled() {
                        close(fd)
                        return (sizeBytes, fileCount, newestMtimeNs, "任务已取消")
                    }
                    let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
                    if count == 0 { break }
                    if count < 0 {
                        if bulkBatches == 0 { usedBulk = false }
                        break
                    }
                    bulkBatches += 1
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
                        var mtimeNs: Int64 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                            let ts = field.loadUnaligned(as: timespec.self)
                            mtimeNs = timespecNanoseconds(ts)
                            field = field.advanced(by: MemoryLayout<timespec>.size)
                        }
                        var dataLen: Int64 = 0
                        if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                            dataLen = field.loadUnaligned(as: off_t.self)
                        }

                        if objType == UInt32(VDIR.rawValue) {
                            if let namePtr {
                                let name = String(cString: namePtr)
                                if name != "." && name != ".." {
                                    pending.append(dirPath + "/" + name)
                                }
                            }
                        } else if objType == UInt32(VREG.rawValue) || objType == UInt32(VLNK.rawValue) {
                            fileCount += 1
                            if objType == UInt32(VREG.rawValue) {
                                sizeBytes &+= UInt64(max(0, dataLen))
                            }
                            if mtimeNs > newestMtimeNs {
                                newestMtimeNs = mtimeNs
                            }
                        } else if objType != 0 {
                            close(fd)
                            return (sizeBytes, fileCount, newestMtimeNs, "包含特殊设备/管道文件")
                        }

                        cursor = cursor.advanced(by: Int(entryLen))
                    }
                }
                close(fd)
                if usedBulk { continue }
            }

            // 回退路径
            guard let dir = opendir(dirPath) else {
                return (0, 0, 0, "扫描期间目录发生变化")
            }
            var iterCount = 0
            while let entryPtr = readdir(dir) {
                iterCount += 1
                if (iterCount & 255) == 0 && isCancelled() {
                    closedir(dir)
                    return (sizeBytes, fileCount, newestMtimeNs, "任务已取消")
                }
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                let childAbs = dirPath + "/" + name
                var st = stat()
                guard lstat(childAbs, &st) == 0 else {
                    closedir(dir)
                    return (0, 0, 0, "扫描期间目录发生变化")
                }
                let ftype = st.st_mode & S_IFMT
                let mtimeNs = mtimeNanoseconds(st)
                if ftype == S_IFDIR {
                    pending.append(childAbs)
                } else if ftype == S_IFREG || ftype == S_IFLNK {
                    fileCount += 1
                    if ftype == S_IFREG {
                        sizeBytes &+= UInt64(max(0, st.st_size))
                    }
                    if mtimeNs > newestMtimeNs {
                        newestMtimeNs = mtimeNs
                    }
                } else {
                    closedir(dir)
                    return (sizeBytes, fileCount, newestMtimeNs, "包含特殊设备/管道文件")
                }
            }
            closedir(dir)
        }

        if fileCount == 0 {
            return (0, 0, 0, "目录为空")
        }
        return (sizeBytes, fileCount, newestMtimeNs, nil)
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

        // 预览模式（无需 SHA256）：走 getattrlistbulk 极速路径
        if !snapshot {
            let fast = fastPreviewTreeState(root: root, isCancelled: isCancelled)
            if let reason = fast.skipReason {
                return (nil, fast.sizeBytes, fast.newestMtimeNs, reason)
            }
            return (
                TreeSnapshot(digest: Data(), sizeBytes: fast.sizeBytes, newestMtimeNs: fast.newestMtimeNs),
                fast.sizeBytes,
                fast.newestMtimeNs,
                nil
            )
        }

        // 快照模式：使用 getattrlistbulk + 交换律 128-bit 指纹（免排序、免逐文件 lstat，快 10x~20x 且每批响应取消）
        @inline(__always)
        func splitMix64(_ x: UInt64) -> UInt64 {
            var z = x &+ 0x9E3779B97F4A7C15
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        @inline(__always)
        func foldEntry(
            rel: String, dev: Int32, fileID: UInt64, typeTag: UInt64,
            size: UInt64, mtimeNs: Int64, ctimeNs: Int64,
            accSum: inout UInt64, accXor: inout UInt64
        ) {
            var h: UInt64 = 14695981039346656037
            for b in rel.utf8 {
                h = (h ^ UInt64(b)) &* 1099511628211
            }
            let a = splitMix64(h ^ UInt64(bitPattern: Int64(dev)) ^ (fileID &* 0x9E3779B97F4A7C15) ^ typeTag)
            let b = splitMix64(size ^ UInt64(bitPattern: mtimeNs) ^ (UInt64(bitPattern: ctimeNs) &* 0xBF58476D1CE4E5B9))
            accSum &+= a ^ b
            accXor ^= splitMix64(a &+ b)
        }

        var pending: [(absPath: String, relPrefix: String)] = [(root.path, "")]
        pending.reserveCapacity(128)
        var sizeBytes: UInt64 = 0
        var fileCount: UInt64 = 0
        var dirCount: UInt64 = 0
        var newestMtimeNs: Int64 = 0
        var accSum: UInt64 = splitMix64(UInt64(rootStat.st_ino) ^ UInt64(bitPattern: mtimeNanoseconds(rootStat)))
        var accXor: UInt64 = splitMix64(UInt64(bitPattern: Int64(rootStat.st_dev)) ^ UInt64(rootStat.st_mode))

        let bufferSize = 64 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_DEVID)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME)
            | UInt32(ATTR_CMN_CHGTIME)
            | UInt32(ATTR_CMN_FILEID)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        while let (currentAbs, currentRel) = pending.popLast() {
            if isCancelled() {
                return (nil, sizeBytes, newestMtimeNs, "任务已取消")
            }

            let fd = open(currentAbs, O_RDONLY | O_DIRECTORY)
            if fd >= 0 {
                var usedBulk = true
                var bulkBatches = 0
                while true {
                    if isCancelled() {
                        close(fd)
                        return (nil, sizeBytes, newestMtimeNs, "任务已取消")
                    }
                    let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
                    if count == 0 { break }
                    if count < 0 {
                        if bulkBatches == 0 { usedBulk = false }
                        break
                    }
                    bulkBatches += 1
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
                        var devID: Int32 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
                            devID = field.loadUnaligned(as: dev_t.self)
                            field = field.advanced(by: MemoryLayout<dev_t>.size)
                        }
                        var objType: UInt32 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                            objType = field.loadUnaligned(as: fsobj_type_t.self)
                            field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                        }
                        var mtimeNs: Int64 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                            let ts = field.loadUnaligned(as: timespec.self)
                            mtimeNs = timespecNanoseconds(ts)
                            field = field.advanced(by: MemoryLayout<timespec>.size)
                        }
                        var ctimeNs: Int64 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_CHGTIME)) != 0 {
                            let ts = field.loadUnaligned(as: timespec.self)
                            ctimeNs = timespecNanoseconds(ts)
                            field = field.advanced(by: MemoryLayout<timespec>.size)
                        }
                        var fileID: UInt64 = 0
                        if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
                            fileID = field.loadUnaligned(as: UInt64.self)
                            field = field.advanced(by: MemoryLayout<UInt64>.size)
                        }
                        var dataLen: Int64 = 0
                        if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                            dataLen = field.loadUnaligned(as: off_t.self)
                        }

                        guard let namePtr else {
                            cursor = cursor.advanced(by: Int(entryLen))
                            continue
                        }
                        let name = String(cString: namePtr)
                        if name == "." || name == ".." {
                            cursor = cursor.advanced(by: Int(entryLen))
                            continue
                        }
                        let childRel = currentRel.isEmpty ? name : currentRel + "/" + name
                        let entrySize = UInt64(max(0, dataLen))

                        if objType == UInt32(VDIR.rawValue) {
                            dirCount += 1
                            pending.append((currentAbs + "/" + name, childRel))
                        } else if objType == UInt32(VREG.rawValue) || objType == UInt32(VLNK.rawValue) {
                            fileCount += 1
                            if objType == UInt32(VREG.rawValue) {
                                sizeBytes &+= entrySize
                            }
                            if mtimeNs > newestMtimeNs {
                                newestMtimeNs = mtimeNs
                            }
                        } else if objType != 0 {
                            close(fd)
                            return (nil, sizeBytes, newestMtimeNs, "包含特殊设备/管道文件")
                        }

                        foldEntry(
                            rel: childRel, dev: devID, fileID: fileID, typeTag: UInt64(objType),
                            size: entrySize, mtimeNs: mtimeNs, ctimeNs: ctimeNs,
                            accSum: &accSum, accXor: &accXor
                        )
                        cursor = cursor.advanced(by: Int(entryLen))
                    }
                }
                close(fd)
                if usedBulk { continue }
            }

            // 非 APFS 回退路径
            guard let dir = opendir(currentAbs) else {
                return (nil, 0, 0, "扫描期间目录发生变化")
            }
            var readCount = 0
            while let entryPtr = readdir(dir) {
                readCount += 1
                if (readCount & 255) == 0 && isCancelled() {
                    closedir(dir)
                    return (nil, sizeBytes, newestMtimeNs, "任务已取消")
                }
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let childAbs = currentAbs + "/" + name
                let childRel = currentRel.isEmpty ? name : currentRel + "/" + name
                var st = stat()
                guard lstat(childAbs, &st) == 0 else {
                    closedir(dir)
                    return (nil, 0, 0, "扫描期间目录发生变化")
                }
                let ftype = st.st_mode & S_IFMT
                let mtimeNs = mtimeNanoseconds(st)
                let entrySize = UInt64(max(0, st.st_size))
                if ftype == S_IFDIR {
                    dirCount += 1
                    pending.append((childAbs, childRel))
                } else if ftype == S_IFREG || ftype == S_IFLNK {
                    fileCount += 1
                    if ftype == S_IFREG {
                        sizeBytes &+= entrySize
                    }
                    if mtimeNs > newestMtimeNs {
                        newestMtimeNs = mtimeNs
                    }
                } else {
                    closedir(dir)
                    return (nil, sizeBytes, newestMtimeNs, "包含特殊设备/管道文件")
                }
                foldEntry(
                    rel: childRel, dev: st.st_dev, fileID: UInt64(st.st_ino), typeTag: UInt64(ftype),
                    size: entrySize, mtimeNs: mtimeNs, ctimeNs: ctimeNanoseconds(st),
                    accSum: &accSum, accXor: &accXor
                )
            }
            closedir(dir)
        }

        if fileCount == 0 {
            return (nil, 0, 0, "目录为空")
        }
        var words: [UInt64] = [accSum, accXor, fileCount, dirCount, sizeBytes, UInt64(bitPattern: newestMtimeNs)]
        let digest = Data(bytes: &words, count: words.count * MemoryLayout<UInt64>.size)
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
                let allowedScopes: Set<String> = [
                    "all", "codex", "claude", "claude-cli", "codex-cli", "antigravity-cli", "opencode", "cursor", "vscode", "antigravity", "windsurf", "trae",
                    "jetbrains-logs", "deveco-logs", "homebrew",
                    "android", "android-logs", "android-config", "harmony",
                ]
                guard allowedScopes.contains(scope) else {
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

    static func configuredProjects(configURL: URL, mode: String, selected: String? = nil) throws -> [ProjectSpec] {
        let values = loadPlistDictionary(from: configURL)
        guard !values.isEmpty else { return [] }
        var specs: [ProjectSpec] = []

        for name in ["Android", "Harmony", "Extra"] {
            guard let location = values["\(name)Project"] as? String, !location.isEmpty else { continue }
            let project = try validatedProjectURL(location, keyName: name)
            let roots: [String]

            if mode == "Cache" {
                switch selected {
                case "AndroidLogs":
                    if name == "Harmony" { continue }
                    if name == "Extra", !androidLogRoots.contains(where: { isRealDirectory(project.appendingPathComponent($0)) }) {
                        continue
                    }
                    roots = androidLogRoots
                case "AndroidConfig":
                    if name == "Harmony" { continue }
                    if name == "Extra", !androidConfigCacheRoots.contains(where: { isRealDirectory(project.appendingPathComponent($0)) }) {
                        continue
                    }
                    roots = androidConfigCacheRoots
                case "Harmony":
                    if name == "Android" { continue }
                    if name == "Extra", !harmonyCacheRoots.contains(where: { isRealDirectory(project.appendingPathComponent($0)) }) {
                        continue
                    }
                    roots = harmonyCacheRoots
                default:
                    if name == "Android" {
                        roots = androidLogRoots
                    } else if name == "Harmony" {
                        roots = harmonyCacheRoots
                    } else {
                        roots = (androidLogRoots + harmonyCacheRoots).filter { isRealDirectory(project.appendingPathComponent($0)) }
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

    private static func electronAppCaches(
        name: String,
        appSupportSubpath: String,
        extraProfiles: [String] = [],
        includePartitions: Bool = false,
        includeVSCodeExtras: Bool = false,
        includeServiceWorker: Bool = false
    ) -> [ProjectSpec] {
        let root = Paths.home.appendingPathComponent("Library/Application Support/\(appSupportSubpath)", isDirectory: true)
        guard isNonSymlinkDirectory(root) else { return [] }
        var profiles = ["", "Default"] + extraProfiles
        if includePartitions {
            let partitions = root.appendingPathComponent("Default/Partitions", isDirectory: true)
            if isNonSymlinkDirectory(partitions), let dir = opendir(partitions.path) {
                var partitionNames: [String] = []
                while let entryPtr = readdir(dir) {
                    let entryName = withUnsafePointer(to: entryPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if entryName == "." || entryName == ".." { continue }
                    if isNonSymlinkDirectory(partitions.appendingPathComponent(entryName)) {
                        partitionNames.append(entryName)
                    }
                }
                closedir(dir)
                for pName in partitionNames.sorted() {
                    profiles.append("Default/Partitions/\(pName)")
                }
            }
        }
        var caches = [
            "Cache", "Code Cache", "GPUCache",
            "DawnGraphiteCache", "DawnWebGPUCache",
            "GraphiteDawnCache", "GPUPersistentCache",
        ]
        if includeServiceWorker {
            caches.append("Service Worker/CacheStorage")
        }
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
        if includeVSCodeExtras {
            for extra in ["CachedData", "CachedExtensionVSIXs", "logs"] {
                if seen.insert(extra).inserted {
                    roots.append(extra)
                }
            }
        }
        return [ProjectSpec(name: name, root: root, relativeRoots: roots)]
    }

    private static func ideLogCaches(name: String, logVendorDirs: [String]) -> [ProjectSpec] {
        let logsBase = Paths.home.appendingPathComponent("Library/Logs", isDirectory: true)
        var specs: [ProjectSpec] = []
        for vendor in logVendorDirs {
            let vendorDir = logsBase.appendingPathComponent(vendor, isDirectory: true)
            guard isNonSymlinkDirectory(vendorDir), let dir = opendir(vendorDir.path) else { continue }
            var children: [String] = []
            while let entryPtr = readdir(dir) {
                let childName = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if childName.hasPrefix(".") { continue }
                let childURL = vendorDir.appendingPathComponent(childName)
                if isNonSymlinkDirectory(childURL) {
                    children.append(childName)
                }
            }
            closedir(dir)
            if !children.isEmpty {
                specs.append(ProjectSpec(name: "\(name) (\(vendor))", root: vendorDir, relativeRoots: children.sorted()))
            }
        }
        return specs
    }

    static func agentCaches(scope: String) -> [ProjectSpec] {
        let home = Paths.home
        switch scope {
        case "opencode":
            let envHome = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? ""
            let cacheHome: URL
            if envHome.hasPrefix("/"), envHome != "/", !envHome.split(separator: "/").contains("..") {
                cacheHome = URL(fileURLWithPath: envHome, isDirectory: true)
            } else {
                cacheHome = home.appendingPathComponent(".cache", isDirectory: true)
            }
            return [ProjectSpec(name: "OpenCode", root: cacheHome, relativeRoots: ["opencode"])]
        case "codex":
            return electronAppCaches(name: "Codex", appSupportSubpath: "Codex", extraProfiles: ["codex-browser-app"], includePartitions: true)
        case "claude":
            return electronAppCaches(name: "Claude", appSupportSubpath: "Claude", includeServiceWorker: true)
        case "claude-cli":
            let root = home.appendingPathComponent(".claude", isDirectory: true)
            guard isNonSymlinkDirectory(root) else { return [] }
            return [ProjectSpec(name: "Claude Code CLI", root: root, relativeRoots: ["debug", "shell-snapshots", "file-history", "todos", "statsig", "cache"])]
        case "codex-cli":
            let root = home.appendingPathComponent(".codex", isDirectory: true)
            guard isNonSymlinkDirectory(root) else { return [] }
            return [ProjectSpec(name: "Codex CLI", root: root, relativeRoots: ["log", "logs", "tmp", "cache"])]
        case "antigravity-cli":
            let root = home.appendingPathComponent(".gemini", isDirectory: true)
            guard isNonSymlinkDirectory(root) else { return [] }
            return [ProjectSpec(name: "Gemini / Antigravity CLI", root: root, relativeRoots: ["tmp", "cache", "antigravity/logs"])]
        case "cursor":
            return electronAppCaches(name: "Cursor", appSupportSubpath: "Cursor", includeVSCodeExtras: true)
        case "vscode":
            return electronAppCaches(name: "VS Code", appSupportSubpath: "Code", includeVSCodeExtras: true)
        case "antigravity":
            return electronAppCaches(name: "Antigravity", appSupportSubpath: "Antigravity", includeVSCodeExtras: true)
        case "windsurf":
            return electronAppCaches(name: "Windsurf", appSupportSubpath: "Windsurf", includeVSCodeExtras: true)
        case "trae":
            return electronAppCaches(name: "Trae", appSupportSubpath: "Trae", includeVSCodeExtras: true)
        case "jetbrains-logs":
            return ideLogCaches(name: "IDE 日志", logVendorDirs: ["Google", "JetBrains"])
        case "deveco-logs":
            return ideLogCaches(name: "DevEco 日志", logVendorDirs: ["Huawei"])
        case "homebrew":
            let brewCache = home.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
            guard isNonSymlinkDirectory(brewCache) else { return [] }
            return [ProjectSpec(name: "Homebrew", root: brewCache, relativeRoots: ["downloads", "Cask"])]
        default:
            return []
        }
    }

    private static func hasAnyNonEmptyTarget(in specs: [ProjectSpec]) -> Bool {
        for spec in specs {
            guard isRealDirectory(spec.root) else { continue }
            for rel in spec.relativeRoots {
                if hasNonEmptyDirectory(spec.root.appendingPathComponent(rel)) {
                    return true
                }
            }
        }
        return false
    }

    private static func hasAnySafeSpaceDirectory(configURL: URL) -> Bool {
        let values = loadPlistDictionary(from: configURL)
        let rels = [
            ".migbot/metrics/outbox",
            "spec/a2h/_work",
            "spec/visual-verify/screenshots",
            "spec/.cache",
            "build/release-regression",
        ]
        for label in ["Harmony", "Android", "Extra"] {
            guard let location = values["\(label)Project"] as? String, !location.isEmpty,
                  let project = try? validatedProjectURL(location, keyName: label),
                  isRealDirectory(project) else { continue }
            for rel in rels {
                if hasNonEmptyDirectory(project.appendingPathComponent(rel)) {
                    return true
                }
            }
        }
        return false
    }

    /// 动态探测本机当前实际存在的零构建影响清理项（O(1) 目录存在性检查，未安装或已清空的工具自动隐藏）。
    static func availableDailySafeItems(
        configURL: URL = ToolboxConfig.activeConfigURL,
        showHarmony: Bool = ModuleVisibility.showHarmony
    ) -> [DailySafeItem] {
        var items: [DailySafeItem] = []

        if hasAnySafeSpaceDirectory(configURL: configURL) {
            items.append(DailySafeItem(
                scope: "space",
                title: L("项目空间垃圾与历史归档", "Workspace Junk & Archives"),
                note: L("遥测队列 / spec 产物 / 超期回归批次（默认死保 mapping，支持 --restore 还原）", "Telemetry outbox / spec outputs / old regression batches (keeps mapping, restorable)"),
                tool: .spaceCleanup,
                arguments: [],
                actionName: L("项目空间垃圾清理", "Workspace Junk Cleanup")
            ))
        }

        let toolDefs: [(scope: String, title: String, note: String, requireHarmony: Bool)] = [
            ("codex", "Codex", L("浏览器与渲染缓存，不影响会话、配置与项目构建", "Browser & GPU caches; keeps sessions & builds intact"), false),
            ("codex-cli", "Codex CLI", L("仅清理 ~/.codex 日志与临时缓存，不碰会话、auth.json 与配置", "Logs & temp cache in ~/.codex only; keeps sessions & auth intact"), false),
            ("claude", "Claude Desktop", L("Electron 渲染缓存，不影响账号、会话与配置", "Electron render caches; keeps sessions & config intact"), false),
            ("claude-cli", "Claude Code CLI", L("仅清理 ~/.claude 调试日志、快照与缓存，不碰会话、配置、Memory 与 Skills", "Debug logs, snapshots & cache in ~/.claude only; keeps sessions, config & skills"), false),
            ("antigravity-cli", "Gemini / Antigravity CLI", L("仅清理 ~/.gemini 临时目录与运行日志，不碰凭据、配置与 Skills", "Temp files & logs in ~/.gemini only; keeps credentials, settings & skills"), false),
            ("opencode", "OpenCode", L("本地缓存，下次启动自动重建", "Local cache; auto-rebuilt on next launch"), false),
            ("cursor", "Cursor", L("渲染缓存、扩展安装包缓存与日志，不碰配置与插件", "Render caches, VSIX cache & logs; keeps settings & extensions"), false),
            ("vscode", "VS Code", L("渲染缓存、扩展安装包缓存与日志，不碰配置与插件", "Render caches, VSIX cache & logs; keeps settings & extensions"), false),
            ("antigravity", "Antigravity", L("渲染缓存与运行日志，不影响配置与工作区", "Render caches & logs; keeps settings & workspaces"), false),
            ("windsurf", "Windsurf", L("渲染缓存与运行日志，不影响配置与插件", "Render caches & logs; keeps settings & extensions"), false),
            ("trae", "Trae", L("渲染缓存与运行日志，不影响配置与插件", "Render caches & logs; keeps settings & extensions"), false),
            ("jetbrains-logs", L("Android Studio / JetBrains 日志", "Android Studio / JetBrains Logs"), L("仅清理 IDE 运行日志，绝不触碰索引与编译缓存", "IDE logs only; never touches indexes or build caches"), false),
            ("deveco-logs", L("DevEco Studio 日志", "DevEco Studio Logs"), L("仅清理 DevEco 运行日志，绝不触碰索引与构建缓存", "DevEco logs only; never touches indexes or build caches"), true),
            ("homebrew", L("Homebrew 下载包缓存", "Homebrew Download Cache"), L("仅清理已安装后的 downloads/Cask 安装包残留，不影响已装工具", "Removes leftover downloads/Cask archives; installed formulae untouched"), false),
        ]

        for def in toolDefs {
            if def.requireHarmony && !showHarmony { continue }
            if hasAnyNonEmptyTarget(in: agentCaches(scope: def.scope)) {
                items.append(DailySafeItem(
                    scope: def.scope,
                    title: def.title,
                    note: def.note,
                    tool: .cleanup,
                    arguments: ["--cache", def.scope],
                    actionName: L("清理" + def.title, "Clean " + def.title)
                ))
            }
        }

        if let androidSpecs = try? configuredProjects(configURL: configURL, mode: "Cache", selected: "AndroidLogs"),
           hasAnyNonEmptyTarget(in: androidSpecs) {
            items.append(DailySafeItem(
                scope: "android-logs",
                title: L("Android 编译错误与报告", "Android Error Logs & Reports"),
                note: L("仅 .kotlin/errors 与 build/reports/*，不碰配置缓存", ".kotlin/errors & build/reports/* only; keeps config cache"),
                tool: .cleanup,
                arguments: ["--cache", "android-logs"],
                actionName: L("清理 Android 编译错误与报告", "Clean Android Error Logs & Reports")
            ))
        }

        return items
    }

    // MARK: - Git 反向忽略校验（支持任务取消联动）

    private static func verifyGitRoot(project: URL, ctx: ProcessRunner.NativeTaskContext?) throws -> Bool {
        if ctx?.isCancelled == true { return false }
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        let topResult = Shell.run(gitURL, ["-C", project.path, "rev-parse", "--show-toplevel"], timeout: 10.0, cancelContext: ctx)
        if ctx?.isCancelled == true { return false }
        guard topResult.status == 0 else {
            throw CleanupError.message("无法校验 Git 仓库：\(project.path)")
        }
        let topPath = topResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTop = URL(fileURLWithPath: topPath).resolvingSymlinksInPath().standardizedFileURL
        let resolvedProject = project.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedTop == resolvedProject else {
            throw CleanupError.message("项目路径必须是 Git 工作树根目录：\(project.path)")
        }
        return true
    }

    private static func unignoredSamplesByRoot(
        project: URL,
        roots: [String],
        ctx: ProcessRunner.NativeTaskContext?
    ) throws -> [String: String] {
        if ctx?.isCancelled == true { return [:] }
        guard try verifyGitRoot(project: project, ctx: ctx) else { return [:] }

        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        var protected: [String: String] = [:]
        let flagSets: [[String]] = [["--cached"], ["--others", "--exclude-standard"]]
        for flags in flagSets {
            if ctx?.isCancelled == true { return protected }
            guard let data = Shell.capture(
                gitURL,
                ["-C", project.path, "ls-files", "-z"] + flags + ["--"] + roots,
                timeout: 15.0,
                cancelContext: ctx
            ) else {
                if ctx?.isCancelled == true { return protected }
                throw CleanupError.message("git ls-files 执行失败或超时：\(project.path)")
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

    private static func gitIsIgnored(project: URL, relative: String, ctx: ProcessRunner.NativeTaskContext?) -> Bool {
        if ctx?.isCancelled == true { return false }
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        return Shell.capture(gitURL, ["-C", project.path, "check-ignore", "-q", "--", relative], timeout: 10.0, cancelContext: ctx) != nil
    }

    private static func gitTrackedSet(project: URL, relative: String, ctx: ProcessRunner.NativeTaskContext?) -> Set<String>? {
        if ctx?.isCancelled == true { return nil }
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        guard let data = Shell.capture(gitURL, ["-C", project.path, "ls-files", "-z", "--", relative], timeout: 15.0, cancelContext: ctx) else {
            return nil
        }
        var result = Set<String>()
        for chunk in data.split(separator: 0) where !chunk.isEmpty {
            result.insert(String(decoding: chunk, as: UTF8.self))
        }
        return result
    }

    private static func gitIgnoredSet(project: URL, relatives: [String], ctx: ProcessRunner.NativeTaskContext?) -> Set<String> {
        guard !relatives.isEmpty, ctx?.isCancelled != true else { return [] }
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        var payload = Data()
        for rel in relatives {
            payload.append(contentsOf: rel.utf8)
            payload.append(0)
        }
        guard let data = Shell.capture(
            gitURL,
            ["-C", project.path, "check-ignore", "--stdin", "-z"],
            timeout: 15.0,
            stdinData: payload,
            acceptableStatuses: [0, 1],
            cancelContext: ctx
        ) else {
            return []
        }
        var result = Set<String>()
        for chunk in data.split(separator: 0) where !chunk.isEmpty {
            result.insert(String(decoding: chunk, as: UTF8.self))
        }
        return result
    }

    private static func runningProcessWarning(scope: String?, ctx: ProcessRunner.NativeTaskContext?) -> String? {
        guard let scope else { return nil }
        let map: [String: (pattern: String, label: String)] = [
            "codex": ("Codex", "Codex"),
            "codex-cli": ("codex", "Codex CLI"),
            "claude": ("Claude", "Claude Desktop"),
            "claude-cli": ("claude", "Claude Code CLI"),
            "antigravity-cli": ("gemini", "Gemini / Antigravity CLI"),
            "opencode": ("opencode", "OpenCode"),
            "cursor": ("Cursor.app", "Cursor"),
            "vscode": ("Visual Studio Code.app", "VS Code"),
            "antigravity": ("Antigravity.app", "Antigravity"),
            "windsurf": ("Windsurf.app", "Windsurf"),
            "trae": ("Trae.app", "Trae"),
            "homebrew": ("/brew ", "Homebrew"),
            "android-config": ("GradleDaemon", "Gradle 守护进程"),
            "harmony": ("hvigor", "Hvigor 构建进程"),
        ]
        guard let target = map[scope] else { return nil }
        if ctx?.isCancelled == true { return nil }
        let snapshot = DarwinProcessInspector.captureCommandSnapshot()
        if DarwinProcessInspector.hasProcess(in: snapshot, containing: target.pattern, caseInsensitive: false) {
            return "检测到 \(target.label) 正在运行，建议先退出后再清理。"
        }
        return nil
    }

    // MARK: - 候选目录扫描（支持可选并发，避免嵌套 concurrentPerform）

    static func scanCacheCandidates(
        project: URL,
        roots: [String],
        days: Int,
        requireGit: Bool,
        snapshot: Bool,
        parallel: Bool,
        ctx: ProcessRunner.NativeTaskContext?
    ) throws -> (candidates: [CandidateItem], skipped: [SkippedItem]) {
        let existing = roots.filter { isRealDirectory(project.appendingPathComponent($0)) }
        if existing.isEmpty { return ([], []) }

        let protected = requireGit ? try unignoredSamplesByRoot(project: project, roots: existing, ctx: ctx) : [:]
        if ctx?.isCancelled == true { return ([], []) }
        let nowNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let cutoffNs: Int64? = days > 0 ? nowNs - Int64(days) * 86_400 * 1_000_000_000 : nil

        var results = Array<(relative: String, snap: TreeSnapshot?, size: UInt64, newestNs: Int64, reason: String?)?>(
            repeating: nil,
            count: existing.count
        )

        if parallel && existing.count > 1 {
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: existing.count) { idx in
                if ctx?.isCancelled == true { return }
                let relative = existing[idx]
                let state = inspectTreeState(
                    project: project,
                    relative: relative,
                    protectedSample: protected[relative],
                    snapshot: snapshot,
                    isCancelled: { ctx?.isCancelled == true }
                )
                lock.lock()
                results[idx] = (relative, state.snapshot, state.sizeBytes, state.newestMtimeNs, state.skipReason)
                lock.unlock()
            }
        } else {
            for (idx, relative) in existing.enumerated() {
                if ctx?.isCancelled == true { break }
                let state = inspectTreeState(
                    project: project,
                    relative: relative,
                    protectedSample: protected[relative],
                    snapshot: snapshot,
                    isCancelled: { ctx?.isCancelled == true }
                )
                results[idx] = (relative, state.snapshot, state.sizeBytes, state.newestMtimeNs, state.skipReason)
            }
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

    // MARK: - 历史构建产物盘点（getattrlistbulk 并发替代 du -sk）

    private static func previewHistory(projects: [ProjectSpec], ctx: ProcessRunner.NativeTaskContext) {
        for spec in projects {
            if ctx.isCancelled { return }
            ctx.emit("\(spec.name)  ·  \(spec.root.path)\n")
            guard isRealDirectory(spec.root) else {
                ctx.emit("  项目目录不存在或无权访问。\n")
                continue
            }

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

    // MARK: - 日常安全清理总览（零构建影响 · 无嵌套并发 + 流式输出）

    private static func previewAllCaches(configURL: URL, ctx: ProcessRunner.NativeTaskContext) throws {
        ctx.emit("正在扫描本机存在的日常安全清理项（零构建影响）…\n\n")

        struct SectionDef {
            let title: String
            let projects: [ProjectSpec]
            let requireGit: Bool
        }
        let detected = availableDailySafeItems(configURL: configURL)
        var cacheSections: [SectionDef] = []
        var includeSpace = false
        for item in detected {
            if item.scope == "space" {
                includeSpace = true
            } else if item.scope == "android-logs" {
                cacheSections.append(SectionDef(
                    title: item.title,
                    projects: try configuredProjects(configURL: configURL, mode: "Cache", selected: "AndroidLogs"),
                    requireGit: true
                ))
            } else {
                cacheSections.append(SectionDef(
                    title: item.title,
                    projects: agentCaches(scope: item.scope),
                    requireGit: false
                ))
            }
        }
        if cacheSections.isEmpty && !includeSpace {
            ctx.emit("当前本机未检测到待清理的日常安全缓存项。\n")
            return
        }

        let group = DispatchGroup()
        let emitLock = NSLock()
        var grandTotal: UInt64 = 0
        var grandGroups = 0

        for section in cacheSections {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if ctx.isCancelled { return }
                if section.projects.isEmpty {
                    emitLock.lock()
                    ctx.emit("\(section.title)：未配置\n")
                    emitLock.unlock()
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
                            days: 0,
                            requireGit: section.requireGit,
                            snapshot: false,
                            parallel: false,
                            ctx: ctx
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

                if ctx.isCancelled { return }
                var text = ""
                if sectionGroups == 0 && details.isEmpty {
                    text = "\(section.title)：无可清理缓存\n"
                } else {
                    text = "\(section.title)：\(sectionGroups) 组，共 \(formatSize(sectionBytes))\n"
                    for line in details { text += "\(line)\n" }
                }
                emitLock.lock()
                ctx.emit(text)
                grandTotal &+= sectionBytes
                grandGroups += sectionGroups
                emitLock.unlock()
            }
        }

        // 并行扫描项目空间零构建影响垃圾（migbot_outbox / spec_* / regression）
        if includeSpace {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if ctx.isCancelled { return }
                let spaceSummary = scanSpaceSafeSummary(configURL: configURL, ctx: ctx)
                if ctx.isCancelled { return }
                emitLock.lock()
                ctx.emit(spaceSummary.output)
                grandTotal &+= spaceSummary.bytes
                grandGroups += spaceSummary.count
                emitLock.unlock()
            }
        }

        while group.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if ctx.isCancelled { return }
        }
        if ctx.isCancelled { return }

        ctx.emit("\n日常安全清理合计：\(grandGroups) 项/组，预计可释放约 \(formatSize(grandTotal))。\n")
        ctx.emit("构建速度保护：以上均不影响增量编译与配置缓存；.gradle/configuration-cache、.hvigor/cache 及 Gradle 全局构建缓存已隔离在下方「冷构建级缓存」区域，仅在磁盘告急时手动处理。\n")
    }

    private static func emitImpactNote(scope: String?, days: Int?, ctx: ProcessRunner.NativeTaskContext) {
        switch scope {
        case "codex":
            ctx.emit("影响说明：[零构建影响 · 自动重建] 清理 Codex 浏览器/渲染缓存，不影响会话、配置与项目构建；请先完全退出 Codex。\n")
        case "codex-cli":
            ctx.emit("影响说明：[零构建影响 · 自动重建] 仅清理 ~/.codex 的日志与临时缓存，绝不触碰会话记录、auth.json、config.toml 与 Skills。\n")
        case "claude":
            ctx.emit("影响说明：[零构建影响 · 自动重建] 清理 Claude Desktop 渲染缓存，不影响登录态、会话与配置；请先退出 Claude。\n")
        case "claude-cli":
            ctx.emit("影响说明：[零构建影响 · 自动重建] 仅清理 ~/.claude 的 debug/shell-snapshots/file-history/cache 等可再生缓存，绝不触碰历史会话、settings.json、CLAUDE.md 与 Skills。\n")
        case "antigravity-cli":
            ctx.emit("影响说明：[零构建影响 · 自动重建] 仅清理 ~/.gemini 的 tmp/cache/logs 可再生目录，绝不触碰登录凭据、配置与 Skills。\n")
        case "opencode":
            ctx.emit("影响说明：[零构建影响 · 可重建] 清理 OpenCode 本地缓存，下次启动自动重建；请先退出 OpenCode。\n")
        case "cursor", "vscode", "antigravity", "windsurf", "trae":
            ctx.emit("影响说明：[零构建影响 · 可重建] 仅清理编辑器渲染缓存、VSIX 安装包缓存与日志，不触碰设置、插件与工作区。\n")
        case "jetbrains-logs", "deveco-logs":
            ctx.emit("影响说明：[零构建影响] 仅清理 IDE 运行日志，绝不触碰索引缓存与项目编译缓存。\n")
        case "homebrew":
            ctx.emit("影响说明：[零构建影响] 仅清理 Homebrew 已安装后的 downloads/Cask 安装包残留，不影响已装软件。\n")
        case "android", "android-logs":
            ctx.emit("影响说明：[零构建影响] 仅清理 .kotlin/errors 与 build/reports/* 诊断报告，不触碰 Gradle 配置缓存与增量编译缓存。\n")
        case "android-config":
            ctx.emit("影响说明：[⚠️ 触发冷配置 · 可重建] 清理 .gradle/configuration-cache，下次编译需重新执行 Gradle 配置阶段，构建会短暂变慢，不影响源码与安装包。\n")
        case "harmony":
            ctx.emit("影响说明：[⚠️ 触发冷构建 · 可重建] 清理 .hvigor/cache 与 project_caches，下次编译会退化为冷构建（必要时需重新 Sync），不影响源码与产物。\n")
        default:
            if days == 0 {
                ctx.emit("影响说明：[⚠️ 触发冷构建 · 慎用] 已选择「全部（0 天）」，将清理包含活跃项目在内的 intermediates/kotlin/kspCaches/.transforms，下次编译会退化为全量冷构建。\n")
            } else {
                let d = days ?? defaultProjectDays
                ctx.emit("影响说明：[保护活跃项目增量编译 · 可重建] 仅清理超过 \(d) 天未修改的不活跃模块中间态，当前活跃项目自动跳过，不劣化日常构建速度。\n")
            }
        }
    }

    // MARK: - 主流程：项目构建产物 / 缓存清理

    private static func runProjectCleanup(arguments: [String], configURL: URL, ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        if arguments.contains("--ai") {
            return AICleanupEngine.run(arguments: arguments, configURL: configURL, ctx: ctx)
        }
        do {
            let opts = try parseArguments(arguments)
            let projectDays = opts.days ?? defaultProjectDays

            if opts.cacheScope == "all" {
                guard opts.preview else {
                    throw CleanupError.message("--cache all 仅支持 --preview 模式。")
                }
                try previewAllCaches(configURL: configURL, ctx: ctx)
                return ctx.isCancelled ? 130 : 0
            }

            let projectCacheMap: [String: String] = [
                "android": "AndroidLogs",
                "android-logs": "AndroidLogs",
                "android-config": "AndroidConfig",
                "harmony": "Harmony",
            ]
            let projectCache = opts.cacheScope.flatMap { projectCacheMap[$0] }
            let agentCache = opts.cacheScope != nil && projectCache == nil
            let isZeroImpactLogScope = (opts.cacheScope == "android" || opts.cacheScope == "android-logs")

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
                    let label = projectCache.hasPrefix("Android") ? "Android" : projectCache
                    ctx.emit("请在 toolbox.local.plist 中配置 \(label)Project。\n")
                } else {
                    ctx.emit("请在 toolbox.local.plist 中配置项目路径和对应的目录列表。\n")
                }
                return 0
            }

            if opts.history {
                previewHistory(projects: projects, ctx: ctx)
                return ctx.isCancelled ? 130 : 0
            }

            // 指定具体缓存范围（包括冷构建级 android-config / harmony）且未显式传 --days 时，默认不按 21 天阈值跳过
            let days = opts.cacheScope != nil ? (opts.days ?? 0) : projectDays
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
                ctx.emit("正在扫描 \(spec.name)…\n")
                do {
                    let (candidates, skipped) = try scanCacheCandidates(
                        project: spec.root,
                        roots: spec.relativeRoots,
                        days: days,
                        requireGit: !agentCache,
                        snapshot: needSnapshot,
                        parallel: true,
                        ctx: ctx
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
            if let historyScope = opts.cacheScope,
               let hint = AICleanupEngine.CleanHistoryStore.reboundHint(scope: historyScope, currentBytes: totalBytes) {
                ctx.emit("\(hint)\n")
            }
            emitImpactNote(scope: opts.cacheScope, days: opts.cacheScope == nil ? days : nil, ctx: ctx)
            if opts.preview {
                return 0
            }

            if let warning = runningProcessWarning(scope: opts.cacheScope, ctx: ctx) {
                ctx.emit("提示：\(warning)\n")
            }
            if agentCache {
                ctx.emit("请完全退出对应的 Agent 工具及其后台进程。下次启动可能需要重新生成或下载缓存。\n")
            } else if !isZeroImpactLogScope {
                ctx.emit("请先结束相关项目正在运行的构建和 IDE 同步。\n")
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

            ctx.emit("已确认，正在并发复核目录快照并移入废纸篓…\n")

            var batchURL: URL?
            var moved = 0
            var movedBytes: UInt64 = 0
            let groupedByProject = Dictionary(grouping: plan, by: \.projectName)
            let orderedNames = projects.map(\.name)

            for projectName in orderedNames {
                guard let entries = groupedByProject[projectName], let firstRoot = entries.first?.projectRoot else { continue }
                let roots = entries.map(\.relative)
                let protected = agentCache ? [:] : try unignoredSamplesByRoot(project: firstRoot, roots: roots, ctx: ctx)
                if ctx.isCancelled { return 130 }

                // 并发复核快照，避免确认后单线程重扫导致界面卡顿
                var matched = Array<Bool>(repeating: false, count: entries.count)
                let verifyLock = NSLock()
                DispatchQueue.concurrentPerform(iterations: entries.count) { idx in
                    if ctx.isCancelled { return }
                    let entry = entries[idx]
                    let current = inspectTreeState(
                        project: entry.projectRoot,
                        relative: entry.relative,
                        protectedSample: protected[entry.relative],
                        snapshot: true,
                        isCancelled: { ctx.isCancelled }
                    )
                    let ok = current.snapshot == entry.snapshot
                    verifyLock.lock()
                    matched[idx] = ok
                    verifyLock.unlock()
                }
                if ctx.isCancelled { return 130 }

                for (idx, entry) in entries.enumerated() {
                    if ctx.isCancelled { return 130 }
                    guard matched[idx] else {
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
                        movedBytes &+= entry.snapshot.sizeBytes
                    } catch {
                        ctx.emit("移动失败：\(source.path)（\(error.localizedDescription)）\n")
                    }
                }
            }

            if let historyScope = opts.cacheScope, moved > 0 {
                AICleanupEngine.CleanHistoryStore.record(scope: historyScope, movedBytes: movedBytes, movedCount: moved)
            }
            ctx.emit("已移动 \(moved)/\(plan.count) 组。清空对应的废纸篓批次后才会释放空间。\n")
            return 0
        } catch {
            ctx.emit("清理停止：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    // MARK: - 原生 Gradle 全局缓存清理（APFS getattrlistbulk 极速扫描）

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

        ctx.emit("正在快速扫描 Gradle 全局构建缓存：\(cacheURL.path)…\n")
        let identity = "\(st.st_dev):\(st.st_ino):\(st.st_mtimespec.tv_sec):\(st.st_ctimespec.tv_sec)"
        let stats = diskUsageStats(at: cacheURL.path, isCancelled: { ctx.isCancelled })
        if ctx.isCancelled { return 130 }
        ctx.emit("\(formatSize(stats.bytes))（约 \(stats.fileCount) 个缓存文件）\t\(cacheURL.path)\n")
        ctx.emit("影响说明：[⚠️ 触发跨分支/首次冷构建 · 可重建] 清理 Gradle 全局任务输出缓存，不影响已下载的依赖库（jars/poms）与源码；移走后下次构建无法命中本地缓存，会明显变慢。\n")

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

    // MARK: - 原生项目空间零构建影响清理（替代 Python 脚本热路径，兼容 JSONL 账本与 --restore）

    private struct SpaceCategoryDef {
        let key: String
        let label: String
        let defaultDays: Int
        let explain: String
    }

    private static let safeSpaceCategories: [SpaceCategoryDef] = [
        SpaceCategoryDef(
            key: "migbot_outbox",
            label: "migbot 遥测队列",
            defaultDays: 30,
            explain: "[零构建影响 · 仅丢弃死信统计] 保留 .sent 记录，不影响迁移、构建或开发功能。"
        ),
        SpaceCategoryDef(
            key: "spec_work",
            label: "spec/a2h/_work 运行时产物",
            defaultDays: 30,
            explain: "[零构建影响 · 历史验收留档] 清理超期批次 .hap 与验证日志，不影响当前代码与构建。"
        ),
        SpaceCategoryDef(
            key: "spec_screenshots",
            label: "spec 验证截图",
            defaultDays: 30,
            explain: "[零构建影响 · 历史视觉对比] 清理超期 UI 验证截图，不影响构建与后续验证。"
        ),
        SpaceCategoryDef(
            key: "spec_cache",
            label: "spec/.cache 历史索引",
            defaultDays: 14,
            explain: "[零构建影响] 清理旧轮次索引快照，当前活跃索引 tree_now.json 默认受保护。"
        ),
        SpaceCategoryDef(
            key: "regression",
            label: "release-regression 回归批次",
            defaultDays: 30,
            explain: "[零构建影响 · 保留 mapping] 仅清理超期原始包与日志，默认死保所有 *mapping* 崩溃符号表。"
        ),
    ]

    private struct SpaceItem {
        let category: String
        let projectName: String
        let projectRoot: URL
        let path: URL
        let relative: String
        let bytes: UInt64
        let isDir: Bool
    }

    private struct SpaceGroup {
        let projectName: String
        let projectRoot: URL
        var items: [SpaceItem]
        var skipped: [(name: String, reason: String)]
    }

    private static func safeSpaceRelative(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/").map(String.init)
        guard !relative.isEmpty, !relative.hasPrefix("/"), !parts.isEmpty else { return false }
        for part in parts {
            if part == "." || part == ".." || forbiddenSpaceParts.contains(part) { return false }
        }
        return true
    }

    /// 零分配解析 outbox 文件名前缀（YYYYMMDDTHHMMSS / YYYYMMDD，UTC），避免在万级文件循环中创建 DateFormatter。
    private static func parseOutboxTimestamp(_ name: String) -> TimeInterval? {
        let bytes = Array(name.utf8)
        guard bytes.count >= 8 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int32? {
            var value: Int32 = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 48 && b <= 57 else { return nil }
                value = value * 10 + Int32(b - 48)
            }
            return value
        }
        guard let year = digits(0, 4),
              let month = digits(4, 2), (1...12).contains(month),
              let day = digits(6, 2), (1...31).contains(day) else { return nil }
        var hour: Int32 = 0
        var minute: Int32 = 0
        var second: Int32 = 0
        if bytes.count >= 15 && bytes[8] == 84 {
            if let h = digits(9, 2), (0...23).contains(h),
               let m = digits(11, 2), (0...59).contains(m),
               let s = digits(13, 2), (0...59).contains(s) {
                hour = h
                minute = m
                second = s
            }
        }
        var t = tm()
        t.tm_year = year - 1900
        t.tm_mon = month - 1
        t.tm_mday = day
        t.tm_hour = hour
        t.tm_min = minute
        t.tm_sec = second
        let ts = timegm(&t)
        return ts == -1 ? nil : TimeInterval(ts)
    }

    private static func scanSpaceOutbox(
        projectName: String,
        project: URL,
        days: Int,
        ctx: ProcessRunner.NativeTaskContext?
    ) -> (items: [SpaceItem], skipped: [(String, String)]) {
        let relative = ".migbot/metrics/outbox"
        let outbox = project.appendingPathComponent(relative, isDirectory: true)
        guard isNonSymlinkDirectory(outbox) else { return ([], []) }
        guard safeSpaceRelative(relative), !hasSymlinkInChain(outbox) else {
            return ([], [(relative, "路径不安全")])
        }
        if let protected = (try? unignoredSamplesByRoot(project: project, roots: [relative], ctx: ctx))?[relative] {
            return ([], [(relative, "含受保护或未忽略文件（如 \(protected)），拒绝清理")])
        }
        guard gitIsIgnored(project: project, relative: relative, ctx: ctx) else {
            return ([], [(relative, "未被 git 忽略，拒绝清理")])
        }

        let cutoff = Date().timeIntervalSince1970 - Double(days) * 86_400
        var items: [SpaceItem] = []
        var skipped: [(String, String)] = []
        guard let dir = opendir(outbox.path) else { return ([], [(relative, "无法读取目录")]) }
        defer { closedir(dir) }
        var iterCount = 0
        while let entryPtr = readdir(dir) {
            iterCount += 1
            if (iterCount & 255) == 0 && ctx?.isCancelled == true { break }
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name.hasPrefix(".") { continue }
            let fullPath = outbox.appendingPathComponent(name)
            var st = stat()
            guard lstat(fullPath.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            guard let stamp = parseOutboxTimestamp(name) else {
                skipped.append((name, "文件名无时间戳"))
                continue
            }
            if stamp >= cutoff { continue }
            items.append(SpaceItem(
                category: "migbot_outbox",
                projectName: projectName,
                projectRoot: project,
                path: fullPath,
                relative: "\(relative)/\(name)",
                bytes: UInt64(max(0, st.st_size)),
                isDir: false
            ))
        }
        return (items, skipped)
    }

    private static func scanSpaceIgnoredFiles(
        category: String,
        projectName: String,
        project: URL,
        relative: String,
        days: Int,
        protectedNames: Set<String>,
        ctx: ProcessRunner.NativeTaskContext?
    ) -> (items: [SpaceItem], skipped: [(String, String)]) {
        let target = project.appendingPathComponent(relative, isDirectory: true)
        guard isNonSymlinkDirectory(target) else { return ([], []) }
        guard safeSpaceRelative(relative), !hasSymlinkInChain(target) else {
            return ([], [(relative, "路径不安全")])
        }
        guard let tracked = gitTrackedSet(project: project, relative: relative, ctx: ctx) else {
            return ([], [(relative, "无法判定 git 跟踪状态，保守跳过")])
        }
        if ctx?.isCancelled == true { return ([], []) }

        let cutoffNs = Int64((Date().timeIntervalSince1970 - Double(days) * 86_400) * 1_000_000_000)
        var candidates: [(rel: String, url: URL, size: UInt64)] = []
        var skipped: [(String, String)] = []
        var pending: [(abs: String, rel: String)] = [(target.path, relative)]

        while let (currentAbs, currentRel) = pending.popLast() {
            if ctx?.isCancelled == true { return ([], []) }
            guard let dir = opendir(currentAbs) else { continue }
            var iterCount = 0
            while let entryPtr = readdir(dir) {
                iterCount += 1
                if (iterCount & 255) == 0 && ctx?.isCancelled == true {
                    closedir(dir)
                    return ([], [])
                }
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let childAbs = currentAbs + "/" + name
                let childRel = currentRel + "/" + name
                var st = stat()
                guard lstat(childAbs, &st) == 0 else { continue }
                let ftype = st.st_mode & S_IFMT
                if ftype == S_IFLNK { continue }
                if ftype == S_IFDIR {
                    pending.append((childAbs, childRel))
                    continue
                }
                guard ftype == S_IFREG else { continue }
                if protectedNames.contains(name) {
                    skipped.append((childRel, "当前活跃索引，默认保护"))
                    continue
                }
                if tracked.contains(childRel) { continue }
                if mtimeNanoseconds(st) >= cutoffNs { continue }
                candidates.append((childRel, URL(fileURLWithPath: childAbs), UInt64(max(0, st.st_size))))
            }
            closedir(dir)
        }

        if candidates.isEmpty { return ([], skipped) }
        let ignored = gitIgnoredSet(project: project, relatives: candidates.map(\.rel), ctx: ctx)
        var items: [SpaceItem] = []
        for cand in candidates {
            if ignored.contains(cand.rel) {
                items.append(SpaceItem(
                    category: category,
                    projectName: projectName,
                    projectRoot: project,
                    path: cand.url,
                    relative: cand.rel,
                    bytes: cand.size,
                    isDir: false
                ))
            } else {
                skipped.append((cand.rel, "未被 git 忽略"))
            }
        }
        if !tracked.isEmpty {
            skipped.append((relative, "目录内 \(tracked.count) 个 tracked 文件已保护"))
        }
        return (items, skipped)
    }

    private static func scanSpaceRegression(
        projectName: String,
        project: URL,
        days: Int,
        ctx: ProcessRunner.NativeTaskContext?
    ) -> (items: [SpaceItem], skipped: [(String, String)]) {
        let relative = "build/release-regression"
        let root = project.appendingPathComponent(relative, isDirectory: true)
        guard isNonSymlinkDirectory(root) else { return ([], []) }
        guard safeSpaceRelative(relative), !hasSymlinkInChain(root) else {
            return ([], [(relative, "路径不安全")])
        }
        if let protected = (try? unignoredSamplesByRoot(project: project, roots: [relative], ctx: ctx))?[relative] {
            return ([], [(relative, "含受保护或未忽略文件（如 \(protected)），拒绝清理")])
        }
        guard gitIsIgnored(project: project, relative: relative, ctx: ctx) else {
            return ([], [(relative, "未被 git 忽略")])
        }

        let nowNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        let cutoffNs = nowNs - Int64(days) * 86_400 * 1_000_000_000
        var items: [SpaceItem] = []
        var skipped: [(String, String)] = []
        var keptMapping = 0

        guard let dir = opendir(root.path) else { return ([], [(relative, "无法读取目录")]) }
        var batchNames: [String] = []
        while let entryPtr = readdir(dir) {
            let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if !name.hasPrefix(".") { batchNames.append(name) }
        }
        closedir(dir)

        for batchName in batchNames.sorted() {
            if ctx?.isCancelled == true { return ([], []) }
            let batchURL = root.appendingPathComponent(batchName, isDirectory: true)
            guard isNonSymlinkDirectory(batchURL) else { continue }
            let stats = fastPreviewTreeState(root: batchURL, isCancelled: { ctx?.isCancelled == true })
            if stats.skipReason == "任务已取消" { return ([], []) }
            if let reason = stats.skipReason, reason != "目录为空" {
                skipped.append((batchName, reason))
                continue
            }
            if stats.fileCount == 0 { continue }
            if stats.newestMtimeNs >= cutoffNs {
                let age = max(0.0, Double(nowNs - stats.newestMtimeNs) / Double(86_400 * 1_000_000_000))
                skipped.append((batchName, String(format: "%.1f 天前修改，未满 %d 天", age, days)))
                continue
            }

            // 默认保留所有 *mapping* 文件
            var pending: [(abs: String, rel: String)] = [(batchURL.path, "\(relative)/\(batchName)")]
            while let (curAbs, curRel) = pending.popLast() {
                if ctx?.isCancelled == true { return ([], []) }
                guard let subDir = opendir(curAbs) else { continue }
                var subIter = 0
                while let subPtr = readdir(subDir) {
                    subIter += 1
                    if (subIter & 255) == 0 && ctx?.isCancelled == true {
                        closedir(subDir)
                        return ([], [])
                    }
                    let subName = withUnsafePointer(to: subPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if subName == "." || subName == ".." { continue }
                    let childAbs = curAbs + "/" + subName
                    let childRel = curRel + "/" + subName
                    var st = stat()
                    guard lstat(childAbs, &st) == 0 else { continue }
                    let ftype = st.st_mode & S_IFMT
                    if ftype == S_IFLNK { continue }
                    if ftype == S_IFDIR {
                        pending.append((childAbs, childRel))
                    } else if ftype == S_IFREG {
                        if subName.lowercased().contains("mapping") {
                            keptMapping += 1
                            continue
                        }
                        items.append(SpaceItem(
                            category: "regression",
                            projectName: projectName,
                            projectRoot: project,
                            path: URL(fileURLWithPath: childAbs),
                            relative: childRel,
                            bytes: UInt64(max(0, st.st_size)),
                            isDir: false
                        ))
                    }
                }
                closedir(subDir)
            }
        }
        if keptMapping > 0 {
            skipped.append(("mapping 文件", "已保留 \(keptMapping) 个崩溃符号化映射"))
        }
        return (items, skipped)
    }

    private static func buildSafeSpacePlan(
        configURL: URL,
        daysOverride: Int?,
        ctx: ProcessRunner.NativeTaskContext?
    ) -> [String: [SpaceGroup]] {
        let values = loadPlistDictionary(from: configURL)
        var plan: [String: [SpaceGroup]] = [:]

        for label in ["Harmony", "Android", "Extra"] {
            if ctx?.isCancelled == true { break }
            guard let location = values["\(label)Project"] as? String, !location.isEmpty,
                  let project = try? validatedProjectURL(location, keyName: label),
                  isRealDirectory(project) else { continue }
            guard (try? verifyGitRoot(project: project, ctx: ctx)) == true else { continue }

            let outboxDays = daysOverride ?? 30
            let (outboxItems, outboxSkipped) = scanSpaceOutbox(projectName: label, project: project, days: outboxDays, ctx: ctx)
            if !outboxItems.isEmpty || !outboxSkipped.isEmpty {
                plan["migbot_outbox", default: []].append(SpaceGroup(projectName: label, projectRoot: project, items: outboxItems, skipped: outboxSkipped))
            }

            let specDefs: [(key: String, rel: String, defaultDays: Int, protected: Set<String>)] = [
                ("spec_work", "spec/a2h/_work", 30, []),
                ("spec_screenshots", "spec/visual-verify/screenshots", 30, []),
                ("spec_cache", "spec/.cache", 14, ["tree_now.json"]),
            ]
            for def in specDefs {
                if ctx?.isCancelled == true { break }
                let (items, skipped) = scanSpaceIgnoredFiles(
                    category: def.key,
                    projectName: label,
                    project: project,
                    relative: def.rel,
                    days: daysOverride ?? def.defaultDays,
                    protectedNames: def.protected,
                    ctx: ctx
                )
                if !items.isEmpty || !skipped.isEmpty {
                    plan[def.key, default: []].append(SpaceGroup(projectName: label, projectRoot: project, items: items, skipped: skipped))
                }
            }

            if ctx?.isCancelled == true { break }
            let (regItems, regSkipped) = scanSpaceRegression(projectName: label, project: project, days: daysOverride ?? 30, ctx: ctx)
            if !regItems.isEmpty || !regSkipped.isEmpty {
                plan["regression", default: []].append(SpaceGroup(projectName: label, projectRoot: project, items: regItems, skipped: regSkipped))
            }
        }
        return plan
    }

    private static func scanSpaceSafeSummary(
        configURL: URL,
        ctx: ProcessRunner.NativeTaskContext
    ) -> (output: String, bytes: UInt64, count: Int) {
        let plan = buildSafeSpacePlan(configURL: configURL, daysOverride: nil, ctx: ctx)
        var totalBytes: UInt64 = 0
        var totalCount = 0
        var lines: [String] = []

        for cat in safeSpaceCategories {
            guard let groups = plan[cat.key] else { continue }
            let catBytes = groups.reduce(UInt64(0)) { $0 &+ $1.items.reduce(UInt64(0)) { $0 &+ $1.bytes } }
            let catCount = groups.reduce(0) { $0 + $1.items.count }
            if catCount > 0 {
                lines.append("  \(padLeft(formatSize(catBytes), width: 10))  \(cat.label)（\(catCount) 项）")
                totalBytes &+= catBytes
                totalCount += catCount
            }
        }
        if lines.isEmpty {
            return ("项目空间垃圾（遥测/spec/历史回归）：无可清理项\n", 0, 0)
        }
        let header = "项目空间垃圾（零构建影响）：\(totalCount) 项，共 \(formatSize(totalBytes))\n"
        return (header + lines.joined(separator: "\n") + "\n", totalBytes, totalCount)
    }

    private static func runSpaceCleanup(arguments: [String], configURL: URL, ctx: ProcessRunner.NativeTaskContext) -> Int32 {
        var preview = false
        var confirmStdin = false
        var daysOverride: Int?
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--preview": preview = true
            case "--confirm-stdin": confirmStdin = true
            case "--days":
                guard i + 1 < arguments.count, let value = Int(arguments[i + 1]), value >= 0 else {
                    ctx.emit("--days 需要非负整数参数。\n", isError: true)
                    return 2
                }
                i += 1
                daysOverride = value
            default:
                ctx.emit("不支持的参数：\(arg)\n", isError: true)
                return 2
            }
            i += 1
        }

        ctx.emit("配置：\(configURL.path)\n")
        ctx.emit("正在扫描项目空间零构建影响垃圾（遥测队列、spec 产物、历史回归批次）…\n")
        let plan = buildSafeSpacePlan(configURL: configURL, daysOverride: daysOverride, ctx: ctx)
        if ctx.isCancelled { return 130 }

        var grandBytes: UInt64 = 0
        var grandCount = 0
        var allItems: [SpaceItem] = []

        for cat in safeSpaceCategories {
            guard let groups = plan[cat.key], !groups.isEmpty else { continue }
            let catBytes = groups.reduce(UInt64(0)) { $0 &+ $1.items.reduce(UInt64(0)) { $0 &+ $1.bytes } }
            let catCount = groups.reduce(0) { $0 + $1.items.count }
            ctx.emit("\n■ \(cat.label)：\(catCount) 项，\(formatSize(catBytes))\n")
            ctx.emit("  \(cat.explain)\n")
            for group in groups {
                let sorted = group.items.sorted { $0.bytes > $1.bytes }
                for item in sorted.prefix(8) {
                    ctx.emit("    \(padLeft(formatSize(item.bytes), width: 10))  \(group.projectName)/\(item.relative)\n")
                }
                if sorted.count > 8 {
                    let restBytes = sorted.dropFirst(8).reduce(UInt64(0)) { $0 &+ $1.bytes }
                    ctx.emit("    \(padLeft("", width: 10))  … 另有 \(sorted.count - 8) 项，\(formatSize(restBytes))\n")
                }
                for (name, reason) in group.skipped.prefix(6) {
                    ctx.emit("    [跳过] \(name)：\(reason)\n")
                }
                if group.skipped.count > 6 {
                    ctx.emit("    [跳过] … 另有 \(group.skipped.count - 6) 项被跳过\n")
                }
                allItems.append(contentsOf: group.items)
            }
            grandBytes &+= catBytes
            grandCount += catCount
        }

        if grandCount == 0 {
            ctx.emit("\n没有符合条件的项目空间垃圾（构建中间态与冷构建缓存已隔离，不在此项清理）。\n")
            return 0
        }

        ctx.emit("\n合计 \(grandCount) 项，预计可释放 \(formatSize(grandBytes))。\n")
        ctx.emit("构建速度保护：本次仅清理零构建影响类目，保留所有 *mapping* 与当前活跃索引，不触碰增量编译缓存。\n")

        if preview || !confirmStdin {
            ctx.emit("这是预览。移入废纸篓后、清空前可用 ./清理项目空间.command --restore latest --apply 一键还原。\n")
            return 0
        }

        if allItems.contains(where: { $0.category == "migbot_outbox" }) {
            if let warn = runningProcessWarning(scope: "codex", ctx: ctx) {
                ctx.emit("提示：\(warn)\n")
            }
        }
        let confirmed = ctx.waitForConfirmation(prompt: "输入 CLEAN 移到废纸篓，直接回车取消：\n")
        if ctx.isCancelled { return 130 }
        guard confirmed else {
            ctx.emit("已取消。\n")
            return 0
        }

        let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
        guard isNonSymlinkDirectory(trash) else {
            ctx.emit("无法使用废纸篓：\(trash.path)\n", isError: true)
            return 1
        }

        do {
            let batch = try createTempDirectory(prefix: "项目空间清理-", in: trash)
            ctx.emit("\n废纸篓批次：\(batch.lastPathComponent)\n")

            var moved = 0
            var movedBytes: UInt64 = 0
            var failed: [(String, String)] = []
            var ledgerEntries: [[String: Any]] = []
            var bulkHandledProjects = Set<String>()
            var pruneRoots = Set<URL>()

            // 批量通道：对 migbot_outbox 若全部非隐藏文件都命中，直接整目录原子 rename
            let outboxByProject = Dictionary(grouping: allItems.filter { $0.category == "migbot_outbox" }, by: \.projectName)
            for (projName, candidates) in outboxByProject {
                guard let first = candidates.first else { continue }
                let outbox = first.projectRoot.appendingPathComponent(".migbot/metrics/outbox", isDirectory: true)
                guard isNonSymlinkDirectory(outbox), let dir = opendir(outbox.path) else { continue }
                var totalFiles = 0
                var hasExtra = false
                var bulkIter = 0
                while let entryPtr = readdir(dir) {
                    bulkIter += 1
                    if (bulkIter & 255) == 0 && ctx.isCancelled {
                        closedir(dir)
                        return 130
                    }
                    let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if name == "." || name == ".." || name == ".sent" || name == ".flush.lock" { continue }
                    var st = stat()
                    if !name.hasPrefix("."), lstat(outbox.appendingPathComponent(name).path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                        totalFiles += 1
                    } else {
                        hasExtra = true
                    }
                }
                closedir(dir)

                guard !hasExtra && totalFiles == candidates.count else { continue }
                let destDir = batch.appendingPathComponent(projName).appendingPathComponent("migbot_outbox", isDirectory: true)
                let target = destDir.appendingPathComponent("outbox", isDirectory: true)
                let staging = outbox.deletingLastPathComponent().appendingPathComponent(".outbox-new-\(getpid())", isDirectory: true)
                try? FileManager.default.removeItem(at: staging)
                do {
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: staging.appendingPathComponent(".flush.lock").path, contents: Data())
                    guard rename(outbox.path, target.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    let oldSent = target.appendingPathComponent(".sent", isDirectory: true)
                    let newSent = staging.appendingPathComponent(".sent", isDirectory: true)
                    if isNonSymlinkDirectory(oldSent) {
                        guard rename(oldSent.path, newSent.path) == 0 else {
                            _ = rename(target.path, outbox.path)
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    } else {
                        try FileManager.default.createDirectory(at: newSent, withIntermediateDirectories: true)
                    }
                    guard rename(staging.path, outbox.path) == 0 else {
                        _ = rename(newSent.path, oldSent.path)
                        _ = rename(target.path, outbox.path)
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    bulkHandledProjects.insert(projName)
                    for item in candidates {
                        moved += 1
                        movedBytes &+= item.bytes
                        ledgerEntries.append([
                            "category": item.category,
                            "project": item.projectName,
                            "path": item.path.path,
                            "relative": item.relative,
                            "bytes": item.bytes,
                            "is_dir": false,
                            "trash": target.appendingPathComponent(item.path.lastPathComponent).path,
                        ])
                    }
                    ctx.emit("  批量移动 \(projName)/migbot_outbox：\(candidates.count) 项（整目录 rename）\n")
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    failed.append((outbox.path, error.localizedDescription))
                }
            }

            var madeDirs = Set<String>()
            for item in allItems {
                if ctx.isCancelled { return 130 }
                if item.category == "migbot_outbox" && bulkHandledProjects.contains(item.projectName) { continue }
                var st = stat()
                guard lstat(item.path.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else {
                    failed.append((item.path.path, "源已变化"))
                    continue
                }
                let destination = batch
                    .appendingPathComponent(item.projectName)
                    .appendingPathComponent(item.category)
                    .appendingPathComponent(item.relative)
                let parent = destination.deletingLastPathComponent()
                do {
                    if madeDirs.insert(parent.path).inserted {
                        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    guard rename(item.path.path, destination.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    moved += 1
                    movedBytes &+= item.bytes
                    ledgerEntries.append([
                        "category": item.category,
                        "project": item.projectName,
                        "path": item.path.path,
                        "relative": item.relative,
                        "bytes": item.bytes,
                        "is_dir": item.isDir,
                        "trash": destination.path,
                    ])
                    if item.category == "spec_work" {
                        pruneRoots.insert(item.projectRoot.appendingPathComponent("spec/a2h/_work", isDirectory: true))
                    } else if item.category == "spec_screenshots" {
                        pruneRoots.insert(item.projectRoot.appendingPathComponent("spec/visual-verify/screenshots", isDirectory: true))
                    } else if item.category == "regression" {
                        pruneRoots.insert(item.projectRoot.appendingPathComponent("build/release-regression", isDirectory: true))
                    }
                } catch {
                    failed.append((item.path.path, error.localizedDescription))
                }
            }

            let pruned = pruneRoots.reduce(0) { $0 + pruneEmptySubdirs(under: $1) }
            let ledgerPath = writeSpaceLedger(entries: ledgerEntries, totalBytes: movedBytes, batchName: batch.lastPathComponent)
            ctx.emit("已移动 \(moved)/\(allItems.count) 项，\(formatSize(movedBytes))。\n")
            if pruned > 0 {
                ctx.emit("顺手清理了 \(pruned) 个已变空的子目录。\n")
            }
            if !failed.isEmpty {
                ctx.emit("失败 \(failed.count) 项：\n")
                for (path, reason) in failed.prefix(10) {
                    ctx.emit("  \(path)：\(reason)\n")
                }
            }
            if let ledgerPath {
                ctx.emit("账本：\(ledgerPath.path)\n")
            }
            ctx.emit("如需还原：./清理项目空间.command --restore \(batch.lastPathComponent) --apply\n")
            ctx.emit("清空废纸篓批次 \(batch.lastPathComponent) 后才会真正释放 \(formatSize(movedBytes))。\n")
            return 0
        } catch {
            ctx.emit("清理停止：\(error.localizedDescription)\n", isError: true)
            return 1
        }
    }

    private static func pruneEmptySubdirs(under root: URL) -> Int {
        guard isNonSymlinkDirectory(root) else { return 0 }
        var dirs: [URL] = []
        var stack: [URL] = [root]
        while let current = stack.popLast() {
            guard let dir = opendir(current.path) else { continue }
            while let entryPtr = readdir(dir) {
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let child = current.appendingPathComponent(name)
                if isNonSymlinkDirectory(child) {
                    dirs.append(child)
                    stack.append(child)
                }
            }
            closedir(dir)
        }
        var removed = 0
        for candidate in dirs.reversed() {
            if rmdir(candidate.path) == 0 {
                removed += 1
            }
        }
        return removed
    }

    private static func writeSpaceLedger(entries: [[String: Any]], totalBytes: UInt64, batchName: String) -> URL? {
        let ledgerURL = Paths.home.appendingPathComponent("Library/Logs/DeveloperToolbox/space-cleanup.jsonl")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let record: [String: Any] = [
            "time": formatter.string(from: Date()),
            "mode": "apply",
            "batch": batchName,
            "total_bytes": totalBytes,
            "total_human": formatSize(totalBytes),
            "count": entries.count,
            "entries": entries,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: []),
              var line = String(data: data, encoding: .utf8) else { return nil }
        line.append("\n")
        do {
            try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: ledgerURL.path) {
                let handle = try FileHandle(forWritingTo: ledgerURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } else {
                try Data(line.utf8).write(to: ledgerURL, options: .atomic)
            }
            return ledgerURL
        } catch {
            return nil
        }
    }

    static func createTempDirectory(prefix: String, in parent: URL) throws -> URL {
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

        // 2. 临时目录扫描（getattrlistbulk + SHA256 快照复核 + 硬链接去重 + 符号链接拦截）
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-cleanup-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        do {
            let buildDir = tempBase.appendingPathComponent("app/build", isDirectory: true)
            try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
            let sampleFile = buildDir.appendingPathComponent("sample.bin")
            try Data(repeating: 0xAB, count: 4096).write(to: sampleFile)

            // 构造不同长度的文件名以覆盖 getattrlistbulk 的 4 字节未对齐偏移
            let extraNames = ["a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg", "abcdefgh", "abcdefghi", "abcdefghijklm"]
            for name in extraNames {
                try Data(repeating: 0x55, count: 16).write(to: buildDir.appendingPathComponent(name))
            }
            let expectedBytes: UInt64 = 4096 + UInt64(extraNames.count * 16)
            let expectedFiles = 1 + extraNames.count

            // 预览极速路径（getattrlistbulk）与快照路径结果一致性检查
            let previewState = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: false)
            let first = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            let usage = diskUsageStats(at: buildDir.path)
            guard let snap1 = first.snapshot,
                  previewState.sizeBytes == expectedBytes,
                  previewState.newestMtimeNs == first.newestMtimeNs,
                  previewState.skipReason == nil,
                  first.sizeBytes == expectedBytes,
                  first.skipReason == nil,
                  usage.bytes >= expectedBytes,
                  usage.fileCount == expectedFiles else {
                return false
            }

            // 硬链接去重检查
            let hardLink = buildDir.appendingPathComponent("sample-hardlink.bin")
            try FileManager.default.linkItem(at: sampleFile, to: hardLink)
            let usageWithHardLink = diskUsageStats(at: buildDir.path)
            guard usageWithHardLink.bytes == usage.bytes, usageWithHardLink.fileCount == expectedFiles + 1 else {
                return false
            }
            try FileManager.default.removeItem(at: hardLink)

            // 相同状态下快照必须一致
            let second = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            guard second.snapshot == snap1 else { return false }

            // 修改文件后快照必须发生变化，防止误删变更后的目录
            try Data(repeating: 0xCD, count: 8192).write(to: sampleFile)
            let third = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: nil, snapshot: true)
            guard let snap3 = third.snapshot, snap3 != snap1, third.sizeBytes == expectedBytes + 4096 else {
                return false
            }

            // 零分配时间戳解析检查
            guard parseOutboxTimestamp("20260115T083000-event.json") == 1768465800,
                  parseOutboxTimestamp("20260115-event.json") == 1768435200,
                  parseOutboxTimestamp("invalid.json") == nil else {
                return false
            }

            // 未忽略文件保护检查
            let guarded = inspectTreeState(project: tempBase, relative: "app/build", protectedSample: "app/build/tracked.txt", snapshot: true)
            guard guarded.snapshot == nil, guarded.skipReason?.contains("tracked.txt") == true else {
                return false
            }

            // 符号链接拦截检查（含根目录 `/` 与带空格的真实无软链路径，防止 deletingLastPathComponent 回归死循环）
            guard !hasSymlinkInChain(URL(fileURLWithPath: "/")),
                  !hasSymlinkInChain(URL(fileURLWithPath: "/private/tmp")),
                  !hasSymlinkInChain(URL(fileURLWithPath: "/private/tmp/Application Support/Codex/Cache")),
                  hasSymlinkInChain(URL(fileURLWithPath: "/tmp")) else {
                return false
            }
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
            guard emptyResult.snapshot == nil, emptyResult.skipReason == "目录为空",
                  !hasNonEmptyDirectory(emptyDir), hasNonEmptyDirectory(buildDir) else {
                return false
            }

            // 参数与路径校验检查（包含新拆分的 android-logs / android-config 及动态本机工具作用域）
            let parsed = try parseArguments(["--preview", "--cache", "all", "--days", "7"])
            guard parsed.preview, parsed.cacheScope == "all", parsed.days == 7 else { return false }
            for scope in ["android-logs", "android-config", "claude", "claude-cli", "codex-cli", "antigravity-cli", "cursor", "vscode", "antigravity", "windsurf", "trae", "jetbrains-logs", "deveco-logs", "homebrew"] {
                let p = try parseArguments(["--preview", "--cache", scope])
                guard p.cacheScope == scope else { return false }
            }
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

        guard AICleanupEngine.runUnitSelfTest() else { return false }
        return true
    }
}
