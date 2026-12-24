import Foundation

/// 持久化记录最近 7 天的 Android / 鸿蒙打包耗时（含编译/安装/启动分阶段耗时与 ABI 信息），并支持一键生成 AI 调优报告。
enum BuildHistoryStore {
    static let retentionDays = 7
    static let retentionSeconds: TimeInterval = TimeInterval(retentionDays * 24 * 60 * 60)

    struct Record: Codable, Equatable {
        let startedAt: String
        let finishedAt: String
        let timestamp: TimeInterval
        let platform: String        // "android" | "harmony"
        let projectName: String
        let projectPath: String
        let branch: String?
        let buildMode: String       // "debug" | "release" | "channel"
        let action: String          // "package" | "install" | "rebuild-channel"
        let taskName: String
        let durationSeconds: Double
        let success: Bool
        let exitCode: Int32
        let artifactPath: String?
        let managedReaper: Bool
        // 分阶段耗时与提速元数据（向后兼容旧版 JSONL）
        let buildSeconds: Double?
        let installSeconds: Double?
        let launchSeconds: Double?
        let injectedABI: String?

        init(
            startedAt: String,
            finishedAt: String,
            timestamp: TimeInterval,
            platform: String,
            projectName: String,
            projectPath: String,
            branch: String?,
            buildMode: String,
            action: String,
            taskName: String,
            durationSeconds: Double,
            success: Bool,
            exitCode: Int32,
            artifactPath: String?,
            managedReaper: Bool,
            buildSeconds: Double? = nil,
            installSeconds: Double? = nil,
            launchSeconds: Double? = nil,
            injectedABI: String? = nil
        ) {
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.timestamp = timestamp
            self.platform = platform
            self.projectName = projectName
            self.projectPath = projectPath
            self.branch = branch
            self.buildMode = buildMode
            self.action = action
            self.taskName = taskName
            self.durationSeconds = durationSeconds
            self.success = success
            self.exitCode = exitCode
            self.artifactPath = artifactPath
            self.managedReaper = managedReaper
            self.buildSeconds = buildSeconds
            self.installSeconds = installSeconds
            self.launchSeconds = launchSeconds
            self.injectedABI = injectedABI
        }
    }

    private static let ioQueue = DispatchQueue(label: "com.developertoolbox.build-history", qos: .utility)

    static var defaultFileURL: URL {
        ToolboxConfig.supportDirectory.appendingPathComponent("build-history.jsonl")
    }

