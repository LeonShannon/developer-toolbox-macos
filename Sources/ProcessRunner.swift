import AppKit

/// 底部执行输出面板与子进程调度器：支持高频批处理流式输出、完整进程树终止、实时计时、清空输出与清理确认。
final class ProcessRunner {
    let container = UI.vstack([], spacing: 0)
    private let card = Card(spacing: 10, insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
    private let statusPill = StatusPill()
    private let stopButton = ActionButton(L("停止", "Stop"), symbol: "stop.fill", style: .destructive)
    private let copyErrorsButton = ActionButton(L("复制报错", "Copy Errors"), symbol: "ladybug.fill", style: .destructive)
    private let copyOutputButton = ActionButton(L("复制输出", "Copy Output"), symbol: "doc.on.doc", style: .icon)
    private let clearButton = ActionButton(L("清空输出", "Clear Output"), symbol: "eraser", style: .icon)
    private let latestButton = ActionButton(L("回到最新", "Latest"), symbol: "arrow.down")
    private let revealButton = ActionButton(L("在 Finder 中显示安装包", "Reveal Package in Finder"), symbol: "magnifyingglass")
    private let uploadPgyerButton = ActionButton(L("上传到蒲公英", "Upload to Pgyer"), symbol: "icloud.and.arrow.up")
    private var packageExtension: String?
    private var packageURL: URL?
    private var firstMatchedRange: NSRange?
    private var firstErrorRange: NSRange? { firstMatchedRange ?? stderrTextRanges.first }
    var firstErrorForSelfTest: String? {
        firstErrorRange.map { (outputView.string as NSString).substring(with: $0).trimmingCharacters(in: .newlines) }
    }
    private let errorBanner = ErrorBanner()
    private let outputScroll: NSScrollView
    private let title = UI.label(L("执行输出", "Output"), size: 13, weight: .semibold)
    private let outputView: NSTextView
    private let confirmationRow = UI.hstack([], spacing: 8)
    private lazy var slideToConfirm = SlideToConfirmView(
        title: L("向右滑动确认移至废纸篓", "Slide to move to Trash"),
        confirmedTitle: L("已确认清理", "Confirmed")
    ) { [weak self] in
        self?.finishConfirmation("CLEAN")
    }

    /// 后台读线程与主线程渲染之间的无阻塞缓冲队列，消除 DispatchQueue.main.sync 反压与死锁风险。
    private final class OutputBuffer {
        struct Entry {
            let text: String
            let isErrorStream: Bool
            let needsConfirmation: Bool
        }

        private let lock = NSLock()
        private var entries: [Entry] = []
        private var flushScheduled = false

        /// 追加输出块；返回 true 表示需要调度一次新的主线程批量刷新。
        func append(_ entry: Entry) -> Bool {
            lock.lock()
            entries.append(entry)
            let shouldSchedule = !flushScheduled
            if shouldSchedule { flushScheduled = true }
            lock.unlock()
            return shouldSchedule
        }

        func drain() -> [Entry] {
            lock.lock()
            let batch = entries
            entries.removeAll(keepingCapacity: true)
            flushScheduled = false
            lock.unlock()
            return batch
        }

        func reset() {
            lock.lock()
            entries.removeAll(keepingCapacity: false)
            flushScheduled = false
            lock.unlock()
        }
    }

    final class NativeTaskContext {
        private let lock = NSLock()
        private var _cancelled = false
        private var confirmationSemaphore: DispatchSemaphore?
        private var confirmationResult = false
        private var cancelHandlers: [UUID: () -> Void] = [:]
        private let emitter: (String, Bool) -> Void
        private let promptTrigger: (String) -> Void

        init(emitter: @escaping (String, Bool) -> Void, promptTrigger: @escaping (String) -> Void) {
            self.emitter = emitter
            self.promptTrigger = promptTrigger
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        /// 注册取消回调（用于立即终止正在运行的子进程）；若任务已取消则立刻执行并返回 nil。
        func addCancelHandler(_ handler: @escaping () -> Void) -> UUID? {
            lock.lock()
            if _cancelled {
                lock.unlock()
                handler()
                return nil
            }
            let id = UUID()
            cancelHandlers[id] = handler
            lock.unlock()
            return id
        }

        func removeCancelHandler(_ id: UUID?) {
            guard let id else { return }
            lock.lock()
            cancelHandlers.removeValue(forKey: id)
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            confirmationResult = false
            let sem = confirmationSemaphore
            confirmationSemaphore = nil
            let handlers = Array(cancelHandlers.values)
            cancelHandlers.removeAll()
            lock.unlock()
            sem?.signal()
            if !handlers.isEmpty {
                DispatchQueue.global(qos: .userInitiated).async {
                    for handler in handlers {
                        handler()
                    }
                }
            }
        }

        func resolveConfirmation(_ response: String?) {
            lock.lock()
            confirmationResult = (response == "CLEAN")
            let sem = confirmationSemaphore
            confirmationSemaphore = nil
            lock.unlock()
            sem?.signal()
        }

        func emit(_ text: String, isError: Bool = false) {
            emitter(text, isError)
        }

        func waitForConfirmation(prompt: String) -> Bool {
            lock.lock()
            if _cancelled {
                lock.unlock()
                return false
            }
            let sem = DispatchSemaphore(value: 0)
            confirmationSemaphore = sem
            confirmationResult = false
            lock.unlock()

            promptTrigger(prompt)
            sem.wait()

            lock.lock()
            let confirmed = !_cancelled && confirmationResult
            lock.unlock()
            return confirmed
        }
    }

    private let outputBuffer = OutputBuffer()
    private var runGeneration = 0
    private var activeProcess: Process?
    private var activeNativeTask: NativeTaskContext?
    private var confirmationInput: FileHandle?
    private var elapsedTimer: Timer?
    private var isStopping = false
    private var matchedErrorLines: [String] = []
    private var stderrLines: [String] = []
    private var stderrTextRanges: [NSRange] = []
    private var matchedErrorCount = 0
    private var reportedErrorCount: Int { matchedErrorCount > 0 ? matchedErrorCount : stderrTextRanges.count }
    private var hasRealOutput = false
    private var copyErrorsGeneration = 0
    private var copyOutputGeneration = 0
    private var lastTaskName = ""
    private var lastCommandLine = ""
    private var lastWorkingDirectory = ""
    private var lastExitCode: Int32?
    private var runStartedAt: Date?
    private(set) var lastDurationSeconds: Double = 0
    private(set) var lastDetectedBranch: String?
    private(set) var lastBuildSeconds: Double?
    private(set) var lastInstallSeconds: Double?
    private(set) var lastLaunchSeconds: Double?
    private(set) var lastInjectedABI: String?
    var lastRecordedExitCode: Int32 { lastExitCode ?? -1 }
    var lastArtifactPath: String? { packageURL?.path }
    private var didFail = false
    private static let regularAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.textColor,
    ]
    private static let errorAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.systemRed,
        .backgroundColor: NSColor.systemRed.withAlphaComponent(0.11),
    ]
    var onStateChange: (() -> Void)?
    var onProcessFinished: ((Bool) -> Void)?
    var onAlert: ((String, String) -> Void)?
    var onUploadToPgyer: ((URL) -> Void)?
    var onSelfTestCheck: (() -> Void)?

