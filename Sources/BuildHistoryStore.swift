import Foundation

/// 持久化记录最近 7 天的 Android / 鸿蒙打包耗时与结果，便于持续追踪构建性能。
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
        let sortedKeys = grouped.keys.sorted()
        for key in sortedKeys {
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
                let p50 = durations[durations.count / 2]
                lines.append(
                    "  • \(platformLabel) \(modeLabel)（\(actionLabel)）：\(succeeded.count)/\(group.count) 成功 | " +
                    "平均 \(formatDuration(avg)) · 中位 \(formatDuration(p50)) · 最快 \(formatDuration(minVal)) · 最慢 \(formatDuration(maxVal))"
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
            lines.append("  \(timeText)  \(platformLabel) \(rec.projectName)\(branchText)  \(rec.buildMode)/\(actionLabel)  \(formatDuration(rec.durationSeconds))  \(statusLabel)")
        }
        return lines.joined(separator: "\n") + "\n"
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
            action: "package",
            taskName: "Android Debug",
            durationSeconds: 20.5,
            success: true,
            exitCode: 0,
            artifactPath: "/tmp/Jump/app.apk",
            managedReaper: true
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
            managedReaper: true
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
                  kept[1].platform == "harmony" else {
                return false
            }
            let summary = formatSummary(from: fileURL, now: now)
            guard summary.contains("Android Debug"),
                  summary.contains("鸿蒙 Debug"),
                  summary.contains("20.5s"),
                  summary.contains("7.3s"),
                  !summary.contains("15.0s") else {
                return false
            }
            return true
        } catch {
            return false
        }
    }
}
