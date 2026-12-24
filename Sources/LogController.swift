import AppKit

/// 支持右键单行上下文快捷筛选（只看/排除 Tag、复制行/错误、插入标记）的日志视图。
private final class LogTextView: NSTextView {
    var contextMenuProvider: ((Int) -> NSMenu?)?
    var lineIndexResolver: ((Int) -> Int)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)
        let lineIndex = lineIndexResolver?(charIndex) ?? Self.lineIndex(at: charIndex, in: string)
        if let custom = contextMenuProvider?(lineIndex) {
            return custom
        }
        return super.menu(for: event)
    }

    private static func lineIndex(at charIndex: Int, in text: String) -> Int {
        guard !text.isEmpty else { return -1 }
        let ns = text as NSString
        let clamped = min(max(charIndex, 0), max(0, ns.length - 1))
        var line = 0
        var pos = 0
        while pos < clamped {
            let range = ns.range(of: "\n", options: [], range: NSRange(location: pos, length: clamped - pos))
            if range.location == NSNotFound { break }
            line += 1
            pos = range.location + 1
        }
        return line
    }
}

/// 设备日志页面的控制器：后台线程高速解析、快捷筛选与排除语法、暂停缓冲、标记线、智能滚动与右键秒筛。
final class LogController: NSObject, NSSearchFieldDelegate {
    private let favoritesKey = "savedLogQueries"
    private static let quickLevels = [0, 2, 3, 4, 5] // 全部, D+, I+, W+, E+
    private static let presetQueries: [(title: String, query: String)] = [
        (L("仅本应用错误", "My App Errors"), "package:mine level:error"),
        (L("仅本应用警告+", "My App Warn+"), "package:mine level:warn"),
        (L("全部错误与崩溃", "All Errors & Fatal"), "level:error"),
    ]

    private let pageView = UI.vstack([], spacing: 10)
    private let devicePicker = DevicePicker(allowsEmptySelection: true, maxWidth: 360)
    private let queryField = NSSearchField()
    private let resetFilterButton = ActionButton(L("重置筛选", "Reset filters"), symbol: "xmark.circle", style: .icon)
    private let favoriteButton = ActionButton(L("收藏当前筛选", "Bookmark filter"), symbol: "star", style: .icon)
    private let favoritesPicker = NSPopUpButton()
    private let statusPill = StatusPill()
    private let statsLabel = UI.label("", size: 11.5, color: .secondaryLabelColor)
    private let errorJumpButton = NSButton(title: "", target: nil, action: nil)
    private let packageStatus = UI.note("")

    // 快捷筛选栏
    private let onlyMineButton = NSButton(title: L("仅本应用", "My App"), target: nil, action: nil)
    private let levelPicker = MagneticSegmentedControl(labels: [L("全部", "All"), "D+", "I+", "W+", "E+"])

    // 显示与动作控制
    private let compactToggle = NSButton(checkboxWithTitle: L("简洁显示", "Compact"), target: nil, action: nil)
    private let followToggle = NSButton(checkboxWithTitle: L("自动滚动", "Auto-scroll"), target: nil, action: nil)
    private let markerButton = ActionButton(L("插入标记线 (⌥⌘M)", "Insert marker (⌥⌘M)"), symbol: "bookmark.fill", style: .icon)
    private let pauseButton = ActionButton(L("暂停画面 (⇧⌘P)", "Pause display (⇧⌘P)"), symbol: "pause.fill", style: .icon)
    private let copyButton = ActionButton(L("复制可见日志", "Copy visible logs"), symbol: "doc.on.doc", style: .icon)
    private let exportButton = ActionButton(L("导出日志…", "Export logs…"), symbol: "square.and.arrow.up", style: .icon)
    private let findButton = ActionButton(L("查找 (⌘F)", "Find (⌘F)"), symbol: "magnifyingglass", style: .icon)
    private let clearButton = ActionButton(L("清空 (⌘K)", "Clear (⌘K)"), symbol: "trash", style: .icon)
    private let streamToggleButton = ActionButton(L("停止", "Stop"), symbol: "stop.fill", style: .destructive)

    // 悬浮辅助控件
    private let jumpBottomButton = NSButton(title: "", target: nil, action: nil)
    private let emptyFilterOverlay = NSStackView()
    private let emptyFilterLabel = UI.note("", size: 12.5)

    private let logScroll: NSScrollView
    private let logTextView: LogTextView
    var textView: NSTextView { logTextView }

    private var devices: [Device] = []
    private var currentDevice: Device?
    private var lastDevice: Device?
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
                lines = Array(lines.suffix(maxBufferedLines))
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