    var isRunning: Bool { activeProcess != nil || activeNativeTask != nil }
    var isHidden: Bool {
        get { container.isHidden }
        set { container.isHidden = newValue }
    }
    var outputString: String { outputView.string }
    var isConfirmationHidden: Bool { confirmationRow.isHidden }
    var hasErrorsForSelfTest: Bool { didFail }
    var isErrorBannerVisibleForSelfTest: Bool { !errorBanner.isHidden }
    var isStderrHighlightedForSelfTest: Bool {
        let ns = outputView.string as NSString
        let range = ns.range(of: "错误输出")
        guard range.location != NSNotFound,
              let storage = outputView.textStorage else { return false }
        return storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor == .systemRed
    }

    init() {
        let (scroll, text) = UI.monospacedTextView(fontSize: 12)
        self.outputScroll = scroll
        self.outputView = text
        setupUI()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        elapsedTimer?.invalidate()
    }

    private func setupUI() {
        container.edgeInsets = NSEdgeInsets(top: 8, left: UI.pageMargin, bottom: 16, right: UI.pageMargin)

        stopButton.isHidden = true
        stopButton.handler = { [weak self] in self?.terminate() }
        copyErrorsButton.isHidden = true
        copyErrorsButton.toolTip = L("复制报错信息（含上下文，可直接粘贴给 AI 修复）", "Copy structured error report with context for AI coding agents")
        copyErrorsButton.handler = { [weak self] in self?.copyErrorsToPasteboard() }
        copyOutputButton.isEnabled = false
        copyOutputButton.handler = { [weak self] in self?.copyAllOutputToPasteboard() }
        clearButton.isEnabled = false
        clearButton.handler = { [weak self] in self?.clearOutput() }
        latestButton.isHidden = true
        latestButton.handler = { [weak self] in self?.scrollToEnd() }
        outputScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(outputDidScroll),
            name: NSView.boundsDidChangeNotification, object: outputScroll.contentView)
        revealButton.isHidden = true
        revealButton.handler = { [weak self] in
            guard let self, let url = self.packageURL else { return }
            guard self.isPackageFile(url) else {
                self.revealButton.isHidden = true
                self.uploadPgyerButton.isHidden = true
                self.onAlert?("安装包已移动或删除", url.path)
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        uploadPgyerButton.isHidden = true
        uploadPgyerButton.handler = { [weak self] in
            guard let self, let url = self.packageURL else { return }
            guard self.isPackageFile(url) else {
                self.revealButton.isHidden = true
                self.uploadPgyerButton.isHidden = true
                self.onAlert?("安装包已移动或删除", url.path)
                return
            }
            self.onUploadToPgyer?(url)
        }
        errorBanner.locate.handler = { [weak self] in
            guard let self, let range = self.firstErrorRange else { return }
            self.outputView.setSelectedRange(range)
            self.outputView.scrollRangeToVisible(range)
            self.outputView.showFindIndicator(for: range)
        }
        let header = UI.hstack([title, statusPill, UI.spacer(), uploadPgyerButton, revealButton, latestButton, stopButton, copyErrorsButton, copyOutputButton, clearButton], spacing: 8)
        card.addFullWidth(header)

        errorBanner.isHidden = true
        errorBanner.onCopy = { [weak self] in self?.copyErrorsToPasteboard() }
        card.addFullWidth(errorBanner)

        outputScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        card.addFullWidth(outputScroll)

        let warningIcon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
        warningIcon.contentTintColor = .systemOrange
        let cancelButton = ActionButton(L("取消", "Cancel")) { [weak self] in
            self?.finishConfirmation("")
        }
        confirmationRow.addArrangedSubview(warningIcon)
        confirmationRow.addArrangedSubview(UI.label(L("核对上方目录后确认清理：", "Review listed folders above:"), size: 12, weight: .medium))
        confirmationRow.addArrangedSubview(slideToConfirm)
        confirmationRow.addArrangedSubview(UI.spacer())
        confirmationRow.addArrangedSubview(cancelButton)
        confirmationRow.isHidden = true
        card.addFullWidth(confirmationRow)

        container.addFullWidth(card)
    }

    func setOutputTitle(isBuild: Bool) {
        title.stringValue = isBuild ? L("构建输出", "Build Output") : L("执行输出", "Output")
    }

    private func startElapsedTimer(taskName: String) {
        stopElapsedTimer()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping, let started = self.runStartedAt else { return }
            let elapsed = Int(max(0, Date().timeIntervalSince(started)))
            guard elapsed >= 1 else { return }
            let text = elapsed < 60 ? "\(elapsed)s" : "\(elapsed / 60)m \(elapsed % 60)s"
            self.statusPill.set(.running, "执行中 · \(taskName) · \(text)")
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func enqueueOutput(_ text: String, isErrorStream: Bool, needsConfirmation: Bool, generation: Int) {
        let shouldSchedule = outputBuffer.append(.init(text: text, isErrorStream: isErrorStream, needsConfirmation: needsConfirmation))
        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) { [weak self] in
                guard let self, self.runGeneration == generation else { return }
                self.flushPendingOutput()
            }
        }
    }

