import AppKit

/// 设备日志页面的控制器：后台线程高速解析、主线程防抖筛选、即时切换与流结束自动停表。
final class LogController: NSObject, NSSearchFieldDelegate {
    private let favoritesKey = "savedLogQueries"
    private let pageView = UI.vstack([], spacing: 12)
    private let devicePicker = DevicePicker(allowsEmptySelection: true, maxWidth: 380)
    private let queryField = NSSearchField()
    private let favoriteButton = ActionButton(L("收藏当前筛选", "Bookmark filter"), symbol: "star", style: .icon)
    private let favoritesPicker = NSPopUpButton()
    private let statusPill = StatusPill()
    private let packageStatus = UI.note("")
    private let compactToggle = NSButton(checkboxWithTitle: L("简洁显示", "Compact"), target: nil, action: nil)
    private let followToggle = NSButton(checkboxWithTitle: L("自动滚动", "Auto-scroll"), target: nil, action: nil)
    private let clearButton = ActionButton(L("清空", "Clear"), symbol: "trash")
    private let findButton = ActionButton(L("查找", "Find"), symbol: "magnifyingglass")
    private let stopButton = ActionButton(L("停止", "Stop"), symbol: "stop.fill", style: .destructive)
    private let logScroll: NSScrollView
    let textView: NSTextView

    private var devices: [Device] = []
    private var currentDevice: Device?
    private var process: Process?
    private var timer: Timer?
    private var filterDebounceWork: DispatchWorkItem?
    private var startGeneration = 0
    private var isStarting = false
    private var lastQuery = ""
    private var onRefreshDevices: (() -> Void)?

    /// 后台线程解析完成的日志行缓冲队列，主线程只做轻量过滤和 NSTextStorage 渲染。
    private final class ParsedLogInbox {
        private let lock = NSLock()
        private var lines: [LogLine] = []
        private var skipped = false
        private var status: Int32?
        private let maxBufferedLines = 4_000

        func append(_ batch: [LogLine]) {
            guard !batch.isEmpty else { return }
            lock.lock()
            lines.append(contentsOf: batch)
            if lines.count > maxBufferedLines {
                skipped = true
                lines.removeFirst(lines.count - maxBufferedLines)
            }
            lock.unlock()
        }

        func finish(_ status: Int32) {
            lock.lock()
            self.status = status
            lock.unlock()
        }

        func drain() -> ([LogLine], Bool, Int32?) {
            lock.lock()
            let result = (lines, skipped, status)
            lines.removeAll(keepingCapacity: true)
            skipped = false
            lock.unlock()
            return result
        }
    }

    // 日志缓冲状态（仅在主线程访问）
    private var parsedInbox: ParsedLogInbox?
    private var history: [LogLine] = []
    private var currentIsAndroid = false
    private var packageUIDs: [String: Set<Int>]?
    private var lastFilters: String?
    private var parsedQuery = LogQuery("", android: false)
    private var lastUIDs: Set<Int>?
    private var lastUIDsLoaded = false
    private var didFinish = false
    private var wasFollowing = false
    private var wasCompact = true
    private static let levelAttributes: [[NSAttributedString.Key: Any]] = {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        return [
            NSColor.textColor, .secondaryLabelColor, .systemBlue, .systemGreen,
            .systemOrange, .systemRed, .systemPurple,
        ].map { [.font: font, .foregroundColor: $0] }
    }()

    var view: NSView { pageView }

    private var queryText: String {
        queryField.currentEditor()?.string ?? queryField.stringValue
    }

    var favorites: [String] {
        UserDefaults.standard.stringArray(forKey: favoritesKey) ?? []
    }

    init(onRefreshDevices: @escaping () -> Void) {
        self.onRefreshDevices = onRefreshDevices
        let (scroll, text) = UI.monospacedTextView(fontSize: 12)
        text.usesFindBar = true
        self.logScroll = scroll
        self.textView = text
        super.init()
        setupUI()
    }