    // 日志缓冲与显示状态（仅在主线程访问）
    private var parsedInbox: ParsedLogInbox?
    private var history: [LogLine] = []
    private var displayedLines: [LogLine] = []
    private var displayedLineRanges: [NSRange] = []
    private var displayedErrorIndices: [Int] = []
    private var nextErrorCursor = 0
    private var currentIsAndroid = false
    private var packageUIDs: [String: Set<Int>]?
    private var lastFilters: String?
    private var lastOnlyMine = false
    private var lastQuickLevel = 0
    private var onlyMineFilter = false
    private var quickMinLevel = 0
    private var parsedQuery = LogQuery("", android: false)
    private var lastUIDs: Set<Int>?
    private var lastUIDsLoaded = false
    private var didFinish = false
    private var wasFollowing = false
    private var wasCompact = true
    private var hasStartedOnce = false
    private var isPaused = false
    private var pausedBufferedCount = 0
    private var userScrolledUp = false
    private var unreadSinceScrollUp = 0
    private var isProgrammaticScroll = false
    private var markerSequence = 0
    private var scrollObserver: NSObjectProtocol?
    private static let queryTokenRegex = try! NSRegularExpression(pattern: #"(?:[^\s"]+|"[^"]*")+"#)
    private static let markerDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let exportDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private static let levelAttributes: [[NSAttributedString.Key: Any]] = {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        return [
            NSColor.textColor, .secondaryLabelColor, .systemBlue, .systemGreen,
            .systemOrange, .systemRed, .systemPurple,
        ].map { [.font: font, .foregroundColor: $0] }
    }()

    private static var markerAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: UI.workbenchAccent,
        ]
    }

    var view: NSView { pageView }

    private var queryText: String {
        queryField.currentEditor()?.string ?? queryField.stringValue
    }

    var favorites: [String] {
        UserDefaults.standard.stringArray(forKey: favoritesKey) ?? []
    }

    var isStreamingOrStarting: Bool {
        isStarting || (process?.isRunning == true)
    }

    init(onRefreshDevices: @escaping () -> Void) {
        self.onRefreshDevices = onRefreshDevices
        let text = LogTextView()
        text.isEditable = false
        text.isRichText = false
        text.usesFindBar = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 10, height: 8)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.drawsBackground = true
        text.backgroundColor = .textBackgroundColor

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = text
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.cornerCurve = .continuous
        scroll.layer?.masksToBounds = true

        self.logScroll = scroll
        self.logTextView = text
        super.init()
        setupUI()
    }

    deinit {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
    }

    private func setupUI() {
        pageView.edgeInsets = NSEdgeInsets(top: 14, left: UI.pageMargin, bottom: 14, right: UI.pageMargin)

        // Row 1: 标题 + 状态胶囊 + 计数/错误跳转 + 设备选择 + 刷新
        let title = UI.label(Page.logs.localizedTitle, size: UI.titleSize, weight: .semibold)
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        statsLabel.isHidden = true

        configureErrorJumpButton()

        let refresh = ActionButton(L("刷新设备", "Refresh devices"), symbol: "arrow.clockwise", style: .icon) { [weak self] in
            self?.onRefreshDevices?()
        }
        devicePicker.onChange = { [weak self] device in
            guard let self else { return }
            guard let device else {
                self.lastDevice = nil
                self.stop()
                return
            }
            if self.currentDevice?.identifies(device) == true, self.isStreamingOrStarting { return }
            self.start(device: device)
        }
        refresh.setAccessibilityIdentifier("logs-refresh-devices")

        let topRow = UI.hstack([title, statusPill, UI.spacer(), devicePicker, refresh], spacing: 8)
        topRow.alignment = .centerY
        topRow.setCustomSpacing(10, after: title)
        topRow.setContentHuggingPriority(.required, for: .vertical)
        pageView.addFullWidth(topRow)

        // Row 2: 组合筛选输入框 + 重置 + 收藏 + 收藏/预设下拉
        queryField.placeholderString = L("package:mine tag:Http -tag:Noise level:w 关键词", "package:mine tag:Http -tag:Noise level:w keyword")
        queryField.toolTip = L(
            "支持 package:mine、tag:Http（多 Tag 用逗号，=精确匹配）、-tag:Noise（排除 Tag）、-词（排除关键词）、level:v/d/i/w/e/f、双引号短语。",
            "Supports package:mine, tag:Http (comma for multiple, =exact), -tag:Noise (exclude tag), -word (exclude keyword), level:v/d/i/w/e/f, quoted phrases."
        )
        queryField.setAccessibilityLabel("日志筛选")
        queryField.setAccessibilityIdentifier("logs-filter")
        queryField.delegate = self
        queryField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        resetFilterButton.isEnabled = false
        resetFilterButton.handler = { [weak self] in self?.resetAllFilters() }

        favoriteButton.handler = { [weak self] in self?.toggleFavorite() }

        favoritesPicker.bezelColor = UI.workbenchAccent
        favoritesPicker.target = self
        favoritesPicker.action = #selector(selectFavorite(_:))
        favoritesPicker.widthAnchor.constraint(equalToConstant: 112).isActive = true
        refreshFavorites()

        let filterRow = UI.hstack([queryField, resetFilterButton, favoriteButton, favoritesPicker], spacing: 6)
        filterRow.setContentHuggingPriority(.required, for: .vertical)
        pageView.addFullWidth(filterRow)

        // Row 3: 快捷筛选（仅本应用 + 级别分段） + 控制按钮组
        configureOnlyMineButton()
        levelPicker.selectedSegmentBezelColor = UI.workbenchAccent
        levelPicker.setAccessibilityLabel(L("快捷级别筛选", "Quick level filter"))
        levelPicker.onChange = { [weak self] idx in
            guard let self, Self.quickLevels.indices.contains(idx) else { return }
            self.quickMinLevel = Self.quickLevels[idx]
            self.updateResetFilterButton()
            self.drainAndRender(forceFilterCheck: true)
        }

        compactToggle.bezelColor = UI.workbenchAccent
        compactToggle.state = .on
        compactToggle.controlSize = .small
        compactToggle.font = .systemFont(ofSize: 12)
        compactToggle.target = self
        compactToggle.action = #selector(displayOptionChanged)
        compactToggle.toolTip = L("仅显示时间、等级、Tag 和正文", "Show only timestamp, level, tag, and message")

        followToggle.bezelColor = UI.workbenchAccent
        followToggle.state = .off
        followToggle.controlSize = .small
        followToggle.font = .systemFont(ofSize: 12)
        followToggle.target = self
        followToggle.action = #selector(followToggleChanged)
        followToggle.toolTip = L("自动滚到底部；向上滚动浏览历史时会自动暂缓跟随", "Follow latest logs; automatically pauses when you scroll up")

        markerButton.handler = { [weak self] in self?.insertMarker() }
        pauseButton.isEnabled = false
        pauseButton.handler = { [weak self] in self?.togglePause() }
        copyButton.isEnabled = false
        copyButton.handler = { [weak self] in self?.copyVisibleLogs() }
        exportButton.isEnabled = false
        exportButton.handler = { [weak self] in self?.exportVisibleLogs() }
        findButton.handler = { [weak self] in self?.showFindBar() }
        clearButton.handler = { [weak self] in self?.clearLogs() }
        streamToggleButton.isEnabled = false
        streamToggleButton.handler = { [weak self] in self?.handleStreamToggleButton() }

        let controlsRow = UI.hstack([
            onlyMineButton,
            levelPicker,
            UI.spacer(),
            markerButton,
            pauseButton,
            copyButton,
            exportButton,
            findButton,
            clearButton,
            streamToggleButton,
        ], spacing: 6)
        controlsRow.setContentHuggingPriority(.required, for: .vertical)

        packageStatus.isHidden = true
        packageStatus.textColor = .systemOrange
        pageView.addFullWidth(controlsRow)
        pageView.addFullWidth(packageStatus)

        // 日志正文容器 + 悬浮「回到底部」+ 筛选无匹配提示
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
        logTextView.setAccessibilityLabel("日志正文")
        logTextView.lineIndexResolver = { [weak self] charIndex in
            self?.lineIndexBinarySearch(at: charIndex) ?? -1
        }
        logTextView.contextMenuProvider = { [weak self] lineIndex in
            self?.makeContextMenu(forLineIndex: lineIndex)
        }

        setupJumpBottomButton(in: logFrame)
        setupEmptyFilterOverlay(in: logFrame)
        setupScrollObserver()

        pageView.addFullWidth(logFrame)

        // 底部精简状态栏：实时行数统计、错误一键跳转、简洁显示与自动滚动开关（窄窗不拥挤）
        let footerRow = UI.hstack([statsLabel, errorJumpButton, UI.spacer(), compactToggle, followToggle], spacing: 10)
        footerRow.alignment = .centerY
        footerRow.setContentHuggingPriority(.required, for: .vertical)
        pageView.addFullWidth(footerRow)

        logTextView.string = L(
            "选择本页右上角的设备后，实时日志会显示在这里。\n提示：右键任意日志行可一键「只看 Tag」或「排除 Tag」，点击 🔖 可插入排查标记线。",
            "Select a device in the top-right corner to stream live logs.\nTip: Right-click any log line to filter or exclude its tag, or click 🔖 to insert a marker."
        )
        logTextView.textColor = .secondaryLabelColor
    }

    private func configureOnlyMineButton() {
        onlyMineButton.bezelStyle = .rounded
        onlyMineButton.setButtonType(.pushOnPushOff)
        onlyMineButton.controlSize = .small
        onlyMineButton.font = .systemFont(ofSize: 12, weight: .medium)
        onlyMineButton.image = NSImage(systemSymbolName: "app.badge.checkmark", accessibilityDescription: L("仅本应用", "My App"))
        onlyMineButton.imagePosition = .imageLeading
        onlyMineButton.imageHugsTitle = true
        onlyMineButton.bezelColor = UI.workbenchAccent
        onlyMineButton.target = self
        onlyMineButton.action = #selector(toggleOnlyMine)
        onlyMineButton.toolTip = L("一键仅查看当前配置项目的日志（等同 package:mine）", "Filter logs to the configured app package (package:mine)")
        updateOnlyMineAppearance()
    }

    private func updateOnlyMineAppearance() {
        onlyMineButton.state = onlyMineFilter ? .on : .off
        onlyMineButton.contentTintColor = onlyMineFilter ? UI.workbenchAccent : .secondaryLabelColor
    }

    private func configureErrorJumpButton() {
        errorJumpButton.bezelStyle = .rounded
        errorJumpButton.controlSize = .small
        errorJumpButton.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        errorJumpButton.contentTintColor = .systemRed
        errorJumpButton.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L("跳转到下一条错误", "Jump to next error"))
        errorJumpButton.imagePosition = .imageLeading
        errorJumpButton.imageHugsTitle = true
        errorJumpButton.target = self
        errorJumpButton.action = #selector(jumpToNextError)
        errorJumpButton.toolTip = L("点击跳转到下一条 Error/Fatal 日志", "Click to jump to the next Error/Fatal log")
        errorJumpButton.isHidden = true
    }

    private func setupJumpBottomButton(in container: NSView) {
        jumpBottomButton.bezelStyle = .rounded
        jumpBottomButton.controlSize = .small
        jumpBottomButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        jumpBottomButton.bezelColor = UI.workbenchAccent
        jumpBottomButton.contentTintColor = UI.workbenchAccent
        jumpBottomButton.target = self
        jumpBottomButton.action = #selector(scrollToBottomAndResume)
        jumpBottomButton.isHidden = true
        jumpBottomButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(jumpBottomButton)
        NSLayoutConstraint.activate([
            jumpBottomButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            jumpBottomButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
        ])
    }

    private func setupEmptyFilterOverlay(in container: NSView) {
        emptyFilterOverlay.orientation = .vertical
        emptyFilterOverlay.alignment = .centerX
        emptyFilterOverlay.spacing = 8
        emptyFilterOverlay.isHidden = true
        emptyFilterOverlay.translatesAutoresizingMaskIntoConstraints = false

        emptyFilterLabel.alignment = .center
        let resetBtn = ActionButton(L("重置筛选", "Reset Filters"), symbol: "arrow.counterclockwise") { [weak self] in
            self?.resetAllFilters()
        }
        emptyFilterOverlay.addArrangedSubview(emptyFilterLabel)
        emptyFilterOverlay.addArrangedSubview(resetBtn)

        container.addSubview(emptyFilterOverlay)
        NSLayoutConstraint.activate([
            emptyFilterOverlay.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyFilterOverlay.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            emptyFilterOverlay.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -40),
        ])
    }

    private func setupScrollObserver() {
        logScroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: logScroll.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.handleScrollBoundsChanged()
        }
    }

    private func isNearBottom() -> Bool {
        let clip = logScroll.contentView
        guard let doc = logScroll.documentView else { return true }
        let docHeight = doc.bounds.height
        if docHeight <= clip.bounds.height + 12 { return true }
        return clip.bounds.maxY >= docHeight - 36
    }

    private func handleScrollBoundsChanged() {
        guard !isProgrammaticScroll else { return }
        let nearBottom = isNearBottom()
        if followToggle.state == .on {
            if !nearBottom {
                userScrolledUp = true
            } else {
                userScrolledUp = false
                unreadSinceScrollUp = 0
            }
        } else {
            userScrolledUp = !nearBottom && !displayedLines.isEmpty
            if nearBottom { unreadSinceScrollUp = 0 }
        }
        updateJumpBottomButton()
    }

    private func updateJumpBottomButton() {
        let shouldShow = userScrolledUp && !displayedLines.isEmpty
        jumpBottomButton.isHidden = !shouldShow
        if shouldShow {
            if unreadSinceScrollUp > 0 {
                jumpBottomButton.title = L("↓ 新日志 (+\(unreadSinceScrollUp))", "↓ New (+\(unreadSinceScrollUp))")
            } else {
                jumpBottomButton.title = L("↓ 回到底部", "↓ Bottom")
            }
        }
    }

    @objc private func scrollToBottomAndResume() {
        guard let storage = logTextView.textStorage else { return }
        userScrolledUp = false
        unreadSinceScrollUp = 0
        isProgrammaticScroll = true
        logTextView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
        isProgrammaticScroll = false
        updateJumpBottomButton()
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
        favoritesPicker.menu?.addItem(.separator())
        let presetHeader = NSMenuItem(title: L("常用预设", "Presets"), action: nil, keyEquivalent: "")
        presetHeader.isEnabled = false
        favoritesPicker.menu?.addItem(presetHeader)
        for preset in Self.presetQueries {
            let item = NSMenuItem(title: "\(preset.title)  (\(preset.query))", action: nil, keyEquivalent: "")
            item.representedObject = preset.query
            favoritesPicker.menu?.addItem(item)
        }
        favoritesPicker.isEnabled = true
        updateFavoriteButton()
    }

    func controlTextDidChange(_ notification: Notification) {
        if (notification.object as? NSSearchField) === queryField {
            updateFavoriteButton()
            updateResetFilterButton()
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

    @objc private func followToggleChanged() {
        if followToggle.state == .on {
            userScrolledUp = false
            unreadSinceScrollUp = 0
        }
        drainAndRender(forceFilterCheck: true)
        updateJumpBottomButton()
    }

    @objc private func toggleOnlyMine() {
        onlyMineFilter = (onlyMineButton.state == .on)
        updateOnlyMineAppearance()
        updateResetFilterButton()
        drainAndRender(forceFilterCheck: true)
    }

    private func updateResetFilterButton() {
        let hasText = !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        resetFilterButton.isEnabled = hasText || onlyMineFilter || quickMinLevel > 0
    }

    func resetAllFilters() {
        pageView.window?.endEditing(for: nil)
        queryField.stringValue = ""
        onlyMineFilter = false
        quickMinLevel = 0
        levelPicker.selectedSegment = 0
        updateOnlyMineAppearance()
        updateFavoriteButton()
        updateResetFilterButton()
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
        updateResetFilterButton()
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

    // MARK: - 右键快捷筛选与操作

    /// O(log N) 二分查找光标字符偏移对应的日志行号，替代逐字符扫换行符。
    private func lineIndexBinarySearch(at charIndex: Int) -> Int {
        guard !displayedLineRanges.isEmpty else { return -1 }
        var low = 0
        var high = displayedLineRanges.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let range = displayedLineRanges[mid]
            if charIndex < range.location {
                high = mid - 1
            } else if charIndex >= range.location + range.length {
                low = mid + 1
            } else {
                return mid
            }
        }
        return min(max(low, 0), displayedLineRanges.count - 1)
    }

    private func makeContextMenu(forLineIndex lineIndex: Int) -> NSMenu {
        let menu = NSMenu()
        let clickedLine = displayedLines.indices.contains(lineIndex) ? displayedLines[lineIndex] : nil

        if let line = clickedLine, !line.tag.isEmpty, !line.isMarker {
            let onlyItem = NSMenuItem(
                title: L("只看 Tag「\(line.tag)」", "Filter Only Tag \"\(line.tag)\""),
                action: #selector(contextFilterOnlyTag(_:)),
                keyEquivalent: ""
            )
            onlyItem.target = self
            onlyItem.representedObject = line.tag
            menu.addItem(onlyItem)

            let excludeItem = NSMenuItem(
                title: L("排除 Tag「\(line.tag)」", "Exclude Tag \"\(line.tag)\""),
                action: #selector(contextExcludeTag(_:)),
                keyEquivalent: ""
            )
            excludeItem.target = self
            excludeItem.representedObject = line.tag
            menu.addItem(excludeItem)
            menu.addItem(.separator())
        }

        if let line = clickedLine {
            let copyLineItem = NSMenuItem(
                title: L("复制当前行", "Copy This Line"),
                action: #selector(contextCopyLine(_:)),
                keyEquivalent: ""
            )
            copyLineItem.target = self
            copyLineItem.representedObject = line.raw
            menu.addItem(copyLineItem)
        }

        let copyAllItem = NSMenuItem(
            title: L("复制全部可见日志", "Copy All Visible Logs"),
            action: #selector(contextCopyVisible),
            keyEquivalent: ""
        )
        copyAllItem.target = self
        copyAllItem.isEnabled = !displayedLines.isEmpty
        menu.addItem(copyAllItem)

        let copyErrorsItem = NSMenuItem(
            title: L("复制全部错误日志（供 AI 分析）", "Copy All Errors (for AI)"),
            action: #selector(contextCopyErrorsForAI),
            keyEquivalent: ""
        )
        copyErrorsItem.target = self
        copyErrorsItem.isEnabled = !displayedErrorIndices.isEmpty
        menu.addItem(copyErrorsItem)

        menu.addItem(.separator())

        let markerItem = NSMenuItem(
            title: L("插入标记线", "Insert Marker Line"),
            action: #selector(contextInsertMarker),
            keyEquivalent: ""
        )
        markerItem.target = self
        menu.addItem(markerItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: L("复制选中内容", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        return menu
    }

    @objc private func contextFilterOnlyTag(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String, !tag.isEmpty else { return }
        applyTagFilter(tag, exclude: false)
    }

    @objc private func contextExcludeTag(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String, !tag.isEmpty else { return }
        applyTagFilter(tag, exclude: true)
    }

    func applyTagFilter(_ tag: String, exclude: Bool) {
        let formattedTag = tag.contains(" ") ? "\"\(tag)\"" : tag
        let token = exclude ? "-tag:\(formattedTag)" : "tag:\(formattedTag)"
        pageView.window?.endEditing(for: nil)
        let current = queryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = current as NSString
        let parts = Self.queryTokenRegex.matches(in: current, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
        if exclude {
            if !parts.contains(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) {
                queryField.stringValue = (parts + [token]).joined(separator: " ")
            }
        } else {
            // 替换已有的 tag: token，保留 package:/level:/-tag: 及带引号短语等其他条件
            let kept = parts.filter { !$0.lowercased().hasPrefix("tag:") }
            queryField.stringValue = (kept + [token]).joined(separator: " ")
        }
        updateFavoriteButton()
        updateResetFilterButton()
        drainAndRender(forceFilterCheck: true)
    }

    @objc private func contextCopyLine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(raw, forType: .string)
        ToastCenter.shared.show(L("已复制该行日志", "Log line copied"), style: .success)
    }

    @objc private func contextCopyVisible() { copyVisibleLogs() }
    @objc private func contextCopyErrorsForAI() { copyErrorsForAI() }
    @objc private func contextInsertMarker() { insertMarker() }

    // MARK: - 标记线、暂停、复制、导出与错误跳转

    func insertMarker() {
        hasStartedOnce = true
        markerSequence += 1
        let stamp = Self.markerDateFormatter.string(from: Date())
        let label = L("──── 标记 #\(markerSequence) · \(stamp) ────", "──── Marker #\(markerSequence) · \(stamp) ────")
        let markerLine = LogLine.marker(label)
        history.append(markerLine)
        if isPaused {
            isPaused = false
            pausedBufferedCount = 0
            updatePauseButtonUI()
            updateStreamingStatusPill()
        }
        drainAndRender(forceFilterCheck: true, forceRebuild: true)
        scrollToBottomAndResume()
    }

    func togglePause() {
        guard isStreamingOrStarting || isPaused else { return }
        isPaused.toggle()
        if !isPaused {
            pausedBufferedCount = 0
            updatePauseButtonUI()
            updateStreamingStatusPill()
            drainAndRender(forceFilterCheck: true, forceRebuild: true)
        } else {
            updatePauseButtonUI()
            updatePausedStatusPill()
        }
    }

    private func updatePauseButtonUI() {
        pauseButton.image = NSImage(
            systemSymbolName: isPaused ? "play.circle.fill" : "pause.fill",
            accessibilityDescription: isPaused ? L("继续刷新画面", "Resume display") : L("暂停画面", "Pause display")
        )
        pauseButton.contentTintColor = isPaused ? UI.workbenchAccent : nil
        pauseButton.toolTip = isPaused
            ? L("继续刷新日志画面（后台缓冲的新日志将立即显示）", "Resume live display (buffered logs will appear immediately)")
            : L("暂停刷新画面以便阅读，后台继续收集不丢日志 (⇧⌘P)", "Pause display while continuing to buffer logs (⇧⌘P)")
    }

    private func updatePausedStatusPill() {
        let text = pausedBufferedCount > 0
            ? L("已暂停 · 新到 \(pausedBufferedCount) 条", "Paused · +\(pausedBufferedCount) new")
            : L("已暂停", "Paused")
        statusPill.set(.warning, text)
    }

    private func updateStreamingStatusPill() {
        if isStarting {
            statusPill.set(.running, L("正在连接 · \(currentDevice?.label ?? "")", "Connecting · \(currentDevice?.label ?? "")"))
        } else if process?.isRunning == true {
            statusPill.set(.running, L("正在读取 · \(currentDevice?.label ?? "日志")", "Streaming · \(currentDevice?.label ?? "Logs")"))
        }
    }

    func copyVisibleLogs() {
        let content = logTextView.string
        guard !content.isEmpty, !displayedLines.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(content, forType: .string)
        ToastCenter.shared.show(
            L("已复制 \(displayedLines.count) 条日志", "Copied \(displayedLines.count) log lines"),
            style: .success
        )
    }

    func copyErrorsForAI() {
        guard !displayedErrorIndices.isEmpty else { return }
        let compact = compactToggle.state == .on
        let deviceName = currentDevice?.label ?? lastDevice?.label ?? "Unknown"
        var lines: [String] = [
            "### Device Error Logs (\(deviceName))",
            "Filter: \(queryText.isEmpty ? "(none)" : queryText)",
            "Count: \(displayedErrorIndices.count)",
            "```",
        ]
        for idx in displayedErrorIndices where displayedLines.indices.contains(idx) {
            lines.append(displayedLines[idx].displayText(compact: compact))
        }
        lines.append("```")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
        ToastCenter.shared.show(
            L("已复制 \(displayedErrorIndices.count) 条错误日志", "Copied \(displayedErrorIndices.count) error lines"),
            detail: L("可直接粘贴给 AI 排查", "Ready to paste into AI chat"),
            style: .success
        )
    }

    func exportVisibleLogs() {
        let content = logTextView.string
        guard !content.isEmpty, !displayedLines.isEmpty, let window = pageView.window else { return }
        let panel = NSSavePanel()
        let deviceTag = (currentDevice?.label ?? lastDevice?.label ?? "device")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        panel.nameFieldStringValue = "\(deviceTag)-\(Self.exportDateFormatter.string(from: Date())).log"
        panel.allowedContentTypes = [.plainText]
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                ToastCenter.shared.show(
                    L("日志已导出", "Logs exported"),
                    detail: url.lastPathComponent,
                    style: .success
                )
            } catch {
                ToastCenter.shared.show(L("导出失败", "Export failed"), detail: error.localizedDescription, style: .warning)
            }
        }
    }

    @objc private func jumpToNextError() {
        guard !displayedErrorIndices.isEmpty else { return }
        if nextErrorCursor >= displayedErrorIndices.count { nextErrorCursor = 0 }
        let lineIdx = displayedErrorIndices[nextErrorCursor]
        nextErrorCursor = (nextErrorCursor + 1) % displayedErrorIndices.count
        guard displayedLineRanges.indices.contains(lineIdx) else { return }
        let range = displayedLineRanges[lineIdx]
        pageView.window?.makeFirstResponder(logTextView)
        isProgrammaticScroll = true
        logTextView.scrollRangeToVisible(range)
        logTextView.setSelectedRange(range)
        logTextView.showFindIndicator(for: range)
        isProgrammaticScroll = false
        handleScrollBoundsChanged()
    }

    private func updateStreamToggleButton() {
        if isStreamingOrStarting {
            streamToggleButton.title = L("停止", "Stop")
            streamToggleButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: L("停止", "Stop"))
            streamToggleButton.hasDestructiveAction = true
            streamToggleButton.contentTintColor = .systemRed
            streamToggleButton.bezelColor = nil
            streamToggleButton.isEnabled = true
            streamToggleButton.toolTip = L("停止采集设备日志 (⌘.)", "Stop streaming logs (⌘.)")
        } else if lastDevice != nil {
            streamToggleButton.title = L("重新开始", "Restart")
            streamToggleButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: L("重新开始", "Restart"))
            streamToggleButton.hasDestructiveAction = false
            streamToggleButton.contentTintColor = nil
            streamToggleButton.bezelColor = UI.workbenchAccent
            streamToggleButton.isEnabled = true
            streamToggleButton.toolTip = L("重新连接当前设备开始采集日志", "Reconnect and start streaming logs")
        } else {
            streamToggleButton.title = L("停止", "Stop")
            streamToggleButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: L("停止", "Stop"))
            streamToggleButton.hasDestructiveAction = true
            streamToggleButton.contentTintColor = .systemRed
            streamToggleButton.bezelColor = nil
            streamToggleButton.isEnabled = false
        }
    }

    private func handleStreamToggleButton() {
        if isStreamingOrStarting {
            stopStreaming()
        } else if let device = lastDevice {
            start(device: device)
        }
    }

    // MARK: - 采集控制

    func start(device: Device) {
        stop()
        hasStartedOnce = true
        isStarting = true
        let generation = startGeneration
        currentDevice = device
        lastDevice = device
        devicePicker.select(device)
        if !lastQuery.isEmpty && queryField.stringValue.isEmpty {
            queryField.stringValue = lastQuery
        }
        updateFavoriteButton()
        updateResetFilterButton()
        logTextView.string = ""
        logTextView.textColor = .textColor
        packageStatus.isHidden = true
        emptyFilterOverlay.isHidden = true
        statusPill.set(.running, L("正在连接 · \(device.label)", "Connecting · \(device.label)"))
        pauseButton.isEnabled = true
        updatePauseButtonUI()
        updateStreamToggleButton()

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
        hasStartedOnce = true
        currentDevice = device
        if let device { lastDevice = device }
        devicePicker.select(device)
        if !lastQuery.isEmpty && queryField.stringValue.isEmpty {
            queryField.stringValue = lastQuery
        }
        updateFavoriteButton()
        updateResetFilterButton()

        logTextView.string = ""
        logTextView.textColor = .textColor
        packageStatus.isHidden = true
        emptyFilterOverlay.isHidden = true
        statusPill.set(.running, L("正在读取 · \(device?.label ?? "日志")", "Streaming · \(device?.label ?? "Logs")"))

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
            logTextView.string = error.localizedDescription
            statusPill.set(.failure, L("启动失败", "Failed to start"))
            pauseButton.isEnabled = false
            updateStreamToggleButton()
            return
        }

        self.process = proc
        let isAndroid = device?.isAndroid ?? false
        self.currentIsAndroid = isAndroid
        self.packageUIDs = nil
        self.lastFilters = nil
        self.lastOnlyMine = !onlyMineFilter
        self.lastQuickLevel = -1
        self.parsedQuery = LogQuery("", android: isAndroid)
        self.lastUIDs = nil
        self.lastUIDsLoaded = false
        self.didFinish = false
        self.wasFollowing = false
        self.wasCompact = self.compactToggle.state == .on
        self.isPaused = false
        self.pausedBufferedCount = 0
        self.userScrolledUp = false
        self.unreadSinceScrollUp = 0
        self.history.removeAll(keepingCapacity: true)
        self.displayedLines.removeAll(keepingCapacity: true)
        self.displayedLineRanges.removeAll(keepingCapacity: true)
        self.displayedErrorIndices.removeAll(keepingCapacity: true)
        self.nextErrorCursor = 0
        self.updateStatsAndButtons()
        self.pauseButton.isEnabled = true
        self.updatePauseButtonUI()
        self.updateStreamToggleButton()
        self.updateJumpBottomButton()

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

    private func drainAndRender(forceFilterCheck: Bool, forceRebuild: Bool = false) {
        let (incoming, skipped, exitCode) = parsedInbox?.drain() ?? ([], false, nil)
        let filterState = queryText
        let compact = compactToggle.state == .on
        let following = followToggle.state == .on
        let uidsLoaded = packageUIDs != nil
        let uidsPreview = packageUIDs?[parsedQuery.package]

        var newLines: [LogLine] = []
        if skipped {
            newLines.append(LogLine(L("日志量过大，已跳过部分较早输出。", "Log volume too high; skipped earlier lines."), android: false))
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
            history = Array(history.suffix(retainedHistory))
        }

        // 暂停模式下只缓存数据、更新新到计数，不触碰 UI 文本视图（用户主动修改筛选条件时仍即时响应）
        if isPaused && !forceFilterCheck && !forceRebuild {
            if !newLines.isEmpty {
                pausedBufferedCount += newLines.count
                updatePausedStatusPill()
                updateStatsAndButtons()
            }
            handleProcessExitIfNeeded(exitCode)
            return
        }

        let filtersDirty = filterState != lastFilters || onlyMineFilter != lastOnlyMine || quickMinLevel != lastQuickLevel
        if !forceFilterCheck && !forceRebuild
            && newLines.isEmpty && exitCode == nil
            && !filtersDirty
            && compact == wasCompact
            && uidsPreview == lastUIDs
            && uidsLoaded == lastUIDsLoaded
            && following == wasFollowing {
            return
        }
        lastUIDsLoaded = uidsLoaded

        if filtersDirty {
            parsedQuery = LogQuery(filterState, android: currentIsAndroid, forceMine: onlyMineFilter, minLevel: quickMinLevel)
            updateFavoriteButton()
            updateResetFilterButton()
        }

        let uids = packageUIDs?[parsedQuery.package]
        if let error = parsedQuery.error {
            packageStatus.stringValue = error
            packageStatus.isHidden = false
        } else if currentIsAndroid && !parsedQuery.package.isEmpty && uids == nil {
            packageStatus.stringValue = packageUIDs == nil ? L("正在读取设备包名…", "Loading device packages…")
                : (packageUIDs?.isEmpty == true ? L("无法读取设备包名。", "Unable to read device packages.") : L("设备上未找到这个包名。", "Package not found on device."))
            packageStatus.isHidden = false
        } else {
            packageStatus.isHidden = true
        }

        let rebuild = forceRebuild || trimmed || filtersDirty || uids != lastUIDs || compact != wasCompact
        wasCompact = compact
        if rebuild {
            lastFilters = filterState
            lastOnlyMine = onlyMineFilter
            lastQuickLevel = quickMinLevel
            lastUIDs = uids
            if isPaused && pausedBufferedCount > 0 {
                pausedBufferedCount = 0
                updatePausedStatusPill()
            }
        }

        let isAndroid = currentIsAndroid
        let query = parsedQuery
        let source = rebuild ? history : newLines
        if hasStartedOnce, let storage = logTextView.textStorage {
            if rebuild || !newLines.isEmpty {
                var combinedText = String()
                combinedText.reserveCapacity(min(source.count * 96, 1_048_576))
                // 合并相邻同样式区间（styleIndex: -1 表示 marker，0..<levelAttributes.count 表示日志级别），将数千次 NSAttributedString 分配压为 1 次。
                var styleRuns: [(location: Int, length: Int, styleIndex: Int)] = []
                styleRuns.reserveCapacity(min(source.count, 512))
                var appendedLines: [LogLine] = []
                appendedLines.reserveCapacity(min(source.count, 512))
                var appendedRanges: [NSRange] = []
                appendedRanges.reserveCapacity(min(source.count, 512))
                var appendedErrorIndices: [Int] = []
                let baseCharOffset = rebuild ? 0 : storage.length
                let baseLineIndex = rebuild ? 0 : displayedLines.count
                var currentUTF16Offset = 0

                for line in source where line.matches(query, android: isAndroid, uids: uids) {
                    let text = line.displayText(compact: compact)
                    let lineUTF16Len = text.utf16.count + 1
                    combinedText.append(text)
                    combinedText.append("\n")

                    let styleIndex = line.isMarker ? -1 : min(max(line.level, 0), Self.levelAttributes.count - 1)
                    if let lastIdx = styleRuns.indices.last, styleRuns[lastIdx].styleIndex == styleIndex {
                        styleRuns[lastIdx].length += lineUTF16Len
                    } else {
                        styleRuns.append((currentUTF16Offset, lineUTF16Len, styleIndex))
                    }

                    let range = NSRange(location: baseCharOffset + currentUTF16Offset, length: lineUTF16Len)
                    if line.level >= 5 {
                        appendedErrorIndices.append(baseLineIndex + appendedLines.count)
                    }
                    appendedLines.append(line)
                    appendedRanges.append(range)
                    currentUTF16Offset += lineUTF16Len
                }

                let output: NSMutableAttributedString
                if combinedText.isEmpty {
                    output = NSMutableAttributedString()
                } else {
                    // 选择出现次数最多的样式作为整段基底属性，跳过多数区间的 addAttributes 调用
                    var styleCounts = [Int](repeating: 0, count: Self.levelAttributes.count)
                    for run in styleRuns where run.styleIndex >= 0 && run.styleIndex < styleCounts.count {
                        styleCounts[run.styleIndex] += 1
                    }
                    var baseStyleIndex = 0
                    var bestCount = styleCounts[0]
                    for idx in 1..<styleCounts.count where styleCounts[idx] > bestCount {
                        bestCount = styleCounts[idx]
                        baseStyleIndex = idx
                    }
                    output = NSMutableAttributedString(string: combinedText, attributes: Self.levelAttributes[baseStyleIndex])
                    let markerAttrs = Self.markerAttributes
                    output.beginEditing()
                    for run in styleRuns where run.styleIndex != baseStyleIndex {
                        let attrs = run.styleIndex == -1 ? markerAttrs : Self.levelAttributes[run.styleIndex]
                        output.addAttributes(attrs, range: NSRange(location: run.location, length: run.length))
                    }
                    output.endEditing()
                }

                if rebuild {
                    displayedLines = appendedLines
                    displayedLineRanges = appendedRanges
                    displayedErrorIndices = appendedErrorIndices
                    nextErrorCursor = 0
                } else if !appendedLines.isEmpty {
                    displayedLines.append(contentsOf: appendedLines)
                    displayedLineRanges.append(contentsOf: appendedRanges)
                    displayedErrorIndices.append(contentsOf: appendedErrorIndices)
                }

                if rebuild || output.length > 0 {
                    let clip = logScroll.contentView
                    let position = clip.bounds.origin
                    isProgrammaticScroll = true
                    storage.beginEditing()
                    if rebuild { storage.setAttributedString(output) }
                    else { storage.append(output) }
                    storage.endEditing()
                    if following && !userScrolledUp {
                        logTextView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
                    } else if clip.bounds.origin != position {
                        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: position, size: clip.bounds.size)).origin)
                        logScroll.reflectScrolledClipView(clip)
                    }
                    isProgrammaticScroll = false

                    if !rebuild && userScrolledUp && !appendedLines.isEmpty {
                        unreadSinceScrollUp += appendedLines.count
                        updateJumpBottomButton()
                    }
                }
            }
            if following && !wasFollowing && !userScrolledUp {
                isProgrammaticScroll = true
                logTextView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
                isProgrammaticScroll = false
            }
        }
        wasFollowing = following
        updateStatsAndButtons()
        handleProcessExitIfNeeded(exitCode)
    }

    private func updateStatsAndButtons() {
        let total = history.count
        let visible = displayedLines.count
        if total > 0 {
            statsLabel.isHidden = false
            statsLabel.stringValue = visible == total
                ? L("\(total) 条", "\(total) lines")
                : L("显示 \(visible) / \(total) 条", "\(visible) / \(total) lines")
        } else {
            statsLabel.isHidden = true
            statsLabel.stringValue = ""
        }

        let errorCount = displayedErrorIndices.count
        errorJumpButton.isHidden = errorCount == 0
        if errorCount > 0 {
            errorJumpButton.title = "E \(errorCount)"
        }

        let hasVisible = visible > 0
        copyButton.isEnabled = hasVisible
        exportButton.isEnabled = hasVisible

        let showZeroMatch = total > 0 && visible == 0 && parsedQuery.error == nil
        emptyFilterOverlay.isHidden = !showZeroMatch
        if showZeroMatch {
            emptyFilterLabel.stringValue = L(
                "已收集 \(total) 条日志，当前筛选条件无匹配",
                "Collected \(total) log lines, none match the current filters"
            )
        }
    }

    private func handleProcessExitIfNeeded(_ exitCode: Int32?) {
        guard let exitCode, !didFinish else { return }
        didFinish = true
        isPaused = false
        pausedBufferedCount = 0
        pauseButton.isEnabled = false
        updatePauseButtonUI()
        let stoppedByUser = statusPill.text.hasPrefix("正在停止") || statusPill.text.hasPrefix("Stopping") || exitCode == 0
        statusPill.set(stoppedByUser ? .idle : .failure,
                       stoppedByUser ? L("采集已停止", "Stopped") : L("采集结束（退出码 \(exitCode)）", "Ended (exit \(exitCode))"))
        process = nil
        updateStreamToggleButton()
        // 流结束后停止 4Hz 轮询定时器，彻底消除后台空闲唤醒；用户修改筛选或切换简洁模式仍可实时过滤历史日志。
        timer?.invalidate()
        timer = nil
    }

    func stopStreaming() {
        if isStarting {
            let previousDevice = lastDevice
            stop()
            lastDevice = previousDevice
            statusPill.set(.idle, L("采集已停止", "Stopped"))
            updateStreamToggleButton()
            return
        }
        guard let process, process.isRunning else { return }
        statusPill.set(.running, L("正在停止", "Stopping"))
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            ToolboxProcesses.terminateTree(pid: pid, graceMilliseconds: 150)
        }
    }

    func stop() {
        startGeneration += 1
        isStarting = false
        isPaused = false
        pausedBufferedCount = 0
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
        pauseButton.isEnabled = false
        updatePauseButtonUI()
        updateStreamToggleButton()
        statusPill.set(.idle, L("空闲", "Idle"))
    }

    func clearLogs() {
        _ = parsedInbox?.drain()
        history.removeAll()
        displayedLines.removeAll()
        displayedLineRanges.removeAll()
        displayedErrorIndices.removeAll()
        nextErrorCursor = 0
        pausedBufferedCount = 0
        userScrolledUp = false
        unreadSinceScrollUp = 0
        logTextView.string = ""
        updateStatsAndButtons()
        updateJumpBottomButton()
    }

    func showFindBar() {
        pageView.window?.makeFirstResponder(logTextView)
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.showFindInterface.rawValue
        logTextView.performTextFinderAction(action)
    }

    func focusFilterField() {
        pageView.window?.makeFirstResponder(queryField)
    }

    // MARK: - 测试辅助（仅供 --check 使用）

    func configureForSelfTest(query: String? = nil) {
        if let query { queryField.stringValue = query }
        updateFavoriteButton()
        updateResetFilterButton()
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
    var displayedLineCountForSelfTest: Int { displayedLines.count }
    var errorCountForSelfTest: Int { displayedErrorIndices.count }
    var isPausedForSelfTest: Bool { isPaused }
}
