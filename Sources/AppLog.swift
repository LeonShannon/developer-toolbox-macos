import Foundation

/// 统一应用诊断日志：落盘至 `~/Library/Application Support/DeveloperToolbox/logs/toolbox.log`，
/// 并将 `.wireless` 分类同步镜像至 `wireless.log`，支持单文件体积上限自动轮转（`.1`）。
enum AppLog {
    enum Category: String {
        case app
        case wireless
        case device
        case runner
        case reaper
        case screenshot
        case project
        case logs
    }

    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    private static let lock = NSLock()
    private static let maxAppLogBytes: UInt64 = 2_000_000
    private static let maxWirelessLogBytes: UInt64 = 1_000_000
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter
    }()

    static var logsDirectoryURL: URL {
        ToolboxConfig.supportDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    static var appLogURL: URL {
        logsDirectoryURL.appendingPathComponent("toolbox.log")
    }

    static var wirelessLogURL: URL {
        logsDirectoryURL.appendingPathComponent("wireless.log")
    }

    static func displayPath(for url: URL = appLogURL) -> String {
        let homePath = Paths.home.path
        let fullPath = url.path
        if fullPath.hasPrefix(homePath) {
            return "~" + fullPath.dropFirst(homePath.count)
        }
        return fullPath
    }

    static func makeSessionID(prefix: String) -> String {
        let token = String(UUID().uuidString.prefix(6)).lowercased()
        return "\(prefix)#\(token)"
    }

    static func write(
        _ message: String,
        level: Level = .info,
        category: Category = .app,
        session: String? = nil,
        to customFileURL: URL? = nil,
        bypassRuntimeGuard: Bool = false
    ) {
        if !bypassRuntimeGuard,
           (CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot")) {
            return
        }
        lock.lock()
        defer { lock.unlock() }

        let ts = timestampFormatter.string(from: Date())
        let sessionPart = session.map { " [\($0)]" } ?? ""
        let line = "[\(ts)] [\(level.rawValue)] [\(category.rawValue)]\(sessionPart) \(message)\n"

        if let customFileURL {
            appendLineLocked(line, to: customFileURL, maxBytes: maxAppLogBytes)
            return
        }

        appendLineLocked(line, to: appLogURL, maxBytes: maxAppLogBytes)
        if category == .wireless {
            let wirelessLine = "[\(ts)] [\(level.rawValue)]\(sessionPart) \(message)\n"
            appendLineLocked(wirelessLine, to: wirelessLogURL, maxBytes: maxWirelessLogBytes)
        }
    }

    static func compactOutput(_ output: String, maxLength: Int = 600) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<empty>" }
        let singleLine = trimmed
            .replacingOccurrences(of: "\r\n", with: " | ")
            .replacingOccurrences(of: "\n", with: " | ")
            .replacingOccurrences(of: "\r", with: " | ")
        if singleLine.count <= maxLength { return singleLine }
        return String(singleLine.prefix(maxLength)) + "…(truncated, total=\(singleLine.count))"
    }

    static func runCommand(
        _ executable: URL,
        _ arguments: [String],
        timeout: TimeInterval? = nil,
        category: Category = .app,
        session: String? = nil,
        redactedArguments: [String]? = nil
    ) -> (status: Int32, output: String) {
        let startedAt = Date()
        let result = Shell.run(executable, arguments, timeout: timeout)
        let elapsedMs = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
        let shownArgs = (redactedArguments ?? arguments).joined(separator: " ")
        let level: Level = result.status == 0 ? .debug : .warn
        write(
            "cmd: \(executable.lastPathComponent) \(shownArgs) -> status=\(result.status) (\(elapsedMs)ms) output=\(compactOutput(result.output))",
            level: level,
            category: category,
            session: session
        )
        return result
    }

    private static func appendLineLocked(_ line: String, to fileURL: URL, maxBytes: UInt64) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = (attrs[.size] as? NSNumber)?.uint64Value,
           size >= maxBytes {
            let backupURL = fileURL.appendingPathExtension("1")
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: fileURL, to: backupURL)
        }

        let data = Data(line.utf8)
        if !fm.fileExists(atPath: fileURL.path) {
            try? data.write(to: fileURL, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    static func runUnitSelfTest() -> Bool {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-applog-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("toolbox.log")

        write("app started", level: .info, category: .app, session: nil, to: fileURL, bypassRuntimeGuard: true)
        write("task failed", level: .error, category: .runner, session: "run#123456", to: fileURL, bypassRuntimeGuard: true)
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8),
              content.contains("[INFO] [app] app started"),
              content.contains("[ERROR] [runner] [run#123456] task failed"),
              compactOutput("a\nb\n") == "a | b",
              compactOutput("   ") == "<empty>" else {
            return false
        }
        return true
    }
}
