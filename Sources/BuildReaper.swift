import Foundation

/// 构建后空闲定时回收器：高频 Debug 期间保持守护进程热态加速，空闲后安全回收 Gradle / Hvigor 进程及超长日志内存。
final class BuildReaper {
    private static let enabledKey = "autoReapBuildDaemons"
    private static let debugMinutesKey = "debugReapIdleMinutes"
    static let debugMinuteOptions = [10, 15, 30, 60]
    static let defaultDebugIdleMinutes = 30
    static let releaseDelaySeconds = 3 * 60
    static let busyRetryDelaySeconds = 5 * 60

    private let queue = DispatchQueue(label: "com.developer-toolbox.build-reaper", qos: .utility)
    private var timers: [ProjectProfile.Platform: DispatchSourceTimer] = [:]
    private var generations: [ProjectProfile.Platform: Int] = [:]
    private let isToolboxBusy: () -> Bool
    private let onReaped: (ProjectProfile.Platform, String) -> Void
    private let onIdleTrim: () -> Void

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }

    static var debugIdleMinutes: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: debugMinutesKey)
            return debugMinuteOptions.contains(stored) ? stored : defaultDebugIdleMinutes
        }
        set {
            let valid = debugMinuteOptions.contains(newValue) ? newValue : defaultDebugIdleMinutes
            UserDefaults.standard.set(valid, forKey: debugMinutesKey)
        }
    }

    init(isToolboxBusy: @escaping () -> Bool,
         onReaped: @escaping (ProjectProfile.Platform, String) -> Void,
         onIdleTrim: @escaping () -> Void) {
        self.isToolboxBusy = isToolboxBusy
        self.onReaped = onReaped
        self.onIdleTrim = onIdleTrim
    }

    deinit {
        for (_, timer) in timers {
            timer.cancel()
        }
        timers.removeAll()
    }

    func cancel(platform: ProjectProfile.Platform) {
        queue.async { [weak self] in
            self?.cancelLocked(platform: platform)
        }
    }

    func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for platform in [ProjectProfile.Platform.android, .harmony] {
                self.cancelLocked(platform: platform)
            }
        }
    }

    func scheduleAfterBuild(platform: ProjectProfile.Platform, projectPath: String, isRelease: Bool) {
        guard Self.isEnabled else { return }
        let expanded = (projectPath as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return }
        let delay = Self.delaySeconds(isRelease: isRelease, debugIdleMinutes: Self.debugIdleMinutes)
        AppLog.write("scheduled idle reap: platform=\(platform.rawValue) release=\(isRelease) delay=\(delay)s", category: .reaper)
        schedule(platform: platform, projectPath: expanded, afterSeconds: delay)
    }

    private func schedule(platform: ProjectProfile.Platform, projectPath: String, afterSeconds delay: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            let generation = self.cancelLocked(platform: platform)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(delay), leeway: .seconds(5))
            timer.setEventHandler { [weak self] in
                self?.handleTimerFired(platform: platform, projectPath: projectPath, generation: generation)
            }
            self.timers[platform] = timer
            timer.resume()
        }
    }

    @discardableResult
    private func cancelLocked(platform: ProjectProfile.Platform) -> Int {
        if let existing = timers.removeValue(forKey: platform) {
            existing.cancel()
        }
        let next = (generations[platform] ?? 0) + 1
        generations[platform] = next
        return next
    }

    private func handleTimerFired(platform: ProjectProfile.Platform, projectPath: String, generation: Int) {
        guard generations[platform] == generation else { return }
        if let existing = timers.removeValue(forKey: platform) {
            existing.cancel()
        }
        guard Self.isEnabled else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isToolboxBusy() {
                self.schedule(platform: platform, projectPath: projectPath, afterSeconds: Self.busyRetryDelaySeconds)
                return
            }
            self.queue.async { [weak self] in
                self?.executeReap(platform: platform, projectPath: projectPath, generation: generation)
            }
        }
    }

    private func executeReap(platform: ProjectProfile.Platform, projectPath: String, generation: Int) {
        guard Self.isEnabled, generations[platform] == generation else { return }
        let outcome: ReapOutcome
        switch platform {
        case .android:
            outcome = reapAndroid(projectPath: projectPath)
        case .harmony:
            outcome = reapHarmony(projectPath: projectPath)
        }

        switch outcome {
        case .busy:
            AppLog.write("reap deferred (daemon busy): platform=\(platform.rawValue) retryIn=\(Self.busyRetryDelaySeconds)s", category: .reaper)
            schedule(platform: platform, projectPath: projectPath, afterSeconds: Self.busyRetryDelaySeconds)
        case .stopped(let summary):
            AppLog.write("reap completed: platform=\(platform.rawValue) summary=\(summary)", category: .reaper)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onIdleTrim()
                self.onReaped(platform, summary)
            }
        case .nothingToDo:
            DispatchQueue.main.async { [weak self] in
                self?.onIdleTrim()
            }
        }
    }

    private enum ReapOutcome {
        case stopped(String)
        case busy
        case nothingToDo
    }

    private func reapAndroid(projectPath: String) -> ReapOutcome {
        let projectURL = URL(fileURLWithPath: projectPath, isDirectory: true)
        let gradlew = projectURL.appendingPathComponent("gradlew")
        guard FileManager.default.isExecutableFile(atPath: gradlew.path) else { return .nothingToDo }

        // 零 fork 原生 Darwin 预检：若当前没有存活的 GradleDaemon 进程，直接跳过，避免无谓启动 JVM 运行 --status。
        let snapshot = DarwinProcessInspector.captureCommandSnapshot()
        guard DarwinProcessInspector.hasProcess(in: snapshot, containing: "org.gradle.launcher.daemon.bootstrap.GradleDaemon") else { return .nothingToDo }

        var env = ProcessInfo.processInfo.environment
        if env["JAVA_HOME"] == nil || env["JAVA_HOME"]?.isEmpty == true {
            let javaHome = runProcess(URL(fileURLWithPath: "/usr/libexec/java_home"), ["-v", "21"],
                                      cwd: projectURL, env: env, timeout: 5)
            let trimmed = javaHome.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if javaHome.status == 0, !trimmed.isEmpty {
                env["JAVA_HOME"] = trimmed
            }
        }
        let javaBin = (env["JAVA_HOME"].map { "\($0)/bin:" } ?? "")
        env["PATH"] = "\(javaBin)/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        let status = runProcess(gradlew, ["--status"], cwd: projectURL, env: env, timeout: 15)
        guard status.status == 0 else { return .nothingToDo }
        if Self.hasBusyGradleDaemon(status.output) {
            return .busy
        }
        guard Self.hasIdleGradleDaemon(status.output) else {
            return .nothingToDo
        }

        let stop = runProcess(gradlew, ["--stop"], cwd: projectURL, env: env, timeout: 15)
        if stop.status == 0 {
            return .stopped(L("已自动回收空闲 Gradle 守护进程", "Stopped idle Gradle daemon"))
        }
        return .nothingToDo
    }

    private func reapHarmony(projectPath: String) -> ReapOutcome {
        let studio = "/Applications/DevEco-Studio.app/Contents"
        let hvigorw = URL(fileURLWithPath: "\(studio)/tools/hvigor/bin/hvigorw")
        let projectURL = URL(fileURLWithPath: projectPath, isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: hvigorw.path),
              FileManager.default.fileExists(atPath: projectURL.path) else {
            return .nothingToDo
        }

        // 单次零 fork 进程快照完成活跃编译与守护进程双重预检，避免连续两次 pgrep 子进程开销。
        let snapshot = DarwinProcessInspector.captureCommandSnapshot()
        let hasActiveBuild = snapshot.contains { entry in
            if let hv = entry.commandLine.range(of: "hvigor") {
                return entry.commandLine[hv.upperBound...].contains("assemble")
            }
            return false
        }
        if hasActiveBuild {
            return .busy
        }
        let hasHvigorDaemon = snapshot.contains { entry in
            if entry.commandLine.contains("hvigorw") { return true }
            if let hv = entry.commandLine.range(of: "hvigor") {
                return entry.commandLine[hv.upperBound...].contains("daemon")
            }
            return false
        }
        if !hasHvigorDaemon {
            return .nothingToDo
        }

        var env = ProcessInfo.processInfo.environment
        env["DEVECO_SDK_HOME"] = "\(studio)/sdk"
        env["HVIGOR_USER_HOME"] = "\(projectPath)/.hvigor_user_home"
        env["PATH"] = "\(studio)/tools/node/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        let stop = runProcess(hvigorw, ["--stop-daemon"], cwd: projectURL, env: env, timeout: 15)
        if stop.status == 0 {
            return .stopped(L("已自动回收空闲 Hvigor 守护进程", "Stopped idle Hvigor daemon"))
        }
        return .nothingToDo
    }

    private func runProcess(_ executable: URL, _ arguments: [String], cwd: URL, env: [String: String]?, timeout: TimeInterval = 15) -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        if let env { process.environment = env }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try ToolboxProcesses.start(process)
        } catch {
            return (-1, error.localizedDescription)
        }
        let stateLock = NSLock()
        var exited = false
        let pid = process.processIdentifier
        let timeoutWork = DispatchWorkItem {
            stateLock.lock()
            guard !exited else {
                stateLock.unlock()
                return
            }
            stateLock.unlock()
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 100)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stateLock.lock()
        exited = true
        stateLock.unlock()
        timeoutWork.cancel()
        ToolboxProcesses.finished(process)
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: - 纯函数校验（供自检与单元测试使用）

    static func delaySeconds(isRelease: Bool, debugIdleMinutes: Int) -> Int {
        isRelease ? releaseDelaySeconds : max(1, debugIdleMinutes) * 60
    }

    static func hasBusyGradleDaemon(_ statusOutput: String) -> Bool {
        for rawLine in statusOutput.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2, Int(tokens[0]) != nil else { continue }
            let state = tokens[1].uppercased()
            if state == "BUSY" || state == "STARTING" || state == "INITIALIZING" {
                return true
            }
        }
        return false
    }

    static func hasIdleGradleDaemon(_ statusOutput: String) -> Bool {
        for rawLine in statusOutput.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2, Int(tokens[0]) != nil else { continue }
            if tokens[1].uppercased() == "IDLE" {
                return true
            }
        }
        return false
    }
}