    private func setupUI() {
        pageView.edgeInsets = NSEdgeInsets(top: 16, left: UI.pageMargin, bottom: 16, right: UI.pageMargin)

        let title = UI.label(Page.logs.localizedTitle, size: UI.titleSize, weight: .semibold)
        let refresh = ActionButton(L("刷新设备", "Refresh devices"), symbol: "arrow.clockwise", style: .icon) { [weak self] in
            self?.onRefreshDevices?()
        }
        devicePicker.onChange = { [weak self] device in
            guard let self else { return }
            guard let device else {
                self.stop()
                return
            }
            if self.currentDevice?.identifies(device) == true, (self.process?.isRunning == true || self.isStarting) { return }
            self.start(device: device)
        }
        refresh.setAccessibilityIdentifier("logs-refresh-devices")
        let topRow = UI.hstack([title, UI.spacer(), devicePicker, refresh], spacing: 8)
        topRow.alignment = .centerY
        topRow.setContentHuggingPriority(.required, for: .vertical)
        pageView.addFullWidth(topRow)

        queryField.placeholderString = L("package:mine tag:ExampleTag level:warn 关键词", "package:mine tag:ExampleTag level:warn keyword")
        queryField.toolTip = "package:mine 代表配置中的应用包名。可组合 package:、tag:、level:、message: 和关键词，带空格的词组用双引号。"
        queryField.setAccessibilityLabel("日志筛选")
        queryField.setAccessibilityIdentifier("logs-filter")
        queryField.delegate = self
        queryField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        favoriteButton.handler = { [weak self] in self?.toggleFavorite() }

        favoritesPicker.bezelColor = UI.workbenchAccent
        favoritesPicker.target = self
        favoritesPicker.action = #selector(selectFavorite(_:))
        favoritesPicker.widthAnchor.constraint(equalToConstant: 112).isActive = true
        refreshFavorites()

        let filterRow = UI.hstack([queryField, favoriteButton, favoritesPicker], spacing: 8)
        pageView.addFullWidth(filterRow)

        compactToggle.bezelColor = UI.workbenchAccent
        compactToggle.state = .on
        compactToggle.target = self
        compactToggle.action = #selector(displayOptionChanged)
        followToggle.bezelColor = UI.workbenchAccent
        followToggle.target = self
        followToggle.action = #selector(displayOptionChanged)
        compactToggle.toolTip = "仅显示时间、等级、Tag 和正文"
        followToggle.state = .off
        clearButton.toolTip = "清空工具箱中的日志，继续接收新日志"
        clearButton.handler = { [weak self] in self?.clearLogs() }
        findButton.handler = { [weak self] in self?.showFindBar() }
        stopButton.isEnabled = false
        stopButton.handler = { [weak self] in self?.stopStreaming() }

        let controlsRow = UI.hstack([
            statusPill,
            UI.spacer(),
            compactToggle,
            followToggle,
            findButton,
            clearButton,
            stopButton,
        ], spacing: 10)
        controlsRow.setContentHuggingPriority(.required, for: .vertical)

        packageStatus.isHidden = true
        packageStatus.textColor = .systemOrange
        pageView.addFullWidth(packageStatus)

        let logFrame = BorderedContainer(cornerRadius: UI.cardCornerRadius)
        logFrame.addSubview(logScroll)
        logScroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            logScroll.leadingAnchor.constraint(equalTo: logFrame.leadingAnchor, constant: 1),
            logScroll.trailingAnchor.constraint(equalTo: logFrame.trailingAnchor, constant: -1),
            logScroll.topAnchor.constraint(equalTo: logFrame.topAnchor, constant: 1),
            logScroll.bottomAnchor.constraint(equalTo: logFrame.bottomAnchor, constant: -1),
        ])
        logScroll.setContentHuggingPriority(.init(1), for: .vertical)
        logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        textView.setAccessibilityLabel("日志正文")
        pageView.addFullWidth(controlsRow)
        pageView.addFullWidth(logFrame)

        textView.string = L("选择本页右上角的设备后，日志会显示在这里。", "Select a device in the top-right corner to start streaming live logs.")
        textView.textColor = .secondaryLabelColor
    }

    // MARK: - 设备列表与筛选收藏

    func updateDevices(_ newDevices: [Device], emptyTitle: String) {
        devices = newDevices
        var displayDevices = newDevices
        if let current = currentDevice, !displayDevices.contains(where: { $0.identifies(current) }) {
            displayDevices.insert(current, at: 0)
        }
        devicePicker.reload(displayDevices, selected: currentDevice, emptyTitle: emptyTitle)
    }

    func refreshFavorites() {
        favoritesPicker.removeAllItems()
        favoritesPicker.addItem(withTitle: L("筛选收藏", "Bookmarks"))
        for query in favorites {
            let item = NSMenuItem(title: query, action: nil, keyEquivalent: "")
            item.representedObject = query
            favoritesPicker.menu?.addItem(item)
        }
        favoritesPicker.isEnabled = !favorites.isEmpty
        updateFavoriteButton()
    }

    func controlTextDidChange(_ notification: Notification) {
        if (notification.object as? NSSearchField) === queryField {
            updateFavoriteButton()
            scheduleDebouncedFilterRefresh()
        }
    }

    private func scheduleDebouncedFilterRefresh() {
        filterDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.drainAndRender(forceFilterCheck: true)
        }
        filterDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    @objc private func displayOptionChanged() {
        drainAndRender(forceFilterCheck: true)
    }

    private func updateFavoriteButton() {
        let current = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = favorites.contains(current)
        favoriteButton.image = NSImage(systemSymbolName: saved ? "star.fill" : "star",
                                       accessibilityDescription: saved ? "取消收藏当前筛选" : "收藏当前筛选")
        favoriteButton.contentTintColor = saved ? .systemYellow : .secondaryLabelColor
        favoriteButton.isEnabled = !current.isEmpty
        favoriteButton.toolTip = saved ? "取消收藏当前筛选" : "收藏当前筛选"
        favoriteButton.setAccessibilityLabel(favoriteButton.toolTip)
    }

    @objc private func selectFavorite(_ sender: NSPopUpButton) {
        guard let query = sender.selectedItem?.representedObject as? String else { return }
        pageView.window?.endEditing(for: nil)
        queryField.stringValue = query
        sender.selectItem(at: 0)
        updateFavoriteButton()
        drainAndRender(forceFilterCheck: true)
    }

    private func toggleFavorite() {
        let query = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        var list = favorites
        if let index = list.firstIndex(of: query) {
            list.remove(at: index)
        } else {
            list.insert(query, at: 0)
        }
        UserDefaults.standard.set(list, forKey: favoritesKey)
        refreshFavorites()
    }

    // MARK: - 采集控制

    func start(device: Device) {
        stop()
        isStarting = true
        let generation = startGeneration
        currentDevice = device
        devicePicker.select(device)
        if !lastQuery.isEmpty && queryField.stringValue.isEmpty {
            queryField.stringValue = lastQuery
        }
        updateFavoriteButton()
        textView.string = ""
        textView.textColor = .textColor
        packageStatus.isHidden = true
        statusPill.set(.running, "正在连接 · \(device.label)")
        stopButton.isEnabled = true

        let tool = device.isAndroid ? Paths.adb : Paths.hdc
        let timeArgs = device.isAndroid
            ? ["-s", device.serial, "shell", "date", "+%m-%d_%H:%M:%S.000"]
            : ["-t", device.serial, "shell", "date", "+%m-%d_%H:%M:%S.000"]

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deviceTime = Shell.capture(tool, timeArgs, timeout: 2.5)
                .map { String(decoding: $0, as: UTF8.self) }
                .flatMap(LogStartFilter.parseDeviceTimestamp)
            let arguments: [String]
            if device.isAndroid {
                arguments = ["-s", device.serial, "logcat", "-T", "1", "-v", "threadtime", "-v", "uid"]
            } else {
                arguments = ["-t", device.serial, "hilog"]
            }
            DispatchQueue.main.async {
                guard let self, self.startGeneration == generation else { return }
                self.isStarting = false
                self.startStream(tool: tool, arguments: arguments, device: device, sinceTimestamp: deviceTime)
            }
        }
    }

    func startStream(tool: URL, arguments: [String], device: Device?, sinceTimestamp: String? = nil) {
        stop()
        currentDevice = device
        devicePicker.select(device)
        if !lastQuery.isEmpty && queryField.stringValue.isEmpty {
            queryField.stringValue = lastQuery
        }
        updateFavoriteButton()

        textView.string = ""
        textView.textColor = .textColor
        packageStatus.isHidden = true
        statusPill.set(.running, "正在读取 · \(device?.label ?? "日志")")
        stopButton.isEnabled = true

        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = tool
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try ToolboxProcesses.start(proc)
        } catch {
            textView.string = error.localizedDescription
            statusPill.set(.failure, "启动失败")
            stopButton.isEnabled = false
            return
        }

        self.process = proc
        let isAndroid = device?.isAndroid ?? false
        self.currentIsAndroid = isAndroid
        self.packageUIDs = nil
        self.lastFilters = nil
        self.parsedQuery = LogQuery("", android: isAndroid)
        self.lastUIDs = nil
        self.lastUIDsLoaded = false
        self.didFinish = false
        self.wasFollowing = false
        self.wasCompact = self.compactToggle.state == .on
        self.history.removeAll(keepingCapacity: true)

        let logInbox = ParsedLogInbox()
        self.parsedInbox = logInbox
        var startFilter = LogStartFilter(since: sinceTimestamp)

        // 在后台线程完成 UTF-8 切行与零正则 LogLine 解析，主线程零解析开销。
        DispatchQueue.global(qos: .userInitiated).async {
            let reader = pipe.fileHandleForReading
            var partial = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                let filtered = startFilter?.filter(chunk) ?? chunk
                guard !filtered.isEmpty else { continue }
                partial.append(filtered)
                if let lastNewline = partial.lastIndex(of: 10) {
                    let complete = Data(partial[...lastNewline])
                    partial = Data(partial.suffix(from: lastNewline + 1))
                    let batch = Self.parseLines(from: complete, android: isAndroid)
                    if !batch.isEmpty { logInbox.append(batch) }
                } else if partial.count > 256 * 1024 {
                    partial.removeAll(keepingCapacity: true)
                }
            }
            if !partial.isEmpty {
                let tailBatch = Self.parseLines(from: partial, android: isAndroid)
                if !tailBatch.isEmpty { logInbox.append(tailBatch) }
            }
            proc.waitUntilExit()
            ToolboxProcesses.finished(proc)
            if let diagnostics = startFilter?.finishDiagnostics(exitCode: proc.terminationStatus), !diagnostics.isEmpty {
                let diagBatch = Self.parseLines(from: diagnostics, android: false)
                if !diagBatch.isEmpty { logInbox.append(diagBatch) }
            }
            logInbox.finish(proc.terminationStatus)
        }

        if let androidSerial = (isAndroid ? device?.serial : nil) {
            let generation = startGeneration
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let listing = Shell.capture(tool, ["-s", androidSerial, "shell", "pm", "list", "packages", "-U"], timeout: 5.0)
                let resolved = listing.map(Shell.packageUIDs) ?? [:]
                DispatchQueue.main.async {
                    guard let self, self.startGeneration == generation else { return }
                    self.packageUIDs = resolved
                    self.drainAndRender(forceFilterCheck: true)
                }
            }
        }

        let pollTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.parsedInbox === logInbox else { return }
            self.drainAndRender(forceFilterCheck: false)
        }
        pollTimer.tolerance = 0.05
        timer = pollTimer
        RunLoop.main.add(pollTimer, forMode: .common)
    }

    private static func parseLines(from data: Data, android: Bool) -> [LogLine] {
        var result: [LogLine] = []
        let rawLines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        let slice = rawLines.suffix(3_000)
        result.reserveCapacity(slice.count)
        for line in slice {
            result.append(LogLine(String(line.prefix(2_048)), android: android))
        }
        return result
    }

    private func drainAndRender(forceFilterCheck: Bool) {
        let (incoming, skipped, exitCode) = parsedInbox?.drain() ?? ([], false, nil)
        let filterState = queryText
        let compact = compactToggle.state == .on
        let following = followToggle.state == .on
        let uidsLoaded = packageUIDs != nil
        let uidsPreview = packageUIDs?[parsedQuery.package]

        if !forceFilterCheck
            && incoming.isEmpty && !skipped && exitCode == nil
            && filterState == lastFilters
            && compact == wasCompact
            && uidsPreview == lastUIDs
            && uidsLoaded == lastUIDsLoaded
            && following == wasFollowing {
            return
        }
        lastUIDsLoaded = uidsLoaded

        var newLines: [LogLine] = []
        if skipped {
            newLines.append(LogLine("日志量过大，已跳过部分较早输出。", android: false))
        }
        if !incoming.isEmpty {
            newLines.append(contentsOf: incoming)
        }

        let historyLimit = 8_000
        let retainedHistory = 6_000
        if !newLines.isEmpty {
            history.append(contentsOf: newLines)
        }
        let trimmed = history.count > historyLimit
        if trimmed {
            history.removeFirst(history.count - retainedHistory)
        }

        let queryChanged = filterState != lastFilters
        if queryChanged {
            parsedQuery = LogQuery(filterState, android: currentIsAndroid)
            updateFavoriteButton()
        }

        let uids = packageUIDs?[parsedQuery.package]
        if let error = parsedQuery.error {
            packageStatus.stringValue = error
            packageStatus.isHidden = false
        } else if currentIsAndroid && !parsedQuery.package.isEmpty && uids == nil {
            packageStatus.stringValue = packageUIDs == nil ? "正在读取设备包名…"
                : (packageUIDs?.isEmpty == true ? "无法读取设备包名。" : "设备上未找到这个包名。")
            packageStatus.isHidden = false
        } else {
            packageStatus.isHidden = true
        }

        let rebuild = trimmed || queryChanged || uids != lastUIDs || compact != wasCompact
        wasCompact = compact
        if rebuild {
            lastFilters = filterState
            lastUIDs = uids
        }

        let isAndroid = currentIsAndroid
        let query = parsedQuery
        let matched = (rebuild ? history : newLines).lazy.filter {
            $0.matches(query, android: isAndroid, uids: uids)
        }
        if let storage = textView.textStorage {
            if rebuild || !newLines.isEmpty {
                let output = NSMutableAttributedString()
                for line in matched {
                    let attrs = Self.levelAttributes[min(max(line.level, 0), Self.levelAttributes.count - 1)]
                    output.append(NSAttributedString(string: line.displayText(compact: compact) + "\n", attributes: attrs))
                }
                if rebuild || output.length > 0 {
                    let clip = logScroll.contentView
                    let position = clip.bounds.origin
                    storage.beginEditing()
                    if rebuild { storage.setAttributedString(output) }
                    else { storage.append(output) }
                    storage.endEditing()
                    if following {
                        textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
                    } else if clip.bounds.origin != position {
                        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: position, size: clip.bounds.size)).origin)
                        logScroll.reflectScrolledClipView(clip)
                    }
                }
            }
            if following && !wasFollowing {
                textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
            }
        }
        wasFollowing = following

        if let exitCode, !didFinish {
            didFinish = true
            let stoppedByUser = statusPill.text.hasPrefix("正在停止") || exitCode == 0
            statusPill.set(stoppedByUser ? .idle : .failure,
                           stoppedByUser ? "采集已停止" : "采集结束（退出码 \(exitCode)）")
            stopButton.isEnabled = false
            process = nil
            // 流结束后停止 4Hz 轮询定时器，彻底消除后台空闲唤醒；用户修改筛选或切换简洁模式仍可实时过滤历史日志。
            timer?.invalidate()
            timer = nil
        }
    }

    func stopStreaming() {
        if isStarting {
            stop()
            statusPill.set(.idle, "采集已停止")
            return
        }
        guard let process, process.isRunning else { return }
        statusPill.set(.running, "正在停止")
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 150)
        }
    }

    func stop() {
        startGeneration += 1
        isStarting = false
        filterDebounceWork?.cancel()
        filterDebounceWork = nil
        if let process, process.isRunning {
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .userInitiated).async {
                ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 150)
            }
        }
        lastQuery = queryText
        timer?.invalidate()
        timer = nil
        process = nil
        parsedInbox = nil
        currentDevice = nil
        stopButton.isEnabled = false
        statusPill.set(.idle, L("空闲", "Idle"))
    }

    func clearLogs() {
        _ = parsedInbox?.drain()
        history.removeAll()
        textView.string = ""
    }

    func showFindBar() {
        pageView.window?.makeFirstResponder(textView)
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(action)
    }

    // MARK: - 测试辅助（仅供 --check 使用）

    func configureForSelfTest(query: String? = nil) {
        if let query { queryField.stringValue = query }
        updateFavoriteButton()
        drainAndRender(forceFilterCheck: true)
    }

    var currentQueryForSelfTest: String { queryText }
    var logScrollHeightForSelfTest: CGFloat { logScroll.frame.height }
    var isFindBarVisibleForSelfTest: Bool { logScroll.isFindBarVisible }
    func hideFindBarForSelfTest() { logScroll.isFindBarVisible = false }
    func focusQueryFieldForSelfTest() -> Bool { pageView.window?.makeFirstResponder(queryField) == true }
    func queryFieldEditorForSelfTest() -> NSText? { queryField.currentEditor() }
    func selectFavoriteForSelfTest(at index: Int) {
        favoritesPicker.selectItem(at: index)
        selectFavorite(favoritesPicker)
    }
    func toggleFavoriteForSelfTest() { toggleFavorite() }
    var isFollowOnForSelfTest: Bool { followToggle.state == .on }
    var selectedDeviceForSelfTest: Device? { devicePicker.selectedDevice }
    func selectDeviceForSelfTest(_ device: Device) {
        devicePicker.select(device)
    }
}