    private func flushPendingOutput() {
        let batch = outputBuffer.drain()
        guard !batch.isEmpty else { return }
        processOutputBatch(batch)
    }

    func run(_ url: URL, arguments: [String], name: String, workingDirectory: URL, needsConfirmation: Bool, packageExtension: String? = nil) {
        guard !isRunning else {
            onAlert?("仍有任务在运行", "请等待当前任务结束或先停止它。")
            return
        }
        container.isHidden = false

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let input = needsConfirmation ? Pipe() : nil
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["TOOLBOX_CONFIG_PATH"] = ToolboxConfig.activeConfigURL.path
        environment["TOOLBOX_BUGLY_CONFIG_PATH"] = ToolboxConfig.buglyConfigURL.path
        environment["TOOLBOX_MANAGED_REAPER"] = BuildReaper.isEnabled ? "1" : "0"
        self.packageExtension = packageExtension
        process.environment = environment
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = input ?? FileHandle.nullDevice

        runGeneration += 1
        let generation = runGeneration
        outputBuffer.reset()
        resetErrorState()
        isStopping = false
        runStartedAt = Date()
        lastDurationSeconds = 0
        lastDetectedBranch = nil
        hasRealOutput = true
        copyOutputButton.isEnabled = true
        clearButton.isEnabled = true
        lastTaskName = name
        lastCommandLine = ([url.path] + arguments).joined(separator: " ")
        lastWorkingDirectory = workingDirectory.path
        outputView.string = ""
        outputView.textColor = .textColor
        statusPill.set(.running, "执行中 · \(name)")
        stopButton.isHidden = false

        AppLog.write("task start: name=\(name) cmd=\(lastCommandLine) cwd=\(lastWorkingDirectory)", category: .runner)

        do {
            try ToolboxProcesses.start(process)
        } catch {
            AppLog.write("task spawn failed: name=\(name) error=\(error.localizedDescription)", level: .error, category: .runner)
            didFail = true
            let message = "无法启动：\(error.localizedDescription)"
            matchedErrorCount = 1
            matchedErrorLines.append(message)
            firstMatchedRange = appendOutput(message + "\n", isError: true)
            updateErrorIndicators()
            statusPill.set(.failure, "启动失败 · \(name)")
            stopButton.isHidden = true
            onStateChange?()
            onProcessFinished?(false)
            onSelfTestCheck?()
            return
        }

        activeProcess = process
        confirmationInput = input?.fileHandleForWriting
        startElapsedTimer(taskName: name)
        onStateChange?()

        let readGroup = DispatchGroup()
        let startReader: (FileHandle, Bool) -> Void = { [weak self] reader, isErrorStream in
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { readGroup.leave() }
                var pending = Data()
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    // Leave a trailing CR in pending so CRLF split across reads stays one newline.
                    let searchable = chunk.last == 13 ? chunk.dropLast() : chunk[...]
                    guard let end = searchable.lastIndex(where: { $0 == 10 || $0 == 13 }) else {
                        pending.append(chunk)
                        continue
                    }
                    pending.append(chunk[...end])
                    let text = String(decoding: pending, as: UTF8.self)
                    pending = Data(chunk.dropFirst(end - chunk.startIndex + 1))
                    self?.enqueueOutput(text, isErrorStream: isErrorStream,
                                        needsConfirmation: needsConfirmation, generation: generation)
                }
                let tail = String(decoding: pending, as: UTF8.self)
                if !tail.isEmpty {
                    self?.enqueueOutput(tail, isErrorStream: isErrorStream,
                                        needsConfirmation: needsConfirmation, generation: generation)
                }
            }
        }

        startReader(stdoutPipe.fileHandleForReading, false)
        startReader(stderrPipe.fileHandleForReading, true)

        readGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) { [weak self] in
            process.waitUntilExit()
            ToolboxProcesses.finished(process)
            DispatchQueue.main.async {
                guard let self else { return }
                self.stopElapsedTimer()
                self.flushPendingOutput()
                self.finishConfirmation(nil)
                let success = process.terminationReason == .exit && process.terminationStatus == 0
                self.lastExitCode = process.terminationStatus
                let elapsed = self.runStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
                self.lastDurationSeconds = elapsed
                self.didFail = !success
                if !success {
                    self.highlightStderrRanges()
                }
                let durationText = BuildHistoryStore.formatDuration(elapsed)
                let summary = success
                    ? "\n执行结束（耗时 \(durationText)）。\n"
                    : "\n执行失败，退出码 \(process.terminationStatus)（耗时 \(durationText)）。\n"
                self.appendOutput(summary, color: success ? .systemGreen : .systemRed, isError: !success)
                let hasValidPackage = success && self.packageURL.map(self.isPackageFile) == true
                self.revealButton.isHidden = !hasValidPackage
                let canPgyer = hasValidPackage && self.packageURL.map { PgyerClient.supportedExtensions.contains($0.pathExtension.lowercased()) } == true
                self.uploadPgyerButton.isHidden = !canPgyer
                self.updateErrorIndicators()
                let firstErr = success ? "" : (self.reportedErrorLines().first.map { " firstError=\(AppLog.compactOutput($0, maxLength: 240))" } ?? "")
                let artifact = self.packageURL.map { " artifact=\($0.path)" } ?? ""
                AppLog.write(
                    "task finish: name=\(name) success=\(success) status=\(process.terminationStatus) elapsed=\(durationText) errors=\(self.reportedErrorCount)\(artifact)\(firstErr)",
                    level: success ? .info : .error,
                    category: .runner
                )
                self.statusPill.set(success ? .success : .failure, "\(success ? "已完成" : "执行失败") · \(name)")
                self.stopButton.isHidden = true
                self.activeProcess = nil
                self.isStopping = false
                self.onStateChange?()
                self.onProcessFinished?(success)
                self.onSelfTestCheck?()
            }
        }
    }

    /// 在后台并发队列执行原生 Swift 任务，复用底部输出面板、停止按钮与右滑确认条。
    func runNativeTask(name: String, commandLine: String, needsConfirmation: Bool, body: @escaping (NativeTaskContext) -> Int32) {
        guard !isRunning else {
            onAlert?("仍有任务在运行", "请等待当前任务结束或先停止它。")
            return
        }
        container.isHidden = false
        packageExtension = nil

        runGeneration += 1
        let generation = runGeneration
        outputBuffer.reset()
        resetErrorState()
        isStopping = false
        runStartedAt = Date()
        lastDurationSeconds = 0
        lastDetectedBranch = nil
        hasRealOutput = true
        copyOutputButton.isEnabled = true
        clearButton.isEnabled = true
        lastTaskName = name
        lastCommandLine = commandLine
        lastWorkingDirectory = ToolboxConfig.activeConfigURL.deletingLastPathComponent().path
        outputView.string = ""
        outputView.textColor = .textColor
        statusPill.set(.running, "执行中 · \(name)")
        stopButton.isHidden = false

        let context = NativeTaskContext(
            emitter: { [weak self] text, isError in
                self?.enqueueOutput(text, isErrorStream: isError, needsConfirmation: false, generation: generation)
            },
            promptTrigger: { [weak self] prompt in
                self?.enqueueOutput(prompt, isErrorStream: false, needsConfirmation: needsConfirmation, generation: generation)
            }
        )
        activeNativeTask = context
        AppLog.write("native task start: name=\(name) cmd=\(commandLine)", category: .runner)
        startElapsedTimer(taskName: name)
        onStateChange?()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = body(context)
            DispatchQueue.main.async {
                guard let self, self.runGeneration == generation, self.activeNativeTask === context else { return }
                self.finishNativeTaskUI(name: name, status: status, cancelled: context.isCancelled, forced: false)
            }
        }
    }

    private func finishNativeTaskUI(name: String, status: Int32, cancelled: Bool, forced: Bool) {
        stopElapsedTimer()
        flushPendingOutput()
        confirmationRow.isHidden = true
        slideToConfirm.reset()
        let success = status == 0 && !cancelled
        lastExitCode = status
        let elapsed = runStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        lastDurationSeconds = elapsed
        didFail = !success
        if !success {
            highlightStderrRanges()
        }
        let durationText = BuildHistoryStore.formatDuration(elapsed)
        let summary: String
        if success {
            summary = "\n执行结束（耗时 \(durationText)）。\n"
        } else if cancelled {
            summary = forced
                ? "\n任务已强制停止（耗时 \(durationText)）。\n"
                : "\n任务已停止（耗时 \(durationText)）。\n"
        } else {
            summary = "\n执行失败，退出码 \(status)（耗时 \(durationText)）。\n"
        }
        appendOutput(summary, color: success ? .systemGreen : .systemRed, isError: !success)
        revealButton.isHidden = true
        uploadPgyerButton.isHidden = true
        updateErrorIndicators()
        AppLog.write(
            "native task finish: name=\(name) success=\(success) cancelled=\(cancelled) forced=\(forced) status=\(status) elapsed=\(durationText)",
            level: success ? .info : (cancelled ? .warn : .error),
            category: .runner
        )
        statusPill.set(success ? .success : .failure, "\(success ? "已完成" : (cancelled ? "已停止" : "执行失败")) · \(name)")
        stopButton.isHidden = true
        activeNativeTask = nil
        isStopping = false
        onStateChange?()
        onProcessFinished?(success)
        onSelfTestCheck?()
    }

    func terminate() {
        AppLog.write("task terminate requested: name=\(lastTaskName)", level: .warn, category: .runner)
        isStopping = true
        if let activeNativeTask {
            statusPill.set(.running, "正在停止…")
            activeNativeTask.cancel()
            let generation = runGeneration
            let taskName = lastTaskName
            // 若后台系统调用未在 0.6s 内退出，强制解绑 UI，确保用户绝不被卡死在「正在停止…」
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.runGeneration == generation, self.activeNativeTask === activeNativeTask else { return }
                self.runGeneration += 1
                self.outputBuffer.reset()
                self.finishNativeTaskUI(name: taskName, status: 130, cancelled: true, forced: true)
            }
            return
        }
        guard let activeProcess, activeProcess.isRunning else { return }
        statusPill.set(.running, "正在停止…")
        let pid = activeProcess.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 250)
        }
    }

    func finishConfirmation(_ response: String?) {
        confirmationRow.isHidden = true
        slideToConfirm.reset()
        if let activeNativeTask {
            activeNativeTask.resolveConfirmation(response)
            return
        }
        guard let handle = confirmationInput else { return }
        confirmationInput = nil
        defer { try? handle.close() }
        if let response {
            do {
                try handle.write(contentsOf: Data((response + "\n").utf8))
            } catch {
                appendOutput("无法发送确认：\(error.localizedDescription)\n", color: .systemRed)
            }
        }
    }

    private func processOutputBatch(_ entries: [OutputBuffer.Entry]) {
        if !hasRealOutput {
            hasRealOutput = true
            copyOutputButton.isEnabled = true
        }
        let follow = isAtEnd
        let storage = outputView.textStorage
        let baseOffset = storage?.length ?? outputView.string.utf16.count
        var joined = String()
        joined.reserveCapacity(entries.reduce(0) { $0 + $1.text.utf8.count })
        var errorRuns: [NSRange] = []
        var localOffset = 0
        var shouldShowConfirmation = false

        for entry in entries {
            let text = entry.text
            let isErrorStream = entry.isErrorStream
            if entry.needsConfirmation && text.contains("输入 CLEAN 移到废纸篓") {
                shouldShowConfirmation = true
            }
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, rawLine) in lines.enumerated() {
                let line = String(rawLine)
                let suffix = index < lines.count - 1 ? "\n" : ""
                if line.isEmpty && suffix.isEmpty { continue }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !isErrorStream {
                    if self.lastDetectedBranch == nil, let branchRange = line.range(of: "当前分支 ") {
                        let candidate = line[branchRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidate.isEmpty { self.lastDetectedBranch = candidate }
                    }
                    if self.lastInjectedABI == nil, let abi = Self.parseInjectedABI(from: line) {
                        self.lastInjectedABI = abi
                    }
                    if line.hasPrefix("[阶段耗时]"), let phases = Self.parsePhaseMetrics(from: line) {
                        if let b = phases.build { self.lastBuildSeconds = b }
                        if let i = phases.install { self.lastInstallSeconds = i }
                        if let l = phases.launch { self.lastLaunchSeconds = l }
                    }
                    if let packageExtension, let url = Self.parseBuiltPackageURL(from: line, expectedExtension: packageExtension) {
                        packageURL = url
                    }
                }
                let isMatchedError = !trimmed.isEmpty && Self.isLikelyErrorLine(trimmed)
                if isMatchedError {
                    matchedErrorCount += 1
                    if matchedErrorLines.count < 120 { matchedErrorLines.append(line) }
                } else if isErrorStream && !trimmed.isEmpty {
                    if stderrLines.count < 120 { stderrLines.append(line) }
                }
                joined.append(line)
                if !suffix.isEmpty { joined.append(suffix) }
                let pieceLen = line.utf16.count + suffix.utf16.count
                let globalRange = NSRange(location: baseOffset + localOffset, length: pieceLen)
                if isMatchedError {
                    if let lastIdx = errorRuns.indices.last,
                       errorRuns[lastIdx].location + errorRuns[lastIdx].length == localOffset {
                        errorRuns[lastIdx].length += pieceLen
                    } else {
                        errorRuns.append(NSRange(location: localOffset, length: pieceLen))
                    }
                    if firstMatchedRange == nil { firstMatchedRange = globalRange }
                } else if isErrorStream && !trimmed.isEmpty && stderrTextRanges.count < 120 {
                    stderrTextRanges.append(globalRange)
                }
                localOffset += pieceLen
            }
        }

        if localOffset > 0 {
            let combined = NSMutableAttributedString(string: joined, attributes: Self.regularAttributes)
            if !errorRuns.isEmpty {
                combined.beginEditing()
                for run in errorRuns {
                    combined.addAttributes(Self.errorAttributes, range: run)
                }
                combined.endEditing()
            }
            storage?.beginEditing()
            storage?.append(combined)
            storage?.endEditing()
        }
        if follow { scrollToEnd() } else { latestButton.isHidden = false }
        if shouldShowConfirmation {
            slideToConfirm.reset()
            confirmationRow.isHidden = false
        }
    }

    @discardableResult
    private func appendOutput(_ text: String, color: NSColor? = nil, isError: Bool = false, inBatch: Bool = false) -> NSRange {
        let storage = outputView.textStorage
        let location = storage?.length ?? (outputView.string as NSString).length
        let length = (text as NSString).length
        let attributes: [NSAttributedString.Key: Any]
        if color == nil {
            attributes = isError ? Self.errorAttributes : Self.regularAttributes
        } else {
            var custom = isError ? Self.errorAttributes : Self.regularAttributes
            custom[.foregroundColor] = color
            attributes = custom
        }
        let follow = !inBatch && isAtEnd
        storage?.append(NSAttributedString(string: text, attributes: attributes))
        if !inBatch {
            if follow { scrollToEnd() } else { latestButton.isHidden = false }
        }
        return NSRange(location: location, length: length)
    }

    /// 空闲后裁剪超长构建日志以释放 NSTextStorage 内存（保留末尾摘要，失败任务不裁剪以便排错）。
    func trimOutputIfIdle(keepLines: Int = 200) {
        guard !isRunning, !didFail, let storage = outputView.textStorage else { return }
        guard storage.length > 120_000 else { return }
        let text = storage.string as NSString
        var remaining = keepLines
        var cutIndex = text.length
        while remaining > 0 && cutIndex > 0 {
            let range = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: cutIndex))
            if range.location == NSNotFound {
                cutIndex = 0
                break
            }
            cutIndex = range.location
            remaining -= 1
        }
        guard cutIndex > 0 else { return }
        let notice = NSAttributedString(
            string: L("…（空闲后已自动裁剪较早构建输出以释放内存）…\n", "… (trimmed older build output while idle to free memory) …\n"),
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: cutIndex + 1), with: notice)
        storage.endEditing()
    }

    private var isAtEnd: Bool {
        outputView.bounds.maxY - outputScroll.documentVisibleRect.maxY <= 3
    }

    @objc private func outputDidScroll() {
        if isAtEnd { latestButton.isHidden = true }
    }

    private func scrollToEnd() {
        outputView.scrollRangeToVisible(NSRange(location: outputView.textStorage?.length ?? 0, length: 0))
        latestButton.isHidden = true
    }

    private func isPackageFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private func highlightStderrRanges() {
        guard let storage = outputView.textStorage, !stderrTextRanges.isEmpty else { return }
        let totalLength = storage.length
        storage.beginEditing()
        for range in stderrTextRanges where range.location >= 0 && NSMaxRange(range) <= totalLength {
            storage.addAttributes(Self.errorAttributes, range: range)
        }
        storage.endEditing()
    }

    var canClearOutput: Bool { clearButton.isEnabled }

    func clearOutput() {
        let pending = outputBuffer.drain()
        let pendingConfirmation = pending.contains { $0.needsConfirmation && $0.text.contains("输入 CLEAN 移到废纸篓") }
        outputView.string = ""
        hasRealOutput = false
        copyOutputButton.isEnabled = false
        resetErrorState()
        if pendingConfirmation {
            slideToConfirm.reset()
            confirmationRow.isHidden = false
        }
        if !isRunning {
            clearButton.isEnabled = false
            statusPill.set(.idle, L("空闲", "Idle"))
        }
    }

    static func parseInjectedABI(from line: String) -> String? {
        guard line.contains("定向架构加速"),
              let open = line.firstIndex(of: "("),
              let close = line[open...].firstIndex(of: ")"),
              close > line.index(after: open) else { return nil }
        let abi = line[line.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        return abi.isEmpty ? nil : abi
    }

    static func parseBuiltPackageURL(from line: String, expectedExtension: String) -> URL? {
        guard line.hasPrefix("打包完成：/") else { return nil }
        var path = String(line.dropFirst("打包完成：".count))
        if let suffixRange = path.range(of: "（产物时间：") {
            path = String(path[..<suffixRange.lowerBound])
        }
        path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return url.pathExtension.lowercased() == expectedExtension.lowercased() ? url : nil
    }

    static func parsePhaseMetrics(from line: String) -> (build: Double?, install: Double?, launch: Double?)? {
        guard line.hasPrefix("[阶段耗时]") else { return nil }
        func extract(_ label: String) -> Double? {
            guard let range = line.range(of: label) else { return nil }
            let rest = line[range.upperBound...].drop(while: { $0 == " " })
            let num = rest.prefix(while: { ($0 >= "0" && $0 <= "9") || $0 == "." })
            return Double(num)
        }
        let b = extract("编译 ")
        let i = extract("安装 ")
        let l = extract("启动 ")
        if b == nil && i == nil && l == nil { return nil }
        return (b, i, l)
    }

    private func resetErrorState() {
        firstMatchedRange = nil
        packageURL = nil
        lastBuildSeconds = nil
        lastInstallSeconds = nil
        lastLaunchSeconds = nil
        lastInjectedABI = nil
        revealButton.isHidden = true
        uploadPgyerButton.isHidden = true
        latestButton.isHidden = true
        matchedErrorCount = 0
        matchedErrorLines.removeAll()
        stderrLines.removeAll()
        stderrTextRanges.removeAll()
        lastExitCode = nil
        didFail = false
        updateErrorIndicators()
    }

    private func updateErrorIndicators() {
        let showErrorUI = didFail
        copyErrorsButton.isHidden = !showErrorUI
        let revealBanner = showErrorUI && errorBanner.isHidden
        errorBanner.isHidden = !showErrorUI
        errorBanner.locate.isHidden = firstErrorRange == nil
        card.borderTint = showErrorUI ? NSColor.systemRed.withAlphaComponent(0.45) : nil
        if showErrorUI {
            let highlightedErrors = reportedErrorLines()
            let exitText = lastExitCode.map { "（退出码 \($0)）" } ?? ""
            let headline = !highlightedErrors.isEmpty
                ? "执行失败\(exitText)，已提取 \(reportedErrorCount) 行报错，可复制给 AI 修复"
                : "任务执行失败\(exitText)，可复制日志给 AI 排查"
            errorBanner.setText(headline)
            if revealBanner { UI.fadeIn(errorBanner) }
        }
    }

    private func reportedErrorLines() -> [String] {
        !matchedErrorLines.isEmpty ? matchedErrorLines : stderrLines
    }

    func formattedErrorReportForAI() -> String {
        var sections: [String] = []
        var meta: [String] = []
        if !lastTaskName.isEmpty { meta.append("任务：\(lastTaskName)") }
        if !lastCommandLine.isEmpty { meta.append("命令：\(lastCommandLine)") }
        if !lastWorkingDirectory.isEmpty { meta.append("目录：\(lastWorkingDirectory)") }
        if let lastExitCode { meta.append("退出码：\(lastExitCode)") }
        if !meta.isEmpty { sections.append(meta.joined(separator: "\n")) }

        let errors = reportedErrorLines()
        if !errors.isEmpty {
            let excerpt = errors.prefix(120).joined(separator: "\n")
            let truncated = reportedErrorCount > 120 ? "\n…（共 \(reportedErrorCount) 行报错，已截取前 120 行）" : ""
            sections.append("报错摘要：\n```text\n\(excerpt)\(truncated)\n```")
        }

        let allLines = outputView.string
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let tail = allLines.suffix(60).joined(separator: "\n").trimmingCharacters(in: .newlines)
        if !tail.isEmpty {
            sections.append("完整输出末尾（最近 60 行）：\n```text\n\(tail)\n```")
        }
        return sections.joined(separator: "\n\n")
    }

    private func copyErrorsToPasteboard() {
        let report = formattedErrorReportForAI()
        guard !report.isEmpty else { return }
        writeToPasteboard(report)
        copyErrorsGeneration += 1
        let generation = copyErrorsGeneration
        copyErrorsButton.title = L("已复制", "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.copyErrorsGeneration == generation else { return }
            self.copyErrorsButton.title = L("复制报错", "Copy Errors")
        }
        errorBanner.flashCopied()
        ToastCenter.shared.show(L("已复制报错信息", "Error report copied"), detail: L("可直接粘贴给 AI 排查", "Ready to paste for debugging"), style: .success)
    }

    private func copyAllOutputToPasteboard() {
        guard hasRealOutput else { return }
        let text = outputView.string.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else { return }
        writeToPasteboard(text)
        copyOutputGeneration += 1
        let generation = copyOutputGeneration
        copyOutputButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: L("已复制", "Copied"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.copyOutputGeneration == generation else { return }
            self.copyOutputButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: L("复制输出", "Copy Output"))
        }
        ToastCenter.shared.show(L("已复制全部输出", "Output copied"), style: .success)
    }

    private func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func isLikelyErrorLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        let benign = ["0 errors", "0 error", "0 failed", "no error", "without error", "succeeded"]
        if benign.contains(where: { lower.contains($0) }) {
            return false
        }
        let markers = [
            "error:", "error[", "[error]", "> error:", "fatal:", "fatal error",
            "exception:", "traceback (most recent call last)", "panic:",
            "build failed", "task failed", "execution failed", "command failed",
            "failure:", "segmentation fault", "command not found",
            "❌", "报错：", "报错:", "失败：", "失败:",
        ]
        return lower.hasPrefix("e: ") || markers.contains { lower.contains($0) }
    }
}