    static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func formatDuration(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return String(format: "%.1fs", clamped)
        }
        let total = Int(clamped.rounded())
        let minutes = total / 60
        let rem = total % 60
        return "\(minutes)m \(rem)s"
    }

    /// 异步追加一条记录并自动清理超过 7 天的历史记录。
    static func appendAsync(_ record: Record, to fileURL: URL = defaultFileURL) {
        if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot") {
            return
        }
        ioQueue.async {
            _ = try? append(record, to: fileURL, now: Date(timeIntervalSince1970: record.timestamp))
        }
    }

    /// 同步追加并按 7 天窗口滚动裁剪，返回裁剪后的记录列表。
    @discardableResult
    static func append(_ record: Record, to fileURL: URL = defaultFileURL, now: Date = Date()) throws -> [Record] {
        var records = load(from: fileURL, now: now)
        records.append(record)
        let cutoff = now.timeIntervalSince1970 - retentionSeconds
        records = records.filter { $0.timestamp >= cutoff }
        try save(records, to: fileURL)
        return records
    }

    /// 读取最近 7 天内的有效构建记录（自动忽略损坏行）。
    static func load(from fileURL: URL = defaultFileURL, now: Date = Date()) -> [Record] {
        guard let data = try? Data(contentsOf: fileURL),
              let content = String(data: data, encoding: .utf8) else {
            return []
        }
        let cutoff = now.timeIntervalSince1970 - retentionSeconds
        let decoder = JSONDecoder()
        var result: [Record] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let record = try? decoder.decode(Record.self, from: lineData),
                  record.timestamp >= cutoff else {
                continue
            }
            result.append(record)
        }
        return result.sorted { $0.timestamp < $1.timestamp }
    }

    private static func save(_ records: [Record], to fileURL: URL) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        lines.reserveCapacity(records.count)
        for record in records {
            let data = try encoder.encode(record)
            if let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        let payload = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        try Data(payload.utf8).write(to: fileURL, options: .atomic)
    }

    static func median(of sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return (sorted[mid - 1] + sorted[mid]) / 2.0
    }

    private static func phaseSummary(for records: [Record]) -> String? {
        let builds = records.compactMap(\.buildSeconds)
        let installs = records.compactMap(\.installSeconds)
        let launches = records.compactMap(\.launchSeconds)
        var parts: [String] = []
        if !builds.isEmpty {
            let avg = builds.reduce(0, +) / Double(builds.count)
            parts.append("编译均 \(formatDuration(avg))")
        }
        if !installs.isEmpty {
            let avg = installs.reduce(0, +) / Double(installs.count)
            parts.append("安装均 \(formatDuration(avg))")
        }
        if !launches.isEmpty {
            let avg = launches.reduce(0, +) / Double(launches.count)
            parts.append("启动均 \(formatDuration(avg))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formatRecordPhases(_ rec: Record) -> String {
        var parts: [String] = []
        if let b = rec.buildSeconds { parts.append("编译 \(formatDuration(b))") }
        if let i = rec.installSeconds { parts.append("安装 \(formatDuration(i))") }
        if let l = rec.launchSeconds { parts.append("启动 \(formatDuration(l))") }
        if let abi = rec.injectedABI, !abi.isEmpty { parts.append("ABI:\(abi)") }
        return parts.isEmpty ? "" : "（\(parts.joined(separator: " / "))）"
    }

    /// 生成适合在工具箱输出面板展示的近 7 天构建耗时汇总报告。
    static func formatSummary(from fileURL: URL = defaultFileURL, now: Date = Date()) -> String {
        let records = load(from: fileURL, now: now)
        var lines: [String] = []
        lines.append("最近 \(retentionDays) 天打包耗时记录（\(fileURL.path)）")
        lines.append("")
        guard !records.isEmpty else {
            lines.append("暂无最近 \(retentionDays) 天的打包记录。完成一次 Android 或鸿蒙打包后会自动记录。")
            return lines.joined(separator: "\n") + "\n"
        }

        lines.append("【分类统计（仅统计成功构建）】")
        let grouped = Dictionary(grouping: records) { "\($0.platform)|\($0.buildMode)|\($0.action)" }
        for key in grouped.keys.sorted() {
            guard let group = grouped[key], let first = group.first else { continue }
            let platformLabel = first.platform == "android" ? "Android" : "鸿蒙"
            let modeLabel: String = {
                switch first.buildMode {
                case "release": return "Release"
                case "channel": return "渠道重打包"
                default: return "Debug"
                }
            }()
            let actionLabel: String = {
                switch first.action {
                case "install": return "打包+装机"
                case "rebuild-channel": return "重打渠道"
                default: return "仅打包"
                }
            }()
            let succeeded = group.filter(\.success)
            let durations = succeeded.map(\.durationSeconds).sorted()
            if durations.isEmpty {
                lines.append("  • \(platformLabel) \(modeLabel)（\(actionLabel)）：共 \(group.count) 次，成功 0 次")
            } else {
                let avg = durations.reduce(0, +) / Double(durations.count)
                let minVal = durations.first ?? 0
                let maxVal = durations.last ?? 0
                let p50 = median(of: durations)
                let phaseText = phaseSummary(for: succeeded).map { " | \($0)" } ?? ""
                lines.append(
                    "  • \(platformLabel) \(modeLabel)（\(actionLabel)）：\(succeeded.count)/\(group.count) 成功 | " +
                    "平均 \(formatDuration(avg)) · 中位 \(formatDuration(p50)) · 最快 \(formatDuration(minVal)) · 最慢 \(formatDuration(maxVal))\(phaseText)"
                )
            }
        }

        lines.append("")
        lines.append("【最近记录（最多展示 20 条，共 \(records.count) 条）】")
        let displayFormatter = DateFormatter()
        displayFormatter.dateFormat = "MM-dd HH:mm:ss"
        displayFormatter.timeZone = .current
        for rec in records.suffix(20).reversed() {
            let timeText = displayFormatter.string(from: Date(timeIntervalSince1970: rec.timestamp))
            let platformLabel = rec.platform == "android" ? "Android" : "鸿蒙"
            let statusLabel = rec.success ? "成功" : "失败(\(rec.exitCode))"
            let branchText = rec.branch.map { " [\($0)]" } ?? ""
            let actionLabel = rec.action == "install" ? "装机" : (rec.action == "rebuild-channel" ? "渠道" : "打包")
            let phases = formatRecordPhases(rec)
            lines.append("  \(timeText)  \(platformLabel) \(rec.projectName)\(branchText)  \(rec.buildMode)/\(actionLabel)  \(formatDuration(rec.durationSeconds))  \(statusLabel)\(phases)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 生成可直接粘贴给 AI 进行构建性能诊断与调优的 Markdown 报告（不含任何密钥或敏感信息）。
    static func formatAITuningReport(from fileURL: URL = defaultFileURL, now: Date = Date()) -> String {
        let records = load(from: fileURL, now: now)
        let info = ProcessInfo.processInfo
        let ramGB = Int((Double(info.physicalMemory) / 1_073_741_824.0).rounded())
        let osVer = info.operatingSystemVersion
        let osString = "macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        var out: [String] = []
        out.append("## 近 \(retentionDays) 天构建耗时调优报告")
        out.append("")
        out.append("- 环境：\(osString) · \(info.processorCount) 核 CPU · \(ramGB) GB 内存")
        out.append("- 记录文件：`\(fileURL.path)`（共 \(records.count) 条）")
        out.append("- 托管回收器：\(BuildReaper.isEnabled ? "开启（Debug 空闲 \(BuildReaper.debugIdleMinutes)m / Release 3m）" : "关闭")")

        guard !records.isEmpty else {
            out.append("")
            out.append("暂无最近 \(retentionDays) 天的打包记录。请先通过工具箱完成几次 Android 或鸿蒙打包后再导出。")
            return out.joined(separator: "\n") + "\n"
        }

        out.append("")
        out.append("### 1. 分类耗时统计（成功构建）")
        out.append("| 平台 / 模式 / 动作 | 成功/总计 | 平均 | 中位 | 最快 | 最慢 | 阶段拆解 |")
        out.append("| --- | --- | --- | --- | --- | --- | --- |")

        var hints: [String] = []
        let grouped = Dictionary(grouping: records) { "\($0.platform)|\($0.buildMode)|\($0.action)" }
        for key in grouped.keys.sorted() {
            guard let group = grouped[key], let first = group.first else { continue }
            let platformLabel = first.platform == "android" ? "Android" : "鸿蒙"
            let label = "\(platformLabel) \(first.buildMode)/\(first.action)"
            let succeeded = group.filter(\.success)
            let durations = succeeded.map(\.durationSeconds).sorted()
            if durations.isEmpty {
                out.append("| \(label) | 0/\(group.count) | - | - | - | - | - |")
                continue
            }
            let avg = durations.reduce(0, +) / Double(durations.count)
            let p50 = median(of: durations)
            let minVal = durations.first ?? 0
            let maxVal = durations.last ?? 0
            let phaseText = phaseSummary(for: succeeded) ?? "-"
            out.append("| \(label) | \(succeeded.count)/\(group.count) | \(formatDuration(avg)) | \(formatDuration(p50)) | \(formatDuration(minVal)) | \(formatDuration(maxVal)) | \(phaseText) |")

            if durations.count >= 2, maxVal > max(p50 * 2.0, p50 + 20) {
                hints.append("\(label)：最慢(\(formatDuration(maxVal)))显著高于中位(\(formatDuration(p50)))，疑似存在冷启动 Daemon / 配置缓存未命中 / 切分支全量重编。")
            }
            let installs = succeeded.compactMap(\.installSeconds)
            if !installs.isEmpty {
                let avgInstall = installs.reduce(0, +) / Double(installs.count)
                if avg > 0 && avgInstall >= 6.0 && avgInstall / avg >= 0.30 {
                    hints.append("\(label)：安装阶段平均占总耗时 \(Int((avgInstall / avg * 100).rounded()))%（\(formatDuration(avgInstall))），可重点排查包体积、USB/Wi-Fi 带宽或定向 ABI 注入。")
                }
            }
        }

        let failedCount = records.filter { !$0.success }.count
        if failedCount > 0 {
            hints.append("近 \(retentionDays) 天共有 \(failedCount) 次构建失败，建议结合失败记录排查频繁中断原因。")
        }

        if !hints.isEmpty {
            out.append("")
            out.append("### 2. 自动瓶颈初判")
            for hint in hints {
                out.append("- \(hint)")
            }
        }

        out.append("")
        out.append("### 3. 最近记录明细（最多 25 条）")
        out.append("| 时间 | 平台 | 项目 | 分支 | 模式/动作 | 总耗时 | 编译 | 安装 | 启动 | ABI | 状态 |")
        out.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        let displayFormatter = DateFormatter()
        displayFormatter.dateFormat = "MM-dd HH:mm"
        displayFormatter.timeZone = .current
        for rec in records.suffix(25).reversed() {
            let t = displayFormatter.string(from: Date(timeIntervalSince1970: rec.timestamp))
            let plat = rec.platform == "android" ? "Android" : "鸿蒙"
            let branch = rec.branch ?? "-"
            let b = rec.buildSeconds.map(formatDuration) ?? "-"
            let i = rec.installSeconds.map(formatDuration) ?? "-"
            let l = rec.launchSeconds.map(formatDuration) ?? "-"
            let abi = rec.injectedABI ?? "-"
            let st = rec.success ? "成功" : "失败(\(rec.exitCode))"
            out.append("| \(t) | \(plat) | \(rec.projectName) | \(branch) | \(rec.buildMode)/\(rec.action) | \(formatDuration(rec.durationSeconds)) | \(b) | \(i) | \(l) | \(abi) | \(st) |")
        }

        return out.joined(separator: "\n") + "\n"
    }

    static func runUnitSelfTest() -> Bool {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-build-history-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("build-history.jsonl")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let eightDaysAgo = now.timeIntervalSince1970 - TimeInterval(8 * 24 * 3600)
        let twoDaysAgo = now.timeIntervalSince1970 - TimeInterval(2 * 24 * 3600)

        let expired = Record(
            startedAt: iso8601String(from: Date(timeIntervalSince1970: eightDaysAgo - 15)),
            finishedAt: iso8601String(from: Date(timeIntervalSince1970: eightDaysAgo)),
            timestamp: eightDaysAgo,
            platform: "android",
            projectName: "Jump",
            projectPath: "/tmp/Jump",
            branch: "main",
            buildMode: "debug",
            action: "package",
            taskName: "Android Debug",
            durationSeconds: 15.0,
            success: true,
            exitCode: 0,
            artifactPath: nil,
            managedReaper: true
        )
        let recentAndroid = Record(
            startedAt: iso8601String(from: Date(timeIntervalSince1970: twoDaysAgo - 20.5)),
            finishedAt: iso8601String(from: Date(timeIntervalSince1970: twoDaysAgo)),
            timestamp: twoDaysAgo,
            platform: "android",
            projectName: "Jump",
            projectPath: "/tmp/Jump",
            branch: "3.30.49",
            buildMode: "debug",
            action: "install",
            taskName: "Android Debug",
            durationSeconds: 20.5,
            success: true,
            exitCode: 0,
            artifactPath: "/tmp/Jump/app.apk",
            managedReaper: true,
            buildSeconds: 14.2,
            installSeconds: 5.8,
            launchSeconds: 0.5,
            injectedABI: "arm64-v8a"
        )
        let recentHarmony = Record(
            startedAt: iso8601String(from: Date(timeIntervalSince1970: now.timeIntervalSince1970 - 7.3)),
            finishedAt: iso8601String(from: now),
            timestamp: now.timeIntervalSince1970,
            platform: "harmony",
            projectName: "Jump_HM",
            projectPath: "/tmp/Jump_HM",
            branch: "dev",
            buildMode: "debug",
            action: "install",
            taskName: "鸿蒙 Debug",
            durationSeconds: 7.3,
            success: true,
            exitCode: 0,
            artifactPath: "/tmp/Jump_HM/default.hap",
            managedReaper: true,
            buildSeconds: 5.1,
            installSeconds: 1.8,
            launchSeconds: 0.4
        )

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            let expiredLine = String(decoding: try encoder.encode(expired), as: UTF8.self)
            try Data((expiredLine + "\n{broken-json-line\n").utf8).write(to: fileURL)

            _ = try append(recentAndroid, to: fileURL, now: now)
            let kept = try append(recentHarmony, to: fileURL, now: now)
            guard kept.count == 2,
                  kept[0].platform == "android",
                  kept[0].buildSeconds == 14.2,
                  kept[0].injectedABI == "arm64-v8a",
                  kept[1].platform == "harmony" else {
                return false
            }
            let summary = formatSummary(from: fileURL, now: now)
            let aiReport = formatAITuningReport(from: fileURL, now: now)
            guard abs(median(of: [2.0, 9.0]) - 5.5) < 0.001,
                  abs(median(of: [2.0, 5.0, 9.0]) - 5.0) < 0.001,
                  summary.contains("Android Debug"),
                  summary.contains("鸿蒙 Debug"),
                  summary.contains("20.5s"),
                  summary.contains("7.3s"),
                  summary.contains("编译 14.2s"),
                  !summary.contains("15.0s"),
                  aiReport.contains("## 近 7 天构建耗时调优报告"),
                  aiReport.contains("arm64-v8a"),
                  aiReport.contains("14.2s") else {
                return false
            }
            return true
        } catch {
            return false
        }
    }
}