/// 检测到报错时在输出面板顶部展示的醒目提示条。
private final class ErrorBanner: NSView {
    let locate = ActionButton(L("定位首条报错", "Jump to Error"), symbol: "scope")
    private let label = UI.label("", size: 12, weight: .semibold, color: .systemRed)
    private let copyButton = ActionButton(L("复制给 AI", "Copy for AI"), symbol: "doc.on.doc", style: .destructive)
    private var flashGeneration = 0
    var onCopy: (() -> Void)?
    override var wantsUpdateLayer: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.octagon.fill", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .systemRed
        label.lineBreakMode = .byTruncatingTail
        copyButton.controlSize = .small
        copyButton.handler = { [weak self] in self?.onCopy?() }

        let row = UI.hstack([icon, label, UI.spacer(), locate, copyButton], spacing: 8)
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.10).cgColor
        layer.borderColor = NSColor.systemRed.withAlphaComponent(0.32).cgColor
    }

    func setText(_ text: String) {
        label.stringValue = text
    }

    func flashCopied() {
        flashGeneration += 1
        let generation = flashGeneration
        copyButton.title = L("已复制 ✓", "Copied ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.flashGeneration == generation else { return }
            self.copyButton.title = L("复制给 AI", "Copy for AI")
        }
    }
}
