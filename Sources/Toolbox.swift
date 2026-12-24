import AppKit
import ScreenCaptureKit
import CoreServices
import ServiceManagement

final class Toolbox: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation,
                       NSTableViewDataSource, NSTableViewDelegate {
    private enum SidebarRow {
        case section(String)
        case page(Page)
    }

    private let sidebarRows: [SidebarRow] = Page.sidebarLayout.flatMap { group in
        [.section(group.section)] + group.pages.map { .page($0) }
    }

    private let scriptsDirectory = Bundle.main.bundleURL.deletingLastPathComponent()
    private let loginService = SMAppService.mainApp
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var connectedDeviceCount = 0

    private var window: NSWindow?
    private let sidebar = AnimatedSidebarTableView()
    private var lastSelectedSidebarRow: Int = -1
    private let tabs = NSTabView()

    // 顶部运行栏
    private let runDevicePicker = DevicePicker(allowsEmptySelection: false, maxWidth: 340)
    private let runBuildPicker = MagneticSegmentedControl(labels: ["Debug", "Release"])
    private var brandIcon: IconBadge?
    private var refreshButton: ActionButton?
    private var screenshotButton: ActionButton?
    private var runButton: ActionButton?
    private let runStatus = UI.label("", size: 11, color: .secondaryLabelColor)
    private var isRefreshingDevices = false
    private var isCapturingScreenshot = false

    // 子模块
    private let runner = ProcessRunner()
    private lazy var logController = LogController { [weak self] in self?.refreshDevices() }
    private lazy var wirelessController = WirelessController(
        onDevicesMutated: { [weak self] in self?.refreshDevices() },
        onAlert: { [weak self] title, detail in self?.showAlert(title, detail) }
    )
    private lazy var healthController = HealthController()
    private lazy var buildReaper = BuildReaper(
        isToolboxBusy: { [weak self] in self?.runner.isRunning ?? false },
        onReaped: { [weak self] _, summary in
            guard let self, !self.runner.isRunning else { return }
            self.runStatus.stringValue = summary
            ToastCenter.shared.show(summary, style: .info)
        },
        onIdleTrim: { [weak self] in self?.runner.trimOutputIfIdle() }
    )
    private struct ActiveBuildContext {
        let platform: ProjectProfile.Platform
        let projectPath: String
        let isRelease: Bool
        let buildMode: String
        let action: String
        let taskName: String
        let startedAt: Date
        let managedReaper: Bool
    }
    private var activeBuildContext: ActiveBuildContext?
    private var reapMinutesPicker: MagneticSegmentedControl?

    // 设置控件
    private var loginButton: LiquidToggle?
    private var loginStatusLabel: NSTextField?
    private var menuBarPreviewStrip: MenuBarPreviewStrip?
    private var menuBarShowMainToggle: LiquidToggle?
    private var menuBarIconPicker: MenuBarIconPickerView?
    private var menuBarClickActionPicker: MagneticSegmentedControl?
    private var menuBarClickHintLabel: NSTextField?
    private var menuBarStatusBadgePicker: MagneticSegmentedControl?
    private var menuBarHealthToggle: LiquidToggle?
    private var settingsHealthSystemNotifToggle: LiquidToggle?
    private var settingsHealthDndPicker: MagneticSegmentedControl?
    private var settingsHealthDndHintLabel: NSTextField?
    private var isSyncingMenuBarControls = false
    private let frostedBackground = NSVisualEffectView()
    private let contentBackground = NSVisualEffectView()
    private let backgroundTint = NSBox()
    private let backgroundOpacityKey = "backgroundTintPercent"
    private let backgroundOpacityLabel = UI.note("")
    private var backgroundOpacitySlider: WakeSlider?
    private var themePicker: MagneticSegmentedControl?
    private var themeTransitionOverlay: NSView?
    private var sidebarRail: NSView?
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var runBarView: NSStackView?
    private var isSidebarHidden = false
    private var accessibilityObserver: NSObjectProtocol?
    private var systemThemeObserver: NSObjectProtocol?

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.write("applicationDidFinishLaunching: version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") bundle=\(Bundle.main.bundleURL.path)", category: .app)
        NSApp.appearance = AppTheme.effective.nsAppearance
        installMenu()
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatusBarAppearance()

        runner.onStateChange = { [weak self] in
            self?.updateRunButton()
            self?.updateRunnerVisibility()
            self?.updateStatusBarAppearance()
        }
        healthController.onOpenHealthPage = { [weak self] in self?.openPage(.health) }
        healthController.onSettingsChanged = { [weak self] _ in
            self?.syncMenuBarSettingsUI()
            self?.syncHealthSettingsUI()
        }
        healthController.start()

        runner.onProcessFinished = { [weak self] success in
            self?.healthController.notifyBuildFinished()
            if let self, self.currentPage == .cleanup, !CommandLine.arguments.contains("--check") {
                self.rebuildPage(.cleanup)
            }
            guard let self, let context = self.activeBuildContext else { return }
            self.activeBuildContext = nil
            let finishedAt = Date()
            let duration = (self.runner.lastDurationSeconds * 100).rounded() / 100
            let projectName = URL(fileURLWithPath: (context.projectPath as NSString).expandingTildeInPath).lastPathComponent
            let record = BuildHistoryStore.Record(
                startedAt: BuildHistoryStore.iso8601String(from: context.startedAt),
                finishedAt: BuildHistoryStore.iso8601String(from: finishedAt),
                timestamp: finishedAt.timeIntervalSince1970,
                platform: context.platform.rawValue,
                projectName: projectName,
                projectPath: context.projectPath,
                branch: self.runner.lastDetectedBranch,
                buildMode: context.buildMode,
                action: context.action,
                taskName: context.taskName,
                durationSeconds: duration,
                success: success,
                exitCode: self.runner.lastRecordedExitCode,
                artifactPath: self.runner.lastArtifactPath,
                managedReaper: context.managedReaper,
                buildSeconds: self.runner.lastBuildSeconds,
                installSeconds: self.runner.lastInstallSeconds,
                launchSeconds: self.runner.lastLaunchSeconds,
                injectedABI: self.runner.lastInjectedABI
            )
            BuildHistoryStore.appendAsync(record)
            self.buildReaper.scheduleAfterBuild(
                platform: context.platform,
                projectPath: context.projectPath,
                isRelease: context.isRelease
            )
        }
        runner.onAlert = { [weak self] title, detail in self?.showAlert(title, detail) }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAccessibilityAppearance()
        }
        systemThemeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard AppTheme.effective == .system else { return }
            DispatchQueue.main.async {
                self?.refreshAccessibilityAppearance()
            }
        }

        if CommandLine.arguments.contains("--check-login") {
            runLoginCheck()
            return
        }
        if CommandLine.arguments.contains("--check") {
            runSelfCheck()
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"),
           idx + 1 < CommandLine.arguments.count {
            runSnapshot(to: URL(fileURLWithPath: CommandLine.arguments[idx + 1]))
            return
        }

        let event = NSAppleEventManager.shared().currentAppleEvent
        if event?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) == nil {
            showWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { updateLoginControls() }

    func applicationWillTerminate(_ notification: Notification) {
        AppLog.write("applicationWillTerminate", category: .app)
        if let observer = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            accessibilityObserver = nil
        }
        if let observer = systemThemeObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            systemThemeObserver = nil
        }
        healthController.stop()
        buildReaper.cancelAll()
        runner.terminate()
        ToolboxProcesses.shutDown()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        logController.stop()
    }

    // MARK: - 菜单与快捷键

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        let hide = appMenu.addItem(withTitle: L("隐藏开发工具箱", "Hide Developer Toolbox"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hide.target = NSApp
        let hideOthers = appMenu.addItem(withTitle: L("隐藏其他", "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        hideOthers.target = NSApp
        let showAll = appMenu.addItem(withTitle: L("全部显示", "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        showAll.target = NSApp
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("退出开发工具箱", "Quit Developer Toolbox"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: L("文件", "File"))
        let runItem = file.addItem(withTitle: L("安装并启动", "Install & Launch"), action: #selector(runFromMenu), keyEquivalent: "r")
        runItem.keyEquivalentModifierMask = [.command, .shift]
        runItem.target = self
        let screenshotItem = file.addItem(withTitle: L("截取当前设备屏幕", "Capture Device Screen"), action: #selector(quickScreenshotFromMenu), keyEquivalent: "s")
        screenshotItem.keyEquivalentModifierMask = [.command, .shift]
        screenshotItem.target = self
        let saveLastShotItem = file.addItem(withTitle: L("保存上次截图到桌面", "Save Last Screenshot to Desktop"), action: #selector(saveLastScreenshotFromMenu), keyEquivalent: "")
        saveLastShotItem.target = self
        let stopItem = file.addItem(withTitle: L("停止当前任务", "Stop Current Task"), action: #selector(stopCurrentTaskFromMenu), keyEquivalent: ".")
        stopItem.target = self
        file.addItem(.separator())
        let addProjectItem = file.addItem(withTitle: L("添加项目…", "Add Project…"), action: #selector(addProjectFromMenu), keyEquivalent: "o")
        addProjectItem.target = self
        file.addItem(.separator())
        file.addItem(withTitle: L("关闭窗口", "Close Window"), action: #selector(closeMainWindow), keyEquivalent: "w").target = self
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: L("编辑", "Edit"))
        edit.addItem(withTitle: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = edit.addItem(withTitle: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        for (title, selector, key) in [
            (L("剪切", "Cut"), #selector(NSText.cut(_:)), "x"),
            (L("复制", "Copy"), #selector(NSText.copy(_:)), "c"),
            (L("粘贴", "Paste"), #selector(NSText.paste(_:)), "v"),
            (L("全选", "Select All"), #selector(NSText.selectAll(_:)), "a"),
        ] {
            edit.addItem(withTitle: title, action: selector, keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: L("查找日志…", "Find in Logs…"), action: #selector(findInLogs), keyEquivalent: "f").target = self
        edit.addItem(withTitle: L("聚焦日志筛选", "Focus Log Filter"), action: #selector(focusLogFilterFromMenu), keyEquivalent: "l").target = self
        let markerItem = edit.addItem(withTitle: L("插入日志标记线", "Insert Log Marker"), action: #selector(insertLogMarkerFromMenu), keyEquivalent: "m")
        markerItem.keyEquivalentModifierMask = [.command, .option]
        markerItem.target = self
        let pauseLogItem = edit.addItem(withTitle: L("暂停 / 继续日志画面", "Pause / Resume Log Display"), action: #selector(toggleLogPauseFromMenu), keyEquivalent: "p")
        pauseLogItem.keyEquivalentModifierMask = [.command, .shift]
        pauseLogItem.target = self
        edit.addItem(withTitle: L("清空输出 / 日志", "Clear Output / Logs"), action: #selector(clearCurrentOutputFromMenu), keyEquivalent: "k").target = self
        editItem.submenu = edit
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let view = NSMenu(title: L("显示", "View"))
        for (index, page) in Page.sidebarLayout.flatMap({ $0.pages }).enumerated() {
            let shortcut = index < 9 ? String(index + 1) : ""
            let item = view.addItem(withTitle: page.title, action: #selector(openPageFromMenu(_:)), keyEquivalent: shortcut)
            item.target = self
            item.tag = page.rawValue
        }
        view.addItem(.separator())
        let prevPageItem = view.addItem(withTitle: L("上一页", "Previous Page"), action: #selector(selectPreviousPage), keyEquivalent: "[")
        prevPageItem.keyEquivalentModifierMask = [.command, .shift]
        prevPageItem.target = self
        let nextPageItem = view.addItem(withTitle: L("下一页", "Next Page"), action: #selector(selectNextPage), keyEquivalent: "]")
        nextPageItem.keyEquivalentModifierMask = [.command, .shift]
        nextPageItem.target = self
        view.addItem(.separator())
        let toggleSidebarItem = view.addItem(withTitle: L("隐藏边栏", "Hide Sidebar"), action: #selector(toggleSidebar), keyEquivalent: "s")
        toggleSidebarItem.keyEquivalentModifierMask = [.command, .option]
        toggleSidebarItem.target = self
        let appearanceItem = NSMenuItem(title: L("外观", "Appearance"), action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: L("外观", "Appearance"))
        for (index, theme) in AppTheme.allCases.enumerated() {
            let item = appearanceMenu.addItem(withTitle: theme.localizedTitle, action: #selector(selectThemeFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
        }
        appearanceMenu.addItem(.separator())
        let toggleThemeItem = appearanceMenu.addItem(withTitle: L("切换浅色 / 深色", "Toggle Light / Dark"), action: #selector(toggleDarkModeFromMenu), keyEquivalent: "d")
        toggleThemeItem.keyEquivalentModifierMask = [.command, .shift]
        toggleThemeItem.target = self
        appearanceItem.submenu = appearanceMenu
        view.addItem(appearanceItem)
        view.addItem(.separator())
        let refresh = view.addItem(withTitle: L("刷新设备", "Refresh Devices"), action: #selector(refreshDevices), keyEquivalent: "r")
        refresh.target = self
        view.addItem(.separator())
        let fullScreenItem = view.addItem(withTitle: L("进入全屏", "Enter Full Screen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("窗口", "Window"))
        windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("缩放", "Zoom"), action: #selector(zoomMainWindow), keyEquivalent: "").target = self
        windowMenu.addItem(withTitle: L("恢复默认大小", "Reset Window Size"), action: #selector(resetWindowSize), keyEquivalent: "0").target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: L("前置全部窗口", "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(closeMainWindow), #selector(zoomMainWindow), #selector(resetWindowSize):
            return window?.isVisible == true
        case #selector(findInLogs), #selector(focusLogFilterFromMenu), #selector(insertLogMarkerFromMenu): return canFindInLogs
        case #selector(toggleLogPauseFromMenu): return canFindInLogs && (logController.isStreamingOrStarting || logController.isPausedForSelfTest)
        case #selector(refreshDevices): return !isRefreshingDevices
        case #selector(runFromMenu): return runButton?.isEnabled == true
        case #selector(quickScreenshotFromMenu): return canCaptureScreenshot
        case #selector(saveLastScreenshotFromMenu): return !isCapturingScreenshot
        case #selector(stopCurrentTaskFromMenu): return runner.isRunning || currentPage == .logs
        case #selector(clearCurrentOutputFromMenu):
            if currentPage == .logs { return true }
            return !runner.isHidden && runner.canClearOutput
        case #selector(selectPreviousPage), #selector(selectNextPage):
            return window?.isVisible == true
        case #selector(toggleSidebar):
            menuItem.title = isSidebarHidden ? L("显示边栏", "Show Sidebar") : L("隐藏边栏", "Hide Sidebar")
            return window?.isVisible == true
        case #selector(openPageFromMenu(_:)):
            menuItem.state = currentPage?.rawValue == menuItem.tag ? .on : .off
            return true
        case #selector(selectThemeFromMenu(_:)):
            let active = AppTheme.allCases.indices.contains(menuItem.tag) && AppTheme.effective == AppTheme.allCases[menuItem.tag]
            menuItem.state = active ? .on : .off
            return true
        default: return true
        }
    }

    @objc private func selectThemeFromMenu(_ item: NSMenuItem) {
        guard AppTheme.allCases.indices.contains(item.tag) else { return }
        let theme = AppTheme.allCases[item.tag]
        AppTheme.preference = theme
        let origin: NSPoint? = { () -> NSPoint? in
            guard let root = window?.contentView else { return nil }
            if currentPage == .settings, let center = themePicker?.selectedSegmentCenter(in: root) {
                return center
            }
            return NSPoint(x: root.bounds.midX, y: root.bounds.maxY - 24)
        }()
        applyTheme(theme, origin: origin, animated: true, showToast: true)
    }

    @objc private func toggleDarkModeFromMenu() {
        let isCurrentlyDark = (window?.effectiveAppearance ?? NSApp.effectiveAppearance)
            .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let nextTheme: AppTheme = isCurrentlyDark ? .light : .dark
        AppTheme.preference = nextTheme
        let origin: NSPoint? = { () -> NSPoint? in
            guard let root = window?.contentView else { return nil }
            if currentPage == .settings, let center = themePicker?.selectedSegmentCenter(in: root) {
                return center
            }
            return NSPoint(x: root.bounds.midX, y: root.bounds.maxY - 24)
        }()
        applyTheme(nextTheme, origin: origin, animated: true, showToast: true)
    }

    @objc private func stopCurrentTaskFromMenu() {
        if runner.isRunning {
            runner.terminate()
        } else if currentPage == .logs {
            logController.stopStreaming()
        }
    }

    @objc private func clearCurrentOutputFromMenu() {
        if currentPage == .logs {
            logController.clearLogs()
        } else if !runner.isHidden {
            runner.clearOutput()
        }
    }

    @objc private func addProjectFromMenu() {
        if window?.isVisible != true { showWindow() }
        pickAndAddProject()
    }

    @objc private func selectPreviousPage() {
        stepSidebarPage(by: -1)
    }

    @objc private func selectNextPage() {
        stepSidebarPage(by: 1)
    }

    private func stepSidebarPage(by delta: Int) {
        let ordered = Page.sidebarLayout.flatMap(\.pages)
        guard !ordered.isEmpty else { return }
        let currentIdx = currentPage.flatMap { ordered.firstIndex(of: $0) } ?? 0
        let nextIdx = (currentIdx + delta + ordered.count) % ordered.count
        openPage(ordered[nextIdx])
    }

    @objc private func zoomMainWindow() {
        window?.zoom(nil)
    }

    @objc private func resetWindowSize() {
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            return
        }
        let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(1040, screenFrame.width - 36)
        let height = min(740, screenFrame.height - 48)
        let origin = NSPoint(
            x: screenFrame.midX - width / 2,
            y: screenFrame.midY - height / 2
        )
        window.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc private func runFromMenu() {
        guard let command = runCommand, runButton?.isEnabled == true else { return }
        run(command.tool, command.arguments)
    }

    @objc private func toggleSidebar() {
        isSidebarHidden.toggle()
        let targetWidth: CGFloat = isSidebarHidden ? 0 : 192
        sidebarRail?.isHidden = isSidebarHidden
        if let runBarView {
            var insets = runBarView.edgeInsets
            insets.left = isSidebarHidden ? 76 : UI.pageMargin
            runBarView.edgeInsets = insets
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            sidebarWidthConstraint?.constant = targetWidth
            window?.contentView?.layoutSubtreeIfNeeded()
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                sidebarWidthConstraint?.animator().constant = targetWidth
            }
        }
    }

    @objc private func closeMainWindow() { window?.performClose(nil) }

    @objc private func showSettings() {
        openPage(.settings)
    }

    @objc private func openPageFromMenu(_ item: NSMenuItem) {
        guard let page = Page(rawValue: item.tag) else { return }
        openPage(page)
    }

    private func openPage(_ page: Page) {
        if window?.isKeyWindow != true { showWindow() }
        selectPage(page)
        window?.makeFirstResponder(sidebar)
    }

    private var canFindInLogs: Bool {
        tabs.selectedTabViewItem?.identifier as? Int == Page.logs.rawValue
    }

    @objc private func findInLogs() {
        guard canFindInLogs else { return }
        logController.showFindBar()
    }

    @objc private func focusLogFilterFromMenu() {
        guard canFindInLogs else { return }
        logController.focusFilterField()
    }

    @objc private func insertLogMarkerFromMenu() {
        guard canFindInLogs else { return }
        logController.insertMarker()
    }

    @objc private func toggleLogPauseFromMenu() {
        guard canFindInLogs else { return }
        logController.togglePause()
    }

    // MARK: - 主窗口与侧栏

    @objc private func showWindow() {
        let shouldRefresh = window?.isVisible != true
        if window == nil { buildWindow() }
        updateLoginControls()
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        if currentPage == .health { healthController.refreshUI() }
        if shouldRefresh && !CommandLine.arguments.contains("--check") && !CommandLine.arguments.contains("--snapshot") {
            performDeviceRefresh(showToast: false)
        }
    }

    private func buildWindow() {
        let height = min(740, (NSScreen.main?.visibleFrame.height ?? 800) - 48)
        let width = min(1040, (NSScreen.main?.visibleFrame.width ?? 1140) - 36)
        let panel = ToolboxWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        panel.title = L("开发工具箱", "Developer Toolbox")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior.insert(.fullScreenPrimary)
        panel.contentMinSize = NSSize(width: 880, height: 480)
        panel.topBarHeightProvider = { [weak self] in max(64, self?.runBarView?.frame.height ?? 64) }
        panel.delegate = self
        window = panel
        runDevicePicker.prefersCompactMenu = width < 980

        tabs.tabViewType = .noTabsNoBorder
        tabs.drawsBackground = false
        for page in Page.allCases {
            let item = NSTabViewItem(identifier: page.rawValue)
            item.view = makePageView(page)
            tabs.addTabViewItem(item)
        }

        sidebar.dataSource = self
        sidebar.delegate = self
        sidebar.headerView = nil
        sidebar.style = .inset
        sidebar.floatsGroupRows = false
        sidebar.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        sidebar.allowsEmptySelection = false
        sidebar.backgroundColor = .clear
        sidebar.motionStyle = SidebarMotionPreferences.style
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("page"))
        column.width = 170
        column.resizingMask = .autoresizingMask
        sidebar.addTableColumn(column)
        sidebar.setAccessibilityLabel("工具导航")
        sidebar.setAccessibilityIdentifier("tool-navigation")
        sidebar.reloadData()

        let sidebarScroll = NSScrollView()
        sidebarScroll.documentView = sidebar
        sidebarScroll.drawsBackground = false
        sidebarScroll.hasVerticalScroller = true
        sidebarScroll.autohidesScrollers = true
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false

        let brandBadge = IconBadge(symbol: "wrench.and.screwdriver.fill", tint: UI.workbenchAccent, size: 26, solid: true) { [weak self] in
            self?.performDeviceRefresh(showToast: true)
        }
        brandIcon = brandBadge
        let brand = UI.hstack([
            brandBadge,
            UI.label(L("开发工具箱", "Developer Toolbox"), size: 14, weight: .semibold),
        ], spacing: 8)
        brand.translatesAutoresizingMaskIntoConstraints = false

        let rail = NSView()
        rail.addSubview(brand)
        rail.addSubview(sidebarScroll)

        let body = makeContentBody()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let root = NSView(frame: panel.contentLayoutRect)
        panel.contentView = root
        frostedBackground.material = .sidebar
        frostedBackground.blendingMode = .behindWindow
        frostedBackground.state = .followsWindowActiveState
        frostedBackground.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(frostedBackground)

        contentBackground.material = .windowBackground
        contentBackground.blendingMode = .behindWindow
        contentBackground.state = .followsWindowActiveState
        contentBackground.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentBackground)

        backgroundTint.boxType = .custom
        backgroundTint.borderWidth = 0
        backgroundTint.fillColor = .windowBackgroundColor
        backgroundTint.frame = root.bounds
        backgroundTint.autoresizingMask = [.width, .height]
        root.addSubview(backgroundTint)

        for columnView in [rail, body] {
            columnView.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(columnView)
        }
        sidebarRail = rail
        let railWidth = rail.widthAnchor.constraint(equalToConstant: 192)
        sidebarWidthConstraint = railWidth
        ToastCenter.shared.attach(to: root)
        NSLayoutConstraint.activate([
            frostedBackground.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            frostedBackground.topAnchor.constraint(equalTo: root.topAnchor),
            frostedBackground.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            frostedBackground.trailingAnchor.constraint(equalTo: body.leadingAnchor),

            contentBackground.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            contentBackground.topAnchor.constraint(equalTo: root.topAnchor),
            contentBackground.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            contentBackground.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            rail.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            rail.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            rail.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            railWidth,
            body.leadingAnchor.constraint(equalTo: rail.trailingAnchor, constant: 4),
            body.topAnchor.constraint(equalTo: root.topAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            brand.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 16),
            brand.trailingAnchor.constraint(lessThanOrEqualTo: rail.trailingAnchor, constant: -12),
            brand.topAnchor.constraint(equalTo: rail.topAnchor, constant: 34),

            sidebarScroll.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 6),
            sidebarScroll.trailingAnchor.constraint(equalTo: rail.trailingAnchor, constant: -6),
            sidebarScroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 10),
            sidebarScroll.bottomAnchor.constraint(equalTo: rail.bottomAnchor, constant: -8),
        ])

        selectPage(.build)
        panel.center()
        if !CommandLine.arguments.contains("--check") && !CommandLine.arguments.contains("--snapshot") {
            panel.setFrameUsingName("DeveloperToolboxMain")
            panel.setFrameAutosaveName("DeveloperToolboxMain")
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard let panel = notification.object as? NSWindow, panel === window else { return }
        runDevicePicker.prefersCompactMenu = panel.frame.width < 980
    }

    private func makeContentBody() -> NSView {
        tabs.setContentHuggingPriority(.init(1), for: .vertical)
        let container = UI.vstack([], spacing: 0)
        container.addFullWidth(makeRunBar())
        container.addFullWidth(tabs)
        container.addFullWidth(runner.container)
        return container
    }

    private func makeRunBar() -> NSStackView {
        runDevicePicker.onChange = { [weak self] _ in self?.updateRunButton() }
        runBuildPicker.selectedSegment = 0
        runBuildPicker.selectedSegmentBezelColor = UI.workbenchAccent
        runStatus.isSelectable = false
        runBuildPicker.setAccessibilityLabel("运行包型")
        runBuildPicker.setAccessibilityIdentifier("run-build-configuration")

        let refresh = ActionButton(L("刷新设备", "Refresh devices"), symbol: "arrow.clockwise", style: .icon) { [weak self] in
            self?.refreshDevices()
        }
        refresh.setAccessibilityIdentifier("run-refresh-devices")
        refreshButton = refresh

        let wireless = ActionButton(L("无线设备", "Wireless Devices"), symbol: "wifi", style: .icon) { [weak self] in
            self?.openPage(.wireless)
        }
        wireless.setAccessibilityIdentifier("run-wireless-devices")

        let screenshot = ActionButton(L("截取当前设备屏幕", "Capture Device Screen"), symbol: "camera.viewfinder", style: .icon) { [weak self] in
            self?.captureCurrentDeviceScreenshot()
        }
        screenshot.setAccessibilityIdentifier("run-capture-screenshot")
        screenshot.menu = makeScreenshotContextMenu()
        screenshot.isEnabled = false
        screenshotButton = screenshot

        let run = ActionButton(L("安装并启动", "Install & Launch"), symbol: "play.fill", style: .prominent) { [weak self] in
            guard let self, let command = self.runCommand else { return }
            self.run(command.tool, command.arguments)
        }
        run.setAccessibilityIdentifier("run-on-device")
        run.toolTip = L("打包、安装并启动到所选设备", "Build, install, and launch on the selected device")
        runButton = run
        updateRunButton()

        let heading = UI.vstack([
            UI.label(L("运行到设备", "Run on Device"), size: 13, weight: .semibold),
            runStatus,
        ], spacing: 2)
        let bar = UI.hstack([
            heading,
            runDevicePicker,
            refresh,
            wireless,
            screenshot,
            UI.spacer(),
            runBuildPicker,
            run,
        ], spacing: 8)
        bar.setCustomSpacing(16, after: heading)
        bar.setCustomSpacing(4, after: runDevicePicker)
        bar.setCustomSpacing(4, after: refresh)
        bar.setCustomSpacing(4, after: wireless)
        bar.edgeInsets = NSEdgeInsets(top: 16, left: UI.pageMargin, bottom: 16, right: UI.pageMargin)
        runBarView = bar
        return bar
    }

    private func makeScreenshotContextMenu() -> NSMenu {
        let menu = NSMenu()
        let captureItem = menu.addItem(
            withTitle: L("截取当前设备屏幕", "Capture Device Screen"),
            action: #selector(quickScreenshotFromMenu),
            keyEquivalent: ""
        )
        captureItem.target = self
        let saveItem = menu.addItem(
            withTitle: L("保存上次截图到桌面", "Save Last Screenshot to Desktop"),
            action: #selector(saveLastScreenshotFromMenu),
            keyEquivalent: ""
        )
        saveItem.target = self
        return menu
    }

    // MARK: - 侧栏数据源与代理

    func numberOfRows(in tableView: NSTableView) -> Int { sidebarRows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SidebarRowView()
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .section = sidebarRows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .page = sidebarRows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .section = sidebarRows[row] { return 24 }
        return 36
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch sidebarRows[row] {
        case .section(let title):
            let cell = NSTableCellView()
            let label = UI.label(Page.localizedSection(title), size: 11, weight: .semibold, color: .secondaryLabelColor)
            cell.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -3),
            ])
            return cell
        case .page(let page):
            let cell = SidebarPageCellView(symbol: page.symbol, title: page.localizedTitle)
            cell.applySelection(isSelected: tableView.selectedRow == row, style: sidebar.motionStyle, animated: false)
            return cell
        }
    }

    private var currentPage: Page? {
        guard let id = tabs.selectedTabViewItem?.identifier as? Int else { return nil }
        return Page(rawValue: id)
    }

    private func updateRunnerVisibility() {
        guard let page = currentPage else { return }
        runner.setOutputTitle(isBuild: page == .build)
        runner.isHidden = page == .logs || (!runner.isRunning && (page == .settings || page == .wireless || page == .health))
    }

    private func refreshSidebarCellsSelection(animated: Bool) {
        let selected = sidebar.selectedRow
        let style = sidebar.motionStyle
        for r in 0..<sidebarRows.count {
            guard let cell = sidebar.view(atColumn: 0, row: r, makeIfNecessary: false) as? SidebarPageCellView else { continue }
            cell.applySelection(isSelected: r == selected, style: style, animated: animated && r == selected)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebar.selectedRow
        guard row >= 0, row < sidebarRows.count, case .page(let page) = sidebarRows[row] else { return }
        let previousRow = lastSelectedSidebarRow
        let changedPage = currentPage != page
        let direction: Int = (previousRow >= 0 && previousRow != row) ? (row > previousRow ? 1 : -1) : 0
        lastSelectedSidebarRow = row

        sidebar.moveSelectionPill(toRow: row, animated: changedPage && previousRow >= 0)
        refreshSidebarCellsSelection(animated: changedPage && previousRow >= 0)

        tabs.selectTabViewItem(at: page.rawValue)
        updateRunnerVisibility()
        if changedPage {
            UI.revealPage(tabs, direction: SidebarMotionPreferences.directionalTransition ? direction : 0)
        }
        if page == .settings {
            updateLoginControls()
            syncMenuBarSettingsUI()
            syncHealthSettingsUI()
        }
        if page == .health { healthController.refreshUI() }
        if page == .cleanup && changedPage && !runner.isRunning && !CommandLine.arguments.contains("--check") && !CommandLine.arguments.contains("--snapshot") {
            rebuildPage(.cleanup)
        }
        if page == .wireless && !CommandLine.arguments.contains("--check") && !CommandLine.arguments.contains("--snapshot") {
            wirelessController.scanWirelessDevices()
        }
    }

    private func selectPage(_ page: Page) {
        guard let row = sidebarRows.firstIndex(where: {
            if case .page(let candidate) = $0 { return candidate == page }
            return false
        }) else { return }
        sidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        sidebar.scrollRowToVisible(row)
    }

    // MARK: - 页面构建

    private func makePageView(_ page: Page) -> NSView {
        if page == .logs { return logController.view }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let document = FlippedView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false

        let stack = UI.vstack([], spacing: UI.sectionGap)
        document.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: UI.pageMargin),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -UI.pageMargin),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
        ])

        let titleBlock = UI.vstack([
            UI.label(page.localizedTitle, size: UI.titleSize, weight: .semibold),
            UI.note(page.localizedSubtitle),
        ], spacing: 4)
        let header: NSView
        if page == .build {
            let historyBtn = ActionButton(L("近 7 天耗时", "7-Day Metrics"), symbol: "clock.arrow.circlepath") { [weak self] in
                self?.showBuildHistorySummary()
            }
            let copyTuningBtn = ActionButton(L("复制调优报告", "Copy AI Report"), symbol: "doc.on.doc") { [weak self] in
                self?.copyBuildHistoryForAI()
            }
            copyTuningBtn.toolTip = L("一键复制近 7 天构建耗时与阶段拆解报告（Markdown），可直接粘贴给 AI 调优", "Copy 7-day build metrics & phase breakdown Markdown report for AI tuning")
            let addBtn = ActionButton(L("添加项目…", "Add Project…"), symbol: "folder.badge.plus") { [weak self] in
                self?.pickAndAddProject()
            }
            header = UI.hstack([titleBlock, UI.spacer(), historyBtn, copyTuningBtn, addBtn], spacing: 8)
        } else if page == .wireless {
            header = UI.hstack([titleBlock, UI.spacer(), wirelessController.makeHeaderControls()], spacing: 12)
        } else if page == .health {
            header = UI.hstack([titleBlock, UI.spacer(), healthController.makeHeaderControls()], spacing: 12)
        } else {
            header = titleBlock
        }
        stack.addFullWidth(header)

        switch page {
        case .build:
            let platforms = Card(spacing: 8, insets: NSEdgeInsets(top: 10, left: UI.cardInset, bottom: 10, right: UI.cardInset))
            platforms.addFullWidth(makeBuildRow(.android))
            if ModuleVisibility.showHarmony {
                platforms.addFullWidth(UI.separator())
                platforms.addFullWidth(makeBuildRow(.harmony))
            }
            stack.addFullWidth(platforms)
        case .wireless:
            stack.addFullWidth(wirelessController.makeContentView())
        case .health:
            stack.addFullWidth(healthController.makeContentView())
        case .cleanup:
            stack.addFullWidth(makeDailySafeCleanupCard())
            stack.addFullWidth(makeAISpaceCleanupCard())
            stack.addFullWidth(makeCleanupCard())
            stack.addFullWidth(makeColdBuildCacheCard())
        case .upload:
            stack.addFullWidth(makeUploadCard())
        case .settings:
            stack.addFullWidth(makeSettingsLoginCard())
            stack.addFullWidth(makeSettingsMenuBarCard())
            stack.addFullWidth(makeSettingsHealthCard())
            stack.addFullWidth(makeSettingsPreferencesCard())
            stack.addFullWidth(makeSettingsInfoCard())
        case .logs:
            break
        }
        if page != .settings && page != .health {
            let compactHeight = scroll.heightAnchor.constraint(equalTo: document.heightAnchor)
            compactHeight.priority = .init(490)
            compactHeight.isActive = true
        }
        return scroll
    }

    private func makeBuildRow(_ tool: Tool) -> NSStackView {
        let identity = UI.vstack([UI.label(tool.title, size: 14, weight: .semibold)], spacing: 2)
        let row = UI.hstack([IconBadge(symbol: tool.symbol, tint: UI.workbenchAccent, size: 28), identity, UI.spacer()], spacing: 8)
        let debug = ActionButton(L("打包 Debug", "Build Debug"), symbol: "hammer") { [weak self] in self?.run(tool, ["1"]) }
        let release = ActionButton(L("打包 Release", "Build Release"), symbol: "shippingbox") { [weak self] in
            self?.run(tool, ["--release", "1"])
        }
        let platform: ProjectProfile.Platform = tool == .android ? .android : .harmony
        let profiles = ProjectStore.profiles(for: platform)
        if profiles.count > 1 {
            let switcher = NSPopUpButton(frame: .zero, pullsDown: false)
            switcher.controlSize = .small
            switcher.bezelColor = UI.workbenchAccent
            switcher.target = self
            switcher.action = #selector(switchProject(_:))
            for profile in profiles {
                let item = NSMenuItem(title: "\(profile.name) — \(profile.path)", action: nil, keyEquivalent: "")
                item.representedObject = profile
                switcher.menu?.addItem(item)
            }
            if let selected = ProjectStore.selectedProfile(for: platform),
               let idx = profiles.firstIndex(where: { $0.path == selected.path }) {
                switcher.selectItem(at: idx)
            }
            identity.addArrangedSubview(switcher)
        } else if let project = tool.project {
            let pathLabel = UI.label(project, size: 11, color: .secondaryLabelColor)
            pathLabel.lineBreakMode = .byTruncatingMiddle
            pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            pathLabel.toolTip = project
            identity.addArrangedSubview(pathLabel)
        }
        debug.contentTintColor = UI.workbenchAccent
        row.addArrangedSubview(debug)
        row.addArrangedSubview(release)

        let folders: [(String, String, Bool)]
        if tool == .android {
            folders = [
                ("打开 Mapping", "AndroidMappingDirectory", false),
                ("打开 Debug", "AndroidDebugMetadata", true),
                ("打开 Release", "AndroidReleaseMetadata", true),
                ("打开渠道包", "AndroidChannelDirectory", false),
            ]
        } else {
            folders = [
                ("打开 Debug", "HarmonyDebugHap", true),
                ("打开 Release", "HarmonyReleaseApp", true),
            ]
        }
        if let project = tool.project {
            let root = URL(fileURLWithPath: (project as NSString).expandingTildeInPath, isDirectory: true)
            let outputMenu = NSPopUpButton(frame: .zero, pullsDown: true)
            outputMenu.bezelColor = UI.workbenchAccent
            outputMenu.setAccessibilityLabel("\(tool.title) 打包产物")
            outputMenu.addItem(withTitle: L("打开产物目录", "Outputs"))
            for (title, key, isFile) in folders {
                let targetURL: URL
                if let path = ToolboxConfig.value(key) {
                    let url = root.appendingPathComponent(path)
                    targetURL = isFile ? url.deletingLastPathComponent() : url
                } else if key == "HarmonyReleaseApp" {
                    let product = ToolboxConfig.value("HarmonyReleaseProduct") ?? "default"
                    targetURL = root.appendingPathComponent("build/outputs/\(product)")
                } else {
                    continue
                }
                let item = NSMenuItem(title: title, action: #selector(openBuildFolder(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = targetURL
                outputMenu.menu?.addItem(item)
            }
            if tool == .android, ToolboxConfig.value("AndroidChannelTask") != nil {
                let rebuild = NSMenuItem(title: "重打渠道包", action: #selector(rebuildChannel), keyEquivalent: "")
                rebuild.target = self
                outputMenu.menu?.addItem(rebuild)
            }
            if outputMenu.numberOfItems > 1 {
                row.addArrangedSubview(outputMenu)
            }
        }
        return row
    }

    @objc private func rebuildChannel() { run(.android, ["--rebuild-channel"]) }

    private func showBuildHistorySummary() {
        if !runner.isRunning { activeBuildContext = nil }
        runner.runNativeTask(
            name: L("近 7 天打包耗时", "7-Day Build Metrics"),
            commandLine: "build-history --days 7",
            needsConfirmation: false
        ) { ctx in
            ctx.emit(BuildHistoryStore.formatSummary())
            return 0
        }
    }

    private func copyBuildHistoryForAI() {
        let report = BuildHistoryStore.formatAITuningReport()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report, forType: .string)
        ToastCenter.shared.show(
            L("已复制近 7 天调优报告", "7-day tuning report copied"),
            detail: L("可直接粘贴给 AI 分析构建瓶颈", "Paste directly into AI chat for build tuning"),
            style: .success
        )
    }

    @objc private func openBuildFolder(_ item: NSMenuItem) {
        guard let folder = item.representedObject as? URL else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            showAlert("打包目录尚未生成", folder.path)
            return
        }
        if !NSWorkspace.shared.open(folder) {
            showAlert("无法打开打包目录", folder.path)
        }
    }


    private func makeDailySafeCleanupCard() -> Card {
        let card = Card(spacing: 9)
        let safeItems = CleanupEngine.availableDailySafeItems()
        let heading = UI.cardHeader(
            symbol: "checkmark.shield.fill",
            title: L("日常安全清理（零构建影响）", "Daily Safe Cleanup (Zero Build Impact)"),
            detail: L("已自动检测本机存在的零构建影响项（未安装或已清空的工具自动隐藏）。", "Auto-detects installed zero-build-impact caches on this Mac; absent or empty items stay hidden.")
        )
        let refreshBtn = ActionButton(L("重新检测", "Rescan"), symbol: "arrow.clockwise", style: .icon) { [weak self] in
            self?.rebuildPage(.cleanup)
        }
        refreshBtn.toolTip = L("重新检测本机可清理项", "Rescan available safe cleanup items")
        let historyBtn = ActionButton(L("盘点历史产物", "Scan History"), symbol: "archivebox") { [weak self] in
            self?.run(.cleanup, ["--history"])
        }
        let previewAll = ActionButton(L("一键预览安全项", "Preview All Safe"), symbol: "eye", style: .prominent) { [weak self] in
            self?.run(.cleanup, ["--preview", "--cache", "all"], name: L("预览日常安全清理", "Daily Safe Cleanup Preview"))
        }
        previewAll.isEnabled = !safeItems.isEmpty
        card.addFullWidth(UI.hstack([heading, UI.spacer(), refreshBtn, historyBtn, previewAll], spacing: 8))

        if safeItems.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.note(L("当前本机未检测到待清理的日常安全缓存项，点击右上角刷新可重新检测。", "No daily safe caches detected on this Mac. Click Rescan to check again.")))
        } else {
            for item in safeItems {
                card.addFullWidth(UI.separator())
                let buttons = cleanupActions(tool: item.tool, name: item.actionName) { item.arguments }
                card.addFullWidth(UI.hstack([
                    UI.vstack([
                        UI.label(item.title, size: 13, weight: .medium),
                        UI.note(item.note, size: 11),
                    ], spacing: 2),
                    UI.spacer(),
                    buttons,
                ]))
            }
        }
        return card
    }

    private func makeAISpaceCleanupCard() -> Card {
        let card = Card(spacing: 9)
        card.addFullWidth(UI.cardHeader(
            symbol: "sparkles",
            title: L("AI 空间专项清理（独立隔离 · 移入废纸篓）", "AI Workspace Cleanup (Isolated · Move to Trash)"),
            detail: L("覆盖 AI CLI 历史会话、Agent Git Worktree、本地大模型台账与 Skills 体检；绝不触碰凭据、配置与云盘目录。", "Covers AI CLI session logs, agent git worktrees, local LLM model ledgers, and skills health checks; never touches credentials, configs, or cloud sync folders.")
        ))

        // 1. AI 历史会话清理（24h 活跃保护）
        card.addFullWidth(UI.separator())
        let sessionPicker = MagneticSegmentedControl(labels: [L("超过 7 天", "> 7 Days"), L("超过 30 天", "> 30 Days"), L("超过 90 天", "> 90 Days")], selected: 1)
        sessionPicker.selectedSegmentBezelColor = UI.workbenchAccent
        sessionPicker.setAccessibilityLabel(L("AI 会话保留阈值", "AI Session Retention"))
        let sessionActions = cleanupActions(tool: .cleanup, name: L("清理 AI 历史会话", "Clean AI Session History")) {
            ["--ai", "sessions", "--days", String([7, 30, 90][max(0, min(sessionPicker.selectedSegment, 2))])]
        }
        card.addFullWidth(UI.vstack([
            UI.label(L("AI 历史会话（Claude Code / Codex / OpenCode）", "AI Session History (Claude Code / Codex / OpenCode)"), size: 13, weight: .medium),
            UI.note(L("强制保护 24 小时内活跃会话，仅移入废纸篓；不碰配置、Memory 与 Skills", "Hard 24h active protection; moves to Trash only; keeps settings, memory & skills"), size: 11),
        ], spacing: 2))
        card.addFullWidth(UI.hstack([UI.note(L("保留阈值", "Retention")), sessionPicker, UI.spacer(), sessionActions], spacing: 8))

        // 2. Agent Git Worktree 清理
        card.addFullWidth(UI.separator())
        let worktreeActions = cleanupActions(tool: .cleanup, name: L("清理 Agent Worktree", "Clean Agent Worktrees")) {
            ["--ai", "worktrees"]
        }
        card.addFullWidth(UI.hstack([
            UI.vstack([
                UI.label(L("Agent Git Worktree", "Agent Git Worktrees"), size: 13, weight: .medium),
                UI.note(L("自动锁定在用、含未提交改动、子模块或异常状态的 Worktree；分支留在主仓库", "Locks active, dirty, submodule, or mid-rebase worktrees; keeps branches in main repo"), size: 11),
            ], spacing: 2),
            UI.spacer(),
            worktreeActions,
        ], spacing: 8))

        // 3. 本地大模型台账 & Ollama 孤儿 Blob 回收
        card.addFullWidth(UI.separator())
        let modelActions = cleanupActions(tool: .cleanup, name: L("本地大模型台账与 Ollama 孤儿回收", "Local LLM Ledger & Ollama Orphan Blobs")) {
            ["--ai", "models"]
        }
        card.addFullWidth(UI.hstack([
            UI.vstack([
                UI.label(L("本地大模型台账（Ollama / HF / LM Studio / ComfyUI）", "Local LLM Ledger (Ollama / HF / LM Studio / ComfyUI)"), size: 13, weight: .medium),
                UI.note(L("默认只读盘点模型占用；「开始清理」仅按引用计数回收零引用 Ollama 孤儿 Blob", "Read-only model inventory; Clean only reclaims zero-reference Ollama orphan blobs"), size: 11),
            ], spacing: 2),
            UI.spacer(),
            modelActions,
        ], spacing: 8))

        // 4. AI Skills 目录只读体检
        card.addFullWidth(UI.separator())
        let skillsAuditBtn = ActionButton(L("只读体检", "Audit Only"), symbol: "stethoscope") { [weak self] in
            self?.run(.cleanup, ["--ai", "skills"], name: L("AI Skills 目录体检", "AI Skills Health Check"))
        }
        card.addFullWidth(UI.hstack([
            UI.vstack([
                UI.label(L("AI Skills 目录体检", "AI Skills Directory Audit"), size: 13, weight: .medium),
                UI.note(L("汇总 ~/.agents、Claude、Codex、Gemini、OpenCode、Cursor 技能，标出失效软链与分叉副本", "Audits ~/.agents, Claude, Codex, Gemini, OpenCode & Cursor skills for broken links & diverged copies"), size: 11),
            ], spacing: 2),
            UI.spacer(),
            skillsAuditBtn,
        ], spacing: 8))

        return card
    }

    private func makeCleanupCard() -> Card {
        let card = Card()
        let picker = MagneticSegmentedControl(labels: [L("全部（冷构建）", "All (Cold)"), L("超过 7 天", "> 7 Days"), L("超过 21 天", "> 21 Days")], selected: 2)
        picker.selectedSegmentBezelColor = UI.workbenchAccent
        picker.setAccessibilityLabel("清理时间范围")
        card.addFullWidth(UI.cardHeader(
            symbol: "trash",
            title: L("过期项目构建中间态", "Stale Build Intermediates"),
            detail: L("默认只清理超过 21 天未修改的不活跃模块中间态，保护当前活跃项目的增量编译与 KSP 缓存。", "Defaults to > 21 days so active incremental compilation and KSP caches stay warm.")
        ))
        let actions = cleanupActions(tool: .cleanup, name: nil) {
            ["--days", String([0, 7, 21][max(0, min(picker.selectedSegment, 2))])]
        }
        card.addFullWidth(UI.hstack([UI.note(L("保留阈值", "Retention")), picker, UI.spacer(), actions]))
        return card
    }

    private func makeColdBuildCacheCard() -> Card {
        let card = Card(spacing: 9)
        card.addFullWidth(UI.cardHeader(
            symbol: "exclamationmark.triangle.fill",
            title: L("冷构建级缓存（磁盘告急时单独处理）", "Cold-Build Caches (Low Disk Only)"),
            detail: L("以下缓存已从日常清理中隔离；清理后不影响源码与安装包，但下次编译会明显变慢。", "Isolated from daily cleanup; safe for source code, but the next build will be a cold build.")
        ))
        let coldItems: [(scope: String, title: String, note: String, isGradle: Bool)] = [
            ("android-config", L("Android 配置缓存", "Android Configuration Cache"), L(".gradle/configuration-cache，清理后下次重新配置任务", ".gradle/configuration-cache; triggers full config on next build"), false),
            ("harmony", L("鸿蒙项目构建缓存", "HarmonyOS Project Caches"), L(".hvigor/cache 与 project_caches（保留工具链），下次冷构建", ".hvigor/cache & project_caches; triggers cold build"), false),
            ("gradle", L("Gradle 全局构建缓存", "Gradle Global Build Cache"), L("~/.gradle/caches/build-cache-1（不影响已下载依赖库）", "~/.gradle/caches/build-cache-1 (keeps downloaded jars/poms)"), true),
        ]
        for item in coldItems {
            if item.scope == "harmony", !ModuleVisibility.showHarmony { continue }
            card.addFullWidth(UI.separator())
            let buttons = cleanupActions(tool: item.isGradle ? .gradleCleanup : .cleanup, name: L("清理" + item.title, "Clean " + item.title)) {
                item.isGradle ? [] : ["--cache", item.scope]
            }
            card.addFullWidth(UI.hstack([
                UI.vstack([
                    UI.label(item.title, size: 13, weight: .medium),
                    UI.note(item.note, size: 11),
                ], spacing: 2),
                UI.spacer(),
                buttons,
            ]))
        }
        card.addFullWidth(UI.note(L("所有「开始清理」均需在下方输出框核对目录并向右滑动确认，才会移至废纸篓。", "All Clean actions require reviewing paths below and sliding to confirm moving to Trash.")))
        return card
    }

    private func cleanupActions(tool: Tool, name: String?, arguments: @escaping () -> [String]) -> NSStackView {
        let preview = ActionButton(L("仅预览", "Preview"), symbol: "eye") { [weak self] in
            self?.run(tool, ["--preview"] + arguments(), name: name)
        }
        let clean = ActionButton(L("开始清理", "Clean"), symbol: "trash", style: .destructive) { [weak self] in
            self?.run(tool, ["--confirm-stdin"] + arguments(), name: name)
        }
        return UI.hstack([preview, clean], spacing: 10)
    }

    private func makeUploadCard() -> Card {
        let card = Card()

        let version = NSTextField()
        version.placeholderString = "例如 3.30.41"
        version.setAccessibilityLabel("版本号")
        version.widthAnchor.constraint(equalToConstant: 170).isActive = true

        let versionLabel = UI.note("版本号")
        let mappingLabel = UI.note("符号表")
        let versionRow = UI.hstack([
            versionLabel,
            version,
        ], spacing: 8)
        card.addFullWidth(versionRow)

        let mapping = UI.label("默认 mapping（Release 输出目录）", size: 12, color: .secondaryLabelColor)
        mapping.lineBreakMode = .byTruncatingMiddle
        mapping.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var mappingURL: URL?

        let pickerButton = ActionButton("选择文件或文件夹…", symbol: "folder") { [weak self] in
            guard let window = self?.window else { return }
            let picker = NSOpenPanel()
            picker.canChooseDirectories = true
            picker.canChooseFiles = true
            picker.prompt = "选择"
            picker.beginSheetModal(for: window) { response in
                guard response == .OK, let url = picker.url else { return }
                mappingURL = url
                mapping.stringValue = url.lastPathComponent
                mapping.textColor = .labelColor
                mapping.toolTip = url.path
            }
        }
        let resetButton = ActionButton("使用默认") {
            mappingURL = nil
            mapping.stringValue = "默认 mapping（Release 输出目录）"
            mapping.textColor = .secondaryLabelColor
            mapping.toolTip = nil
        }
        card.addFullWidth(UI.hstack([mappingLabel, mapping, UI.spacer(), pickerButton, resetButton], spacing: 8))
        mappingLabel.widthAnchor.constraint(equalTo: versionLabel.widthAnchor).isActive = true
        card.addFullWidth(UI.separator())

        let upload = ActionButton("上传到 Bugly", symbol: "arrow.up.circle.fill", style: .prominent) { [weak self] in
            let value = version.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                self?.window?.makeFirstResponder(version)
                self?.showAlert("请输入版本号", "版本号不能为空。")
                return
            }
            let arguments = [value] + (mappingURL.map { [$0.path] } ?? [])
            self?.run(.uploadSymbol, arguments)
        }
        card.addFullWidth(UI.hstack([UI.spacer(), upload]))
        return card
    }

    private func makeSettingsLoginCard() -> Card {
        let card = Card()
        card.addFullWidth(UI.cardHeader(symbol: "power",
                                        title: "启动项", detail: "登录 macOS 时自动在菜单栏启动开发工具箱。"))
        let login = LiquidToggle(title: "登录时启动") { [weak self] _ in
            self?.toggleLogin()
        }
        login.bezelColor = UI.workbenchAccent
        loginButton = login
        let status = UI.note("")
        loginStatusLabel = status
        card.addFullWidth(UI.hstack([login, UI.spacer(), status], spacing: 10))
        return card
    }

    private func makeSettingsMenuBarCard() -> Card {
        let card = Card(spacing: 12)
        card.addFullWidth(UI.cardHeader(
            symbol: "menubar.rectangle",
            title: L("菜单栏", "Menu Bar"),
            detail: L("自定义顶部菜单栏图标样式、点击行为与实时状态显示，更改立即生效。", "Customize the menu bar icon, click action, and live status display in real time.")
        ))

        let preview = MenuBarPreviewStrip()
        menuBarPreviewStrip = preview
        card.addFullWidth(preview)

        let showMainToggle = LiquidToggle(
            title: L("在菜单栏显示工具箱图标", "Show Developer Toolbox icon in menu bar"),
            isOn: MenuBarPreferences.showMainItem,
            trailingSwitch: true
        ) { [weak self] isOn in
            guard let self, !self.isSyncingMenuBarControls else { return }
            MenuBarPreferences.showMainItem = isOn
            self.updateStatusBarAppearance()
            self.syncMenuBarSettingsUI()
            ToastCenter.shared.show(
                isOn ? L("已显示菜单栏图标", "Menu bar icon shown") : L("已隐藏菜单栏图标", "Menu bar icon hidden"),
                detail: isOn ? nil : L("仍可通过程序坞或 ⌘Tab 呼出主窗口", "You can still reopen the window from the Dock or ⌘Tab"),
                style: .info
            )
        }
        showMainToggle.bezelColor = UI.workbenchAccent
        menuBarShowMainToggle = showMainToggle
        card.addFullWidth(showMainToggle)

        let iconPicker = MenuBarIconPickerView(selected: MenuBarPreferences.iconStyle) { [weak self] style in
            guard let self, !self.isSyncingMenuBarControls else { return }
            MenuBarPreferences.iconStyle = style
            self.updateStatusBarAppearance()
            self.syncMenuBarSettingsUI()
        }
        menuBarIconPicker = iconPicker
        card.addFullWidth(settingsRow(L("图标样式", "Icon style"), control: iconPicker))

        let clickPicker = MagneticSegmentedControl(
            labels: MenuBarClickAction.allCases.map(\.localizedTitle),
            selected: MenuBarClickAction.allCases.firstIndex(of: MenuBarPreferences.clickAction) ?? 0
        ) { [weak self] index in
            guard let self, !self.isSyncingMenuBarControls, MenuBarClickAction.allCases.indices.contains(index) else { return }
            MenuBarPreferences.clickAction = MenuBarClickAction.allCases[index]
            self.syncMenuBarSettingsUI()
        }
        clickPicker.selectedSegmentBezelColor = UI.workbenchAccent
        menuBarClickActionPicker = clickPicker
        card.addFullWidth(settingsRow(L("左键点击行为", "Left-click action"), control: clickPicker))

        let clickHint = UI.note(MenuBarPreferences.clickAction.localizedHint, size: 11.5)
        menuBarClickHintLabel = clickHint
        card.addFullWidth(clickHint)

        let badgePicker = MagneticSegmentedControl(
            labels: MenuBarStatusBadge.allCases.map(\.localizedTitle),
            selected: MenuBarStatusBadge.allCases.firstIndex(of: MenuBarPreferences.statusBadge) ?? 0
        ) { [weak self] index in
            guard let self, !self.isSyncingMenuBarControls, MenuBarStatusBadge.allCases.indices.contains(index) else { return }
            MenuBarPreferences.statusBadge = MenuBarStatusBadge.allCases[index]
            self.updateStatusBarAppearance()
            self.syncMenuBarSettingsUI()
        }
        badgePicker.selectedSegmentBezelColor = UI.workbenchAccent
        menuBarStatusBadgePicker = badgePicker
        card.addFullWidth(settingsRow(L("图标旁状态显示", "Status beside icon"), control: badgePicker))

        card.addFullWidth(UI.separator())

        let healthMenuToggle = LiquidToggle(
            title: L("在菜单栏显示健康助手倒计时", "Show Wellness countdown in menu bar"),
            isOn: healthController.settings.showMenuBarItem,
            trailingSwitch: true
        ) { [weak self] isOn in
            guard let self, !self.isSyncingMenuBarControls else { return }
            self.healthController.updateSettings { $0.showMenuBarItem = isOn }
            self.syncMenuBarSettingsUI()
        }
        healthMenuToggle.bezelColor = UI.workbenchAccent
        menuBarHealthToggle = healthMenuToggle
        card.addFullWidth(healthMenuToggle)

        syncMenuBarSettingsUI()
        return card
    }

    private func syncMenuBarSettingsUI() {
        isSyncingMenuBarControls = true
        defer { isSyncingMenuBarControls = false }

        let showMain = MenuBarPreferences.showMainItem
        let iconStyle = MenuBarPreferences.iconStyle
        let clickAction = MenuBarPreferences.clickAction
        let statusBadge = MenuBarPreferences.statusBadge
        let healthSnap = healthController.snapshot()
        let healthVisible = healthSnap.settings.isEnabled && healthSnap.settings.showMenuBarItem
        let nextSec = min(healthSnap.eyeRemainingSeconds, healthSnap.standRemainingSeconds)
        let healthCountdown = "\(max(1, Int(ceil(Double(nextSec) / 60.0))))m"

        menuBarShowMainToggle?.state = showMain ? .on : .off
        menuBarIconPicker?.selectedStyle = iconStyle
        menuBarIconPicker?.isEnabled = showMain
        if let idx = MenuBarClickAction.allCases.firstIndex(of: clickAction) {
            menuBarClickActionPicker?.selectedSegment = idx
        }
        menuBarClickActionPicker?.isEnabled = showMain
        menuBarClickHintLabel?.stringValue = clickAction.localizedHint
        menuBarClickHintLabel?.alphaValue = showMain ? 1.0 : 0.55
        if let idx = MenuBarStatusBadge.allCases.firstIndex(of: statusBadge) {
            menuBarStatusBadgePicker?.selectedSegment = idx
        }
        menuBarStatusBadgePicker?.isEnabled = showMain

        menuBarHealthToggle?.state = healthSnap.settings.showMenuBarItem ? .on : .off
        menuBarHealthToggle?.isEnabled = healthSnap.settings.isEnabled

        menuBarPreviewStrip?.update(
            showMain: showMain,
            iconStyle: iconStyle,
            badge: statusBadge,
            isRunning: runner.isRunning,
            deviceCount: connectedDeviceCount,
            showHealth: healthVisible,
            healthCountdown: healthCountdown
        )
    }

    private func makeSettingsHealthCard() -> Card {
        let card = Card(spacing: 12)
        card.addFullWidth(UI.cardHeader(
            symbol: "bell.badge.fill",
            title: L("健康提醒与免打扰", "Wellness Notifications & DND"),
            detail: L("通过 macOS 系统通知提醒护眼、起身与喝水，并可自由开启或忽略免打扰规则。", "Deliver eye, stand, and hydration alerts via macOS system notifications, and toggle or ignore DND rules.")
        ))

        let notifToggle = LiquidToggle(
            title: L("发送 macOS 系统通知（含提示音与快捷操作）", "Send macOS system notifications (with sound & quick actions)"),
            isOn: healthController.settings.systemNotificationEnabled,
            trailingSwitch: true
        ) { [weak self] isOn in
            guard let self, !self.isSyncingMenuBarControls else { return }
            self.healthController.updateSettings { $0.systemNotificationEnabled = isOn }
        }
        notifToggle.bezelColor = UI.workbenchAccent
        settingsHealthSystemNotifToggle = notifToggle
        card.addFullWidth(notifToggle)

        let testBtn = ActionButton(L("测试系统通知", "Test Notification"), symbol: "bell.badge") { [weak self] in
            self?.healthController.sendTestSystemNotification()
        }
        let sysSettingsBtn = ActionButton(L("系统通知设置…", "System Settings…"), symbol: "gearshape") { [weak self] in
            self?.healthController.openSystemNotificationSettings()
        }
        card.addFullWidth(UI.hstack([
            UI.note(L("未授权时将自动降级为屏幕右上角顶层悬浮横幅", "Automatically falls back to a top-right floating banner if denied"), size: 11.5),
            UI.spacer(),
            testBtn,
            sysSettingsBtn,
        ], spacing: 8))

        card.addFullWidth(UI.separator())

        let dndPicker = MagneticSegmentedControl(
            labels: [L("开启免打扰", "Enabled"), L("忽略免打扰", "Ignore DND")],
            selected: healthController.settings.smartPauseEnabled ? 0 : 1
        ) { [weak self] index in
            guard let self, !self.isSyncingMenuBarControls else { return }
            let enableDnd = (index == 0)
            self.healthController.updateSettings { $0.smartPauseEnabled = enableDnd }
            ToastCenter.shared.show(
                enableDnd ? L("已开启免打扰规则", "DND rules enabled") : L("已忽略免打扰规则", "DND rules ignored"),
                detail: enableDnd
                    ? L("离座自动重置，会议 / 原生全屏时自动顺延", "Auto-resets when away; defers during meetings / fullscreen")
                    : L("到点将直接提醒，不再因离座、会议或全屏跳过", "Reminders will fire on schedule without skipping"),
                style: .info
            )
        }
        dndPicker.selectedSegmentBezelColor = UI.workbenchAccent
        settingsHealthDndPicker = dndPicker
        card.addFullWidth(settingsRow(L("免打扰规则", "Do Not Disturb rules"), control: dndPicker))

        let dndHint = UI.note("", size: 11.5)
        settingsHealthDndHintLabel = dndHint
        card.addFullWidth(dndHint)

        syncHealthSettingsUI()
        return card
    }

    private func syncHealthSettingsUI() {
        isSyncingMenuBarControls = true
        defer { isSyncingMenuBarControls = false }

        let s = healthController.settings
        settingsHealthSystemNotifToggle?.state = s.systemNotificationEnabled ? .on : .off
        settingsHealthSystemNotifToggle?.isEnabled = s.isEnabled
        settingsHealthDndPicker?.selectedSegment = s.smartPauseEnabled ? 0 : 1
        settingsHealthDndPicker?.isEnabled = s.isEnabled
        settingsHealthDndHintLabel?.stringValue = s.smartPauseEnabled
            ? L("开启免打扰：离开键鼠（60s / 3m）自动重置计时，Zoom / 腾讯会议 / 原生全屏时顺延。", "Enabled: auto-resets when away (60s / 3m) and defers during Zoom, Tencent Meeting, or native fullscreen.")
            : L("已忽略免打扰：无论是否离座、开会或全屏，到点都会准时发通知提醒。", "Ignoring DND: reminders fire on schedule regardless of idle time, meetings, or fullscreen.")
        settingsHealthDndHintLabel?.alphaValue = s.isEnabled ? 1.0 : 0.55
    }

    private func updateStatusBarAppearance() {
        let showMain = MenuBarPreferences.showMainItem
        statusItem.isVisible = showMain
        guard let button = statusItem.button else { return }
        let style = MenuBarPreferences.iconStyle
        let image = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: L("开发工具箱", "Developer Toolbox"))
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeading
        let title = MenuBarPreferences.statusTitle(isRunning: runner.isRunning, deviceCount: connectedDeviceCount)
        button.title = title
        if runner.isRunning {
            button.toolTip = L("开发工具箱 · 任务执行中", "Developer Toolbox · Task Running")
        } else if connectedDeviceCount > 0 {
            button.toolTip = L("开发工具箱 · \(connectedDeviceCount) 台设备在线", "Developer Toolbox · \(connectedDeviceCount) device(s) connected")
        } else {
            button.toolTip = L("开发工具箱", "Developer Toolbox")
        }
        syncMenuBarSettingsUI()
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isSecondary = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) == true)
        let shouldShowMenu: Bool
        switch MenuBarPreferences.clickAction {
        case .openWindow:
            shouldShowMenu = isSecondary
        case .showMenu:
            shouldShowMenu = !isSecondary
        }
        if shouldShowMenu {
            presentStatusBarQuickMenu()
        } else {
            showWindow()
        }
    }

    private func presentStatusBarQuickMenu() {
        let menu = buildStatusBarQuickMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func buildStatusBarQuickMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let headerTitle: String
        if runner.isRunning {
            headerTitle = L("开发工具箱 · 任务执行中…", "Developer Toolbox · Running…")
        } else if connectedDeviceCount > 0 {
            headerTitle = L("开发工具箱 · \(connectedDeviceCount) 台设备在线", "Developer Toolbox · \(connectedDeviceCount) device(s) online")
        } else {
            headerTitle = L("开发工具箱 · 未连接设备", "Developer Toolbox · No devices")
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: L("打开主窗口", "Open Main Window"), action: #selector(showWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        menu.addItem(.separator())

        let runItem = NSMenuItem(title: L("安装并启动", "Install & Launch"), action: #selector(runFromMenu), keyEquivalent: "")
        runItem.target = self
        runItem.isEnabled = runButton?.isEnabled == true
        menu.addItem(runItem)

        let shotItem = NSMenuItem(title: L("快速截取当前设备屏幕", "Quick Screenshot"), action: #selector(quickScreenshotFromMenu), keyEquivalent: "")
        shotItem.target = self
        shotItem.isEnabled = canCaptureScreenshot
        menu.addItem(shotItem)

        let saveLastShotItem = NSMenuItem(title: L("保存上次截图到桌面", "Save Last Screenshot to Desktop"), action: #selector(saveLastScreenshotFromMenu), keyEquivalent: "")
        saveLastShotItem.target = self
        saveLastShotItem.isEnabled = !isCapturingScreenshot
        menu.addItem(saveLastShotItem)

        let refreshItem = NSMenuItem(title: L("刷新设备", "Refresh Devices"), action: #selector(refreshDevices), keyEquivalent: "")
        refreshItem.target = self
        refreshItem.isEnabled = !isRefreshingDevices
        menu.addItem(refreshItem)

        menu.addItem(.separator())
        for page in [Page.build, .logs, .wireless, .health] {
            let item = NSMenuItem(title: page.localizedTitle, action: #selector(openPageFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = page.rawValue
            item.state = (window?.isVisible == true && currentPage == page) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let appearanceItem = NSMenuItem(title: L("外观", "Appearance"), action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu()
        for (index, theme) in AppTheme.allCases.enumerated() {
            let item = appearanceMenu.addItem(withTitle: theme.localizedTitle, action: #selector(selectThemeFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = AppTheme.effective == theme ? .on : .off
        }
        appearanceItem.submenu = appearanceMenu
        menu.addItem(appearanceItem)

        let settingsItem = NSMenuItem(title: L("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("退出开发工具箱", "Quit Developer Toolbox"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quitItem.target = NSApp
        menu.addItem(quitItem)
        return menu
    }

    private var canCaptureScreenshot: Bool {
        !isRefreshingDevices && !isCapturingScreenshot && runDevicePicker.selectedDevice != nil
    }

    private func updateScreenshotButton() {
        screenshotButton?.isEnabled = canCaptureScreenshot
        if isCapturingScreenshot {
            screenshotButton?.toolTip = L("正在截取设备屏幕…", "Capturing device screen…")
        } else if let device = runDevicePicker.selectedDevice {
            screenshotButton?.toolTip = L("截取「\(device.label)」屏幕（右键可保存上次截图到桌面）", "Capture screen of \(device.label) (right-click to save last screenshot to Desktop)")
        } else {
            screenshotButton?.toolTip = L("截取当前设备屏幕（请先连接设备）", "Capture device screen (connect a device first)")
        }
    }

    private func captureCurrentDeviceScreenshot() {
        guard canCaptureScreenshot, let device = runDevicePicker.selectedDevice else { return }
        let url = scriptURL(.screenshot)
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            showAlert(L("无法运行手机截图", "Cannot Run Screenshot"), L("请确认脚本存在且可执行。\n\(url.path)", "Make sure the script exists and is executable.\n\(url.path)"))
            return
        }
        isCapturingScreenshot = true
        screenshotButton?.setRefreshing(true)
        updateScreenshotButton()
        let args = [device.platform.rawValue, device.serial]
        AppLog.write("screenshot start: platform=\(device.platform.rawValue) serial=\(device.serial) label=\(device.label)", category: .screenshot)
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, output) = Shell.run(url, args)
            let detailLine = output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last(where: { !$0.isEmpty })
            AppLog.write(
                "screenshot finish: status=\(status) detail=\(AppLog.compactOutput(output, maxLength: 300))",
                level: status == 0 ? .info : .error,
                category: .screenshot
            )
            DispatchQueue.main.async {
                self.isCapturingScreenshot = false
                self.screenshotButton?.setRefreshing(false)
                self.updateScreenshotButton()
                if status == 0 {
                    ToastCenter.shared.show(
                        L("截图已复制到剪贴板", "Screenshot copied to clipboard"),
                        detail: device.label,
                        style: .success
                    )
                } else {
                    ToastCenter.shared.show(
                        L("截图失败", "Screenshot failed"),
                        detail: detailLine ?? device.label,
                        style: .error,
                        duration: 4.0
                    )
                }
            }
        }
    }

    private func saveLastScreenshotToDesktop() {
        guard !isCapturingScreenshot else { return }
        let url = scriptURL(.screenshot)
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            showAlert(L("无法运行手机截图", "Cannot Run Screenshot"), L("请确认脚本存在且可执行。\n\(url.path)", "Make sure the script exists and is executable.\n\(url.path)"))
            return
        }
        isCapturingScreenshot = true
        screenshotButton?.setRefreshing(true)
        updateScreenshotButton()
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, output) = Shell.run(url, ["--save-last"])
            let detailLine = output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last(where: { !$0.isEmpty })
            DispatchQueue.main.async {
                self.isCapturingScreenshot = false
                self.screenshotButton?.setRefreshing(false)
                self.updateScreenshotButton()
                if status == 0 {
                    ToastCenter.shared.show(
                        L("已保存上次截图到桌面", "Saved last screenshot to Desktop"),
                        detail: detailLine,
                        style: .success
                    )
                } else {
                    ToastCenter.shared.show(
                        L("未能保存上次截图", "Could not save last screenshot"),
                        detail: detailLine,
                        style: .warning,
                        duration: 3.5
                    )
                }
            }
        }
    }

    @objc private func quickScreenshotFromMenu() {
        captureCurrentDeviceScreenshot()
    }

    @objc private func saveLastScreenshotFromMenu() {
        saveLastScreenshotToDesktop()
    }

    private func makeSettingsInfoCard() -> Card {
        let card = Card()
        card.addFullWidth(UI.cardHeader(symbol: "folder.badge.gearshape",
                                        title: "脚本目录与版本", detail: "工具箱直接调用同级目录下的 .command 脚本，运行日志统一保存在 logs 目录。"))
        let pathLabel = UI.label(scriptsDirectory.path, size: 12, color: .secondaryLabelColor)
        pathLabel.toolTip = scriptsDirectory.path
        pathLabel.isSelectable = true
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let openLogs = ActionButton(L("打开日志目录", "Open Logs"), symbol: "doc.text.magnifyingglass") {
            let dir = AppLog.logsDirectoryURL
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
        openLogs.toolTip = AppLog.displayPath(for: AppLog.logsDirectoryURL)
        let reveal = ActionButton("在 Finder 中打开", symbol: "folder") { [weak self] in
            guard let dir = self?.scriptsDirectory else { return }
            NSWorkspace.shared.open(dir)
        }
        card.addFullWidth(UI.hstack([pathLabel, UI.spacer(), openLogs, reveal], spacing: 8))
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        card.addFullWidth(UI.note("版本 \(version) · Bundle ID: \(Bundle.main.bundleIdentifier ?? "local.foru.toolbox")"))
        return card
    }

    // MARK: - 设备刷新与运行控制

    private var runCommand: (tool: Tool, arguments: [String])? {
        guard let device = runDevicePicker.selectedDevice else { return nil }
        let release = runBuildPicker.selectedSegment == 1
        return (device.buildTool, (release ? ["--release"] : []) + ["2", device.serial])
    }

    private func updateRunButton() {
        let canRun = !isRefreshingDevices && !runner.isRunning && runCommand != nil
        runButton?.isEnabled = canRun
        runButton?.bezelColor = canRun ? UI.workbenchAccent : nil
        if isRefreshingDevices {
            runStatus.stringValue = L("正在读取设备…", "Scanning devices…")
        } else if runner.isRunning {
            runStatus.stringValue = L("任务执行中", "Running…")
        } else {
            runStatus.stringValue = L("打包 · 安装 · 启动", "Build · Install · Launch")
        }
        updateScreenshotButton()
    }

    private func scriptURL(_ tool: Tool) -> URL {
        let external = scriptsDirectory.appendingPathComponent(tool.scriptName).appendingPathExtension("command")
        if FileManager.default.isExecutableFile(atPath: external.path) { return external }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Scripts")
            .appendingPathComponent(tool.scriptName).appendingPathExtension("command"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        return external
    }

    private func pickAndAddProject() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("添加项目", "Add Project")
        panel.message = L("选择包含 gradlew（Android）或 build-profile.json5（鸿蒙）的项目根目录", "Choose a project root containing gradlew (Android) or build-profile.json5 (HarmonyOS)")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            guard let detected = ProjectDetector.detect(at: url) else {
                self.showAlert(L("未识别到受支持的项目", "Unsupported Project Directory"),
                               L("所选目录未找到 gradlew 或鸿蒙 build-profile.json5 / AppScope/app.json5。", "Could not find gradlew or HarmonyOS build-profile.json5 / AppScope/app.json5."))
                return
            }
            do {
                try ProjectStore.upsertAndSelect(detected)
                if detected.platform == .harmony { ModuleVisibility.showHarmony = true }
                self.rebuildPage(.build)
                ToastCenter.shared.show(
                    L("已添加并切换项目", "Project Added"),
                    detail: "\(detected.name) (\(detected.packageName.isEmpty ? detected.path : detected.packageName))",
                    style: .success
                )
            } catch {
                self.showAlert(L("保存项目配置失败", "Failed to Save Project"), error.localizedDescription)
            }
        }
    }

    @objc private func switchProject(_ sender: NSPopUpButton) {
        guard let profile = sender.selectedItem?.representedObject as? ProjectProfile else { return }
        do {
            try ProjectStore.select(path: profile.path, platform: profile.platform)
            rebuildPage(.build)
        } catch {
            showAlert(L("切换项目失败", "Failed to Switch Project"), error.localizedDescription)
        }
    }

    private func rebuildPage(_ page: Page) {
        guard let item = tabs.tabViewItems.first(where: { ($0.identifier as? Int) == page.rawValue }) else { return }
        item.view = makePageView(page)
    }

    private func settingsRow(_ title: String, control: NSView, trailing: NSView? = nil) -> NSStackView {
        let label = UI.label(title, size: 13, weight: .regular)
        var items: [NSView] = [label, UI.spacer(), control]
        if let trailing { items.append(trailing) }
        let row = UI.hstack(items, spacing: 10)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        row.setContentHuggingPriority(.required, for: .vertical)
        return row
    }

    private func makeSettingsPreferencesCard() -> Card {
        let card = Card(spacing: 12)
        card.addFullWidth(UI.cardHeader(symbol: "globe",
                                        title: L("偏好设置", "Preferences"),
                                        detail: L("调整外观主题、动效手感、界面语言（重启后生效）和平台模块。", "Adjust appearance theme, sidebar motion, language (relaunch to apply), and platform modules.")))
        let themePicker = MagneticSegmentedControl(
            labels: AppTheme.allCases.map(\.localizedTitle),
            selected: AppTheme.allCases.firstIndex(of: AppTheme.effective) ?? 0
        ) { [weak self] index in
            guard let self, AppTheme.allCases.indices.contains(index) else { return }
            let theme = AppTheme.allCases[index]
            AppTheme.preference = theme
            let origin = self.window?.contentView.flatMap { self.themePicker?.selectedSegmentCenter(in: $0) }
            self.applyTheme(theme, origin: origin, animated: true, showToast: true)
        }
        themePicker.selectedSegmentBezelColor = UI.workbenchAccent
        self.themePicker = themePicker
        card.addFullWidth(settingsRow(L("外观模式", "Appearance"), control: themePicker))

        let opacityTitle = L("磨砂底色不透明度", "Frosted background opacity")
        let initialOpacity = UserDefaults.standard.double(forKey: backgroundOpacityKey)
        let opacity = WakeSlider(value: initialOpacity, minValue: 0, maxValue: 100) { [weak self] value in
            self?.applyBackgroundOpacity(value)
            UserDefaults.standard.set(value.rounded(), forKey: self?.backgroundOpacityKey ?? "backgroundTintPercent")
        }
        opacity.setAccessibilityLabel(opacityTitle)
        opacity.widthAnchor.constraint(equalToConstant: 150).isActive = true
        backgroundOpacitySlider = opacity
        backgroundOpacityLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true
        backgroundOpacityLabel.alignment = .right
        applyBackgroundOpacity(initialOpacity)
        card.addFullWidth(settingsRow(opacityTitle, control: opacity, trailing: backgroundOpacityLabel))

        let langPicker = MagneticSegmentedControl(
            labels: [L("跟随系统", "System"), "简体中文", "English"],
            selected: AppLanguage.allCases.firstIndex(of: AppLanguage.preference) ?? 0
        ) { index in
            guard AppLanguage.allCases.indices.contains(index) else { return }
            AppLanguage.preference = AppLanguage.allCases[index]
            ToastCenter.shared.show(
                L("界面语言已更新", "Language updated"),
                detail: L("重启应用后生效", "Relaunch to apply changes"),
                style: .info
            )
        }
        langPicker.selectedSegmentBezelColor = UI.workbenchAccent
        card.addFullWidth(settingsRow(L("界面语言", "Language"), control: langPicker))

        let sidebarStylePicker = MagneticSegmentedControl(
            labels: [L("磁吸滑块", "Magnetic"), L("极简平滑", "Minimal")],
            selected: SidebarMotionStyle.allCases.firstIndex(of: SidebarMotionPreferences.style) ?? 0
        ) { [weak self] index in
            guard SidebarMotionStyle.allCases.indices.contains(index) else { return }
            let style = SidebarMotionStyle.allCases[index]
            SidebarMotionPreferences.style = style
            self?.sidebar.motionStyle = style
            self?.refreshSidebarCellsSelection(animated: false)
        }
        sidebarStylePicker.selectedSegmentBezelColor = UI.workbenchAccent
        card.addFullWidth(settingsRow(L("侧栏切换动效", "Sidebar transition"), control: sidebarStylePicker))

        let directionalToggle = LiquidToggle(
            title: L("右侧页面方向微位移", "Directional page transition"),
            isOn: SidebarMotionPreferences.directionalTransition,
            trailingSwitch: true
        ) { enabled in
            SidebarMotionPreferences.directionalTransition = enabled
        }
        directionalToggle.bezelColor = UI.workbenchAccent
        card.addFullWidth(directionalToggle)

        card.addFullWidth(UI.separator())

        let harmonyToggle = LiquidToggle(
            title: L("显示鸿蒙构建与缓存模块", "Show HarmonyOS build & cache tools"),
            isOn: ModuleVisibility.showHarmony,
            trailingSwitch: true
        ) { [weak self] isOn in
            ModuleVisibility.showHarmony = isOn
            self?.rebuildPage(.build)
            self?.rebuildPage(.cleanup)
            self?.wirelessController.refreshPlatformVisibility()
            ToastCenter.shared.show(
                isOn ? L("已显示鸿蒙模块", "HarmonyOS tools shown") : L("已隐藏鸿蒙模块", "HarmonyOS tools hidden"),
                style: .info
            )
        }
        harmonyToggle.bezelColor = UI.workbenchAccent
        card.addFullWidth(harmonyToggle)

        card.addFullWidth(UI.separator())

        let autoReapToggle = LiquidToggle(
            title: L("打包空闲后自动回收构建进程（Release 3 分钟）", "Auto-stop idle build daemons (3m after Release)"),
            isOn: BuildReaper.isEnabled,
            trailingSwitch: true
        ) { [weak self] enabled in
            BuildReaper.isEnabled = enabled
            self?.reapMinutesPicker?.isEnabled = enabled
            if !enabled { self?.buildReaper.cancelAll() }
            ToastCenter.shared.show(
                enabled ? L("已开启自动回收构建进程", "Auto-reap enabled") : L("已关闭自动回收构建进程", "Auto-reap disabled"),
                style: .info
            )
        }
        autoReapToggle.bezelColor = UI.workbenchAccent
        card.addFullWidth(autoReapToggle)

        let minuteLabels = BuildReaper.debugMinuteOptions.map { L("\($0) 分钟", "\($0)m") }
        let minutesPicker = MagneticSegmentedControl(
            labels: minuteLabels,
            selected: BuildReaper.debugMinuteOptions.firstIndex(of: BuildReaper.debugIdleMinutes) ?? 2
        ) { index in
            guard BuildReaper.debugMinuteOptions.indices.contains(index) else { return }
            BuildReaper.debugIdleMinutes = BuildReaper.debugMinuteOptions[index]
        }
        minutesPicker.selectedSegmentBezelColor = UI.workbenchAccent
        minutesPicker.isEnabled = BuildReaper.isEnabled
        reapMinutesPicker = minutesPicker
        card.addFullWidth(settingsRow(L("Debug 空闲回收延迟", "Debug idle reap delay"), control: minutesPicker))
        return card
    }

    private func applyBackgroundOpacity(_ rawValue: Double) {
        let percent = rawValue.rounded()
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        backgroundTint.alphaValue = reduceTransparency ? 1.0 : CGFloat(percent / 100)
        backgroundOpacityLabel.stringValue = reduceTransparency ? L("实底", "Solid") : "\(Int(percent))%"
    }

    private func applyTheme(_ theme: AppTheme, origin: NSPoint? = nil, animated: Bool = true, showToast: Bool = false) {
        let root = window?.contentView
        let oldAppearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let oldIsDark = oldAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let canAnimate = animated
            && window?.isVisible == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !CommandLine.arguments.contains("--check")
            && !CommandLine.arguments.contains("--snapshot")

        let snapshot: CGImage? = (canAnimate && root != nil)
            ? captureThemeSnapshot(of: root!, appearance: oldAppearance)
            : nil

        NSApp.appearance = theme.nsAppearance
        window?.appearance = nil
        if let idx = AppTheme.allCases.firstIndex(of: theme), themePicker?.selectedSegment != idx {
            themePicker?.selectedSegment = idx
        }
        refreshAccessibilityAppearance()
        sidebar.viewDidChangeEffectiveAppearance()

        let newAppearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let newIsDark = newAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let snapshot, let root, oldIsDark != newIsDark {
            playThemeTransition(from: snapshot, in: root, origin: origin)
        }
        if showToast {
            ToastCenter.shared.show(theme.toastMessage, style: .info)
        }
    }

    private func captureThemeSnapshot(of contentView: NSView, appearance: NSAppearance) -> CGImage? {
        let bounds = contentView.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let scale = window?.backingScaleFactor ?? 2.0
        let pixelW = max(1, Int((bounds.width * scale).rounded()))
        let pixelH = max(1, Int((bounds.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = bounds.size

        var fillColor = NSColor.windowBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            fillColor = NSColor.windowBackgroundColor.usingColorSpace(.deviceRGB) ?? .windowBackgroundColor
        }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            fillColor.setFill()
            bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        contentView.cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }

    private func playThemeTransition(from snapshot: CGImage, in root: NSView, origin: NSPoint?) {
        themeTransitionOverlay?.removeFromSuperview()
        themeTransitionOverlay = nil

        let overlay = NSView(frame: root.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        guard let overlayLayer = overlay.layer else { return }
        overlayLayer.contents = snapshot
        overlayLayer.contentsGravity = .resize
        overlayLayer.zPosition = 900

        let bounds = root.bounds
        let center = origin ?? NSPoint(x: bounds.midX, y: bounds.midY)
        let corners = [
            NSPoint(x: bounds.minX, y: bounds.minY),
            NSPoint(x: bounds.maxX, y: bounds.minY),
            NSPoint(x: bounds.minX, y: bounds.maxY),
            NSPoint(x: bounds.maxX, y: bounds.maxY),
        ]
        let maxRadius = (corners.map { hypot($0.x - center.x, $0.y - center.y) }.max() ?? max(bounds.width, bounds.height)) + 16

        func cutoutPath(radius: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.addRect(bounds)
            let circleRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            path.addEllipse(in: circleRect)
            return path
        }

        let startPath = cutoutPath(radius: 6)
        let endPath = cutoutPath(radius: maxRadius)

        let maskLayer = CAShapeLayer()
        maskLayer.frame = bounds
        maskLayer.fillRule = .evenOdd
        maskLayer.fillColor = NSColor.white.cgColor
        maskLayer.path = endPath
        overlayLayer.mask = maskLayer

        root.addSubview(overlay)
        themeTransitionOverlay = overlay

        let duration: CFTimeInterval = 0.42
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak overlay] in
            guard let overlay else { return }
            overlay.removeFromSuperview()
            if self?.themeTransitionOverlay === overlay {
                self?.themeTransitionOverlay = nil
            }
        }

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = startPath
        pathAnim.toValue = endPath
        pathAnim.duration = duration
        pathAnim.timingFunction = timing
        maskLayer.add(pathAnim, forKey: "themeRevealPath")

        let fadeAnim = CAKeyframeAnimation(keyPath: "opacity")
        fadeAnim.values = [1.0, 1.0, 0.0]
        fadeAnim.keyTimes = [0.0, 0.72, 1.0]
        fadeAnim.duration = duration
        fadeAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        overlayLayer.opacity = 0
        overlayLayer.add(fadeAnim, forKey: "themeRevealFade")
        CATransaction.commit()
    }

    private func refreshAccessibilityAppearance() {
        applyBackgroundOpacity(UserDefaults.standard.double(forKey: backgroundOpacityKey))
        func markNeedsDisplayRecursively(_ view: NSView) {
            view.needsDisplay = true
            for subview in view.subviews {
                markNeedsDisplayRecursively(subview)
            }
        }
        if let root = window?.contentView {
            markNeedsDisplayRecursively(root)
        }
    }

    private func run(_ tool: Tool, _ arguments: [String], name: String? = nil) {
        let displayName = name ?? tool.displayName(arguments: arguments)
        if tool == .cleanup || tool == .gradleCleanup || tool == .spaceCleanup {
            if !runner.isRunning { activeBuildContext = nil }
            CleanupEngine.run(tool: tool, arguments: arguments, name: displayName, runner: runner)
            return
        }
        let url = scriptURL(tool)
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            showAlert("无法运行 \(tool.scriptName)", "请确认脚本存在且可执行。\n\(url.path)")
            return
        }
        if !runner.isRunning {
            if tool == .android || tool == .harmony, let projectPath = tool.project {
                let platform: ProjectProfile.Platform = tool == .android ? .android : .harmony
                let isChannel = arguments.contains("--rebuild-channel")
                let isRelease = arguments.contains("--release") || isChannel
                let buildMode = isChannel ? "channel" : (arguments.contains("--release") ? "release" : "debug")
                let nonFlagArgs = arguments.filter { !$0.hasPrefix("--") }
                let action = isChannel ? "rebuild-channel" : (nonFlagArgs.first == "2" ? "install" : "package")
                activeBuildContext = ActiveBuildContext(
                    platform: platform,
                    projectPath: projectPath,
                    isRelease: isRelease,
                    buildMode: buildMode,
                    action: action,
                    taskName: displayName,
                    startedAt: Date(),
                    managedReaper: BuildReaper.isEnabled
                )
                buildReaper.cancel(platform: platform)
                healthController.notifyBuildStarted(name: displayName)
            } else {
                activeBuildContext = nil
            }
        }
        let packageExtension: String?
        switch tool {
        case .android:
            packageExtension = "apk"
        case .harmony:
            packageExtension = (arguments.first == "--release" && arguments.dropFirst().first == "1") ? "app" : "hap"
        default:
            packageExtension = nil
        }
        runner.run(url, arguments: arguments, name: name ?? tool.displayName(arguments: arguments),
                   workingDirectory: url.deletingLastPathComponent(),
                   needsConfirmation: arguments.contains("--confirm-stdin"),
                   packageExtension: packageExtension)
    }

    @objc private func refreshDevices() {
        performDeviceRefresh(showToast: true)
    }

    private func performDeviceRefresh(showToast: Bool) {
        guard !isRefreshingDevices else { return }
        isRefreshingDevices = true
        refreshButton?.isEnabled = false
        refreshButton?.setRefreshing(true)
        updateRunButton()

        DispatchQueue.global(qos: .userInitiated).async {
            let result = DeviceDiscovery.discoverDevices()
            DispatchQueue.main.async {
                self.isRefreshingDevices = false
                self.refreshButton?.isEnabled = true
                self.refreshButton?.setRefreshing(false)
                self.brandIcon?.endRefreshing()
                self.setDevices(result)
                if showToast {
                    let count = result?.count ?? 0
                    ToastCenter.shared.show(
                        L("设备列表已刷新", "Devices refreshed"),
                        detail: L("共发现 \(count) 台已授权设备", "Found \(count) authorized device(s)"),
                        style: result == nil ? .warning : .success
                    )
                }
            }
        }
    }

    private func setDevices(_ devices: [Device]?) {
        let list = devices ?? []
        connectedDeviceCount = list.count
        let emptyTitle = devices == nil ? "读取设备失败" : "未发现已授权设备"
        logController.updateDevices(list, emptyTitle: emptyTitle)
        wirelessController.updateConnectedDevices(list)

        runDevicePicker.reload(list, selected: runDevicePicker.selectedDevice, emptyTitle: emptyTitle)
        updateRunButton()
        updateStatusBarAppearance()
    }

    // MARK: - 登录项与弹窗

    private func updateLoginControls() {
        let status = loginService.status
        loginButton?.state = status == .enabled ? .on : .off
        switch status {
        case .enabled:
            loginButton?.title = "登录时启动"
            loginStatusLabel?.stringValue = "已启用"
            loginStatusLabel?.textColor = .systemGreen
        case .requiresApproval:
            loginButton?.title = "登录时启动（待系统允许）"
            loginStatusLabel?.stringValue = "需要在系统设置中允许"
            loginStatusLabel?.textColor = .systemOrange
        default:
            loginButton?.title = "登录时启动"
            loginStatusLabel?.stringValue = "未启用"
            loginStatusLabel?.textColor = .secondaryLabelColor
        }
    }

    @objc private func toggleLogin() {
        defer { updateLoginControls() }
        do {
            switch loginService.status {
            case .enabled:
                try loginService.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
                return
            default:
                try loginService.register()
            }
            if loginService.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            let failure = error as NSError
            let alert = NSAlert()
            alert.messageText = "macOS 未能更改登录自启"
            alert.informativeText = "可以在系统设置的「登录项与扩展」中检查开发工具箱。\n\n错误：\(failure.domain) \(failure.code)"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "关闭")
            if alert.runModal() == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }

    private func showAlert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - 自检

    private func runLoginCheck() {
        do {
            if loginService.status != .enabled { try loginService.register() }
            print("登录项状态：\(loginService.status.rawValue)；\(Bundle.main.bundlePath)")
            exit(loginService.status == .enabled ? 0 : 1)
        } catch {
            let failure = error as NSError
            print("登录项注册失败：\(failure.domain) \(failure.code) \(failure.localizedDescription)")
            exit(1)
        }
    }

    private func checkShortcut(_ key: String, keyCode: UInt16) -> Bool {
        guard let window, let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode
        ) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    private func runSelfCheck() {
        let savedShowMain = MenuBarPreferences.showMainItem
        let savedIcon = MenuBarPreferences.iconStyle
        let savedClick = MenuBarPreferences.clickAction
        let savedBadge = MenuBarPreferences.statusBadge
        MenuBarPreferences.showMainItem = true
        MenuBarPreferences.clickAction = .openWindow
        updateStatusBarAppearance()
        defer {
            MenuBarPreferences.showMainItem = savedShowMain
            MenuBarPreferences.iconStyle = savedIcon
            MenuBarPreferences.clickAction = savedClick
            MenuBarPreferences.statusBadge = savedBadge
            updateStatusBarAppearance()
        }
        guard let statusButton = statusItem.button, statusItem.menu == nil,
              statusButton.image != nil, statusButton.action == #selector(handleStatusItemClick(_:)) else { exit(1) }
        statusButton.performClick(nil)
        guard Tool.allCases.map(scriptURL).allSatisfy({ FileManager.default.isExecutableFile(atPath: $0.path) }),
              NSApp.activationPolicy() == .regular,
              window?.isVisible == true,
              screenshotButton?.isEnabled == false,
              screenshotButton?.menu?.items.count == 2,
              runButton?.isEnabled == false,
              loginButton != nil else { exit(1) }
        guard tabs.numberOfTabViewItems == Page.allCases.count,
              sidebar.numberOfRows == sidebarRows.count else { exit(1) }

        for page in Page.allCases {
            selectPage(page)
            window?.contentView?.layoutSubtreeIfNeeded()
            if !runner.isHidden, let scroll = tabs.selectedTabViewItem?.view as? NSScrollView,
               let document = scroll.documentView,
               scroll.contentSize.height > document.frame.height + 1 {
                print("页面剩余高度未分给执行输出", page, scroll.contentSize.height, document.frame.height)
                exit(1)
            }
            guard tabs.selectedTabViewItem?.identifier as? Int == page.rawValue,
                  tabs.selectedTabViewItem?.view?.frame.width ?? 0 > 600,
                  runDevicePicker.window === window, runButton?.window === window, screenshotButton?.window === window,
                  let header = runDevicePicker.superview, let body = tabs.superview, header.isDescendant(of: body),
                  header.convert(header.bounds, to: body).minY >= tabs.frame.maxY else {
                print("侧栏页面布局失败", page, tabs.selectedTabViewItem?.identifier as Any,
                      tabs.frame, tabs.selectedTabViewItem?.view?.frame as Any)
                exit(1)
            }
        }

        guard checkShortcut(",", keyCode: 43), currentPage == .settings,
              checkShortcut("3", keyCode: 20), currentPage == .logs else {
            print("工具菜单快捷键检查失败")
            exit(1)
        }

        selectPage(.settings)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let slider = backgroundOpacitySlider, let contentView = window?.contentView {
            slider.scrollToVisible(slider.bounds)
            window?.contentView?.layoutSubtreeIfNeeded()
            let sliderCenter = slider.convert(NSPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: contentView)
            guard contentView.hitTest(sliderCenter) === slider else {
                print("磨砂底色不透明度滑块命中测试自检失败")
                exit(1)
            }
        }

        let opacity = WakeSlider(value: 0, minValue: 0, maxValue: 100)
        for percent in [0, 50, 100] {
            opacity.doubleValue = Double(percent)
            applyBackgroundOpacity(opacity.doubleValue)
            guard backgroundTint.alphaValue == CGFloat(percent) / 100,
                  frostedBackground.alphaValue == 1,
                  backgroundOpacityLabel.stringValue == "\(percent)%" else {
                print("窗口底色不透明度自检失败")
                exit(1)
            }
        }
        opacity.doubleValue = UserDefaults.standard.double(forKey: backgroundOpacityKey)
        applyBackgroundOpacity(opacity.doubleValue)

        // 菜单栏设置与快捷菜单自检
        guard menuBarPreviewStrip != nil,
              menuBarShowMainToggle != nil,
              menuBarIconPicker != nil,
              menuBarClickActionPicker != nil,
              menuBarStatusBadgePicker != nil,
              menuBarHealthToggle != nil,
              settingsHealthSystemNotifToggle != nil,
              settingsHealthDndPicker != nil else {
            print("菜单栏或健康提醒设置卡片控件未初始化")
            exit(1)
        }
        MenuBarPreferences.iconStyle = .toolbox
        MenuBarPreferences.statusBadge = .deviceCount
        connectedDeviceCount = 2
        updateStatusBarAppearance()
        guard statusItem.isVisible,
              statusItem.button?.image != nil,
              statusItem.button?.title == " 2",
              buildStatusBarQuickMenu().items.count >= 10 else {
            print("菜单栏样式与快捷菜单自检失败")
            exit(1)
        }
        MenuBarPreferences.showMainItem = false
        updateStatusBarAppearance()
        guard !statusItem.isVisible, menuBarIconPicker?.isEnabled == false else {
            print("菜单栏隐藏联动自检失败")
            exit(1)
        }
        MenuBarPreferences.showMainItem = true
        MenuBarPreferences.iconStyle = .terminal
        MenuBarPreferences.statusBadge = .iconOnly
        connectedDeviceCount = 0
        updateStatusBarAppearance()

        // 深色 / 浅色 / 跟随系统主题切换自检
        applyTheme(.dark, animated: false, showToast: false)
        guard NSApp.appearance?.name == .darkAqua else {
            print("深色主题切换自检失败")
            exit(1)
        }
        applyTheme(.light, animated: false, showToast: false)
        guard NSApp.appearance?.name == .aqua else {
            print("浅色主题切换自检失败")
            exit(1)
        }
        applyTheme(.system, animated: false, showToast: false)
        guard NSApp.appearance == nil else {
            print("跟随系统主题切换自检失败")
            exit(1)
        }
        applyTheme(AppTheme.effective, animated: false, showToast: false)

        // 交互组件与无障碍键盘操作自检
        guard opacity.acceptsFirstResponder, opacity.accessibilityRole() == .slider else {
            print("WakeSlider 无障碍自检失败")
            exit(1)
        }
        let toggleTest = LiquidToggle(title: "测试开关", isOn: false)
        guard toggleTest.acceptsFirstResponder, toggleTest.accessibilityPerformPress(), toggleTest.state == .on else {
            print("LiquidToggle 无障碍键盘自检失败")
            exit(1)
        }
        let slideConfirm = SlideToConfirmView()
        var didConfirmSlide = false
        slideConfirm.onConfirm = { didConfirmSlide = true }
        guard slideConfirm.acceptsFirstResponder, slideConfirm.accessibilityPerformPress(),
              slideConfirm.isConfirmed, didConfirmSlide else {
            print("SlideToConfirm 无障碍与确认自检失败")
            exit(1)
        }
        slideConfirm.reset()
        guard !slideConfirm.isConfirmed else {
            print("SlideToConfirm 重置自检失败")
            exit(1)
        }

        selectPage(.build)
        window?.contentView?.layoutSubtreeIfNeeded()
        guard let build = tabs.selectedTabViewItem?.view as? NSScrollView,
              let stack = build.documentView?.subviews.first as? NSStackView,
              let platformRow = stack.arrangedSubviews.last as? NSStackView,
              platformRow.arrangedSubviews.count == 3,
              let androidRow = platformRow.arrangedSubviews.first as? NSStackView,
              let harmonyRow = platformRow.arrangedSubviews.last as? NSStackView,
              abs(androidRow.frame.midY - harmonyRow.frame.midY) >= androidRow.frame.height,
              abs(androidRow.frame.width - harmonyRow.frame.width) < 1,
              runner.container.frame.height > build.frame.height,
              !runner.isHidden else {
            print("打包页面卡片布局失败", tabs.selectedTabViewItem?.view?.frame as Any)
            exit(1)
        }

        let devices = [
            Device(platform: .android, serial: "A", label: "Android 测试设备"),
            Device(platform: .harmony, serial: "B", label: "鸿蒙 测试设备"),
        ]
        setDevices(devices)
        window?.contentView?.layoutSubtreeIfNeeded()
        runBuildPicker.selectedSegment = 0
        updateRunButton()
        guard screenshotButton?.isEnabled == true,
              runDevicePicker.selectedDevice == devices[0],
              let secondFrame = runDevicePicker.buttonFrameForSelfTest(at: 1),
              let secondButton = runDevicePicker.radioButtonForSelfTest(at: 1),
              window?.contentView?.hitTest(NSPoint(x: secondFrame.midX, y: secondFrame.midY)) === secondButton,
              runButton?.isEnabled == true,
              runCommand?.tool == .android,
              runCommand?.arguments == ["2", "A"] else { exit(1) }

        secondButton.performClick(nil)
        guard runDevicePicker.selectedDevice == devices[1] else { exit(1) }

        runDevicePicker.select(devices[1])
        runBuildPicker.selectedSegment = 1
        selectPage(.logs)
        setDevices(Array(devices.reversed()))
        guard runButton?.isEnabled == true,
              runCommand?.tool == .harmony,
              runCommand?.arguments == ["--release", "2", "B"],
              runDevicePicker.selectedDevice == devices[1] else { exit(1) }

        let extraDevices = devices + (0..<4).map { Device(platform: .android, serial: "多设备-\($0)", label: "测试设备 \($0)") }
        setDevices(extraDevices)
        guard runDevicePicker.devices.count == 6,
              runCommand?.arguments.last == "B",
              let deviceMenu = runDevicePicker.subviews.compactMap({ $0 as? NSPopUpButton }).first,
              !deviceMenu.isHidden, deviceMenu.numberOfItems == 6 else { exit(1) }
        deviceMenu.selectItem(at: 5)
        guard deviceMenu.sendAction(deviceMenu.action, to: deviceMenu.target),
              runDevicePicker.selectedDevice == extraDevices[5],
              runCommand?.arguments.last == extraDevices[5].serial else { exit(1) }

        setDevices([devices[0]])
        guard runDevicePicker.selectedDevice == devices[0],
              runButton?.isEnabled == true,
              runCommand?.tool == .android else { exit(1) }

        setDevices([])
        guard runDevicePicker.selectedDevice == nil,
              screenshotButton?.isEnabled == false,
              runButton?.isEnabled == false,
              runCommand == nil else { exit(1) }

        setDevices(devices)
        selectPage(.build)
        guard checkShortcut("w", keyCode: 13), window?.isVisible == false else {
            print("关闭窗口快捷键检查失败")
            exit(1)
        }
        statusButton.performClick(nil)
        guard window?.isVisible == true else { exit(1) }

        // 无线设备解析与状态校验
        let mdnsOutput = """
        List of discovered mdns services
        adb-TEST01-abc123	_adb-tls-pairing._tcp	192.168.1.105:41235
        adb-TEST01-abc123	_adb-tls-connect._tcp.	192.168.1.105:37421
        """
        let parsedServices = WirelessManager.parseMdnsServices(mdnsOutput)
        guard parsedServices.count == 2,
              parsedServices[0].kind == .adbConnect,
              parsedServices[0].endpoint == "192.168.1.105:37421",
              parsedServices[1].kind == .adbPairing,
              WirelessManager.normalizeEndpoint("192.168.1.105") == "192.168.1.105:5555",
              WirelessManager.normalizeEndpoint("192.168.1.105:37421") == "192.168.1.105:37421",
              WirelessManager.normalizeEndpoint("not an ip") == nil,
              WirelessManager.parseIPv4(from: "192.168.1.0/24 dev wlan0 proto kernel scope link src 192.168.1.108") == "192.168.1.108",
              WirelessManager.parseIPv4(from: "inet addr:192.168.1.109  Bcast:192.168.1.255") == "192.168.1.109",
              WirelessManager.parseIPv4(from: "inet 127.0.0.1/8") == nil,
              WirelessManager.parseIPv4(from: "10.0.0.0/8 dev tun0 proto kernel scope link src 10.8.0.2\n192.168.1.0/24 dev wlan0 proto kernel scope link src 192.168.1.108") == "192.168.1.108",
              WirelessManager.parseIPv4(from: "1: lo: <LOOPBACK>\n    inet 127.0.0.1/8\n2: rmnet_data0: <UP>\n    inet 10.12.34.56/24\n3: wlan0: <UP>\n    inet 192.168.31.88/24") == "192.168.31.88",
              WirelessManager.parseIPv4(from: "rmnet_data0 Link encap:UNSPEC\n    inet addr:10.22.33.44  Mask:255.255.255.0\nwlan0 Link encap:Ethernet\n    inet addr:192.168.31.99  Bcast:192.168.31.255") == "192.168.31.99",
              WirelessManager.rankCandidateIPs(["10.8.0.2", "192.168.31.88", "172.16.0.5"], macIPs: ["192.168.31.12"]).first == "192.168.31.88",
              WirelessManager.isSameSlash24Subnet("192.168.1.10", "192.168.1.250"),
              !WirelessManager.isSameSlash24Subnet("192.168.1.10", "192.168.2.10"),
              WirelessManager.shouldProbeAfterModeSwitchFailure("命令执行超时（>6s）"),
              WirelessManager.shouldProbeAfterModeSwitchFailure("error: closed"),
              !WirelessManager.shouldProbeAfterModeSwitchFailure("error: no devices/emulators found"),
              !WirelessManager.shouldProbeAfterModeSwitchFailure("error: device unauthorized."),
              WirelessManager.androidTargetState(for: "192.168.1.105:5555", in: "List of devices attached\n192.168.1.105:5555\toffline transport_id:7\n") == "offline",
              WirelessManager.androidTargetState(for: "192.168.1.105:5555", in: "List of devices attached\n192.168.1.105:5555\tdevice product:kalama\n") == "device",
              WirelessManager.extractHost(from: "192.168.1.108:37421") == "192.168.1.108",
              WirelessManager.harmonyTargetState(for: "192.168.1.108:37421", in: "192.168.1.108:37421\tTCP\tUnauthorized\tlocalhost\n") == "Unauthorized",
              WirelessManager.harmonyTargetState(for: "192.168.1.108:5555", in: "192.168.1.108:5555\tTCP\tConnected\tlocalhost\n") == "Connected",
              Device(platform: .android, serial: "192.168.1.105:5555", label: "Pixel").isWireless,
              !Device(platform: .android, serial: "USB123", label: "Pixel").isWireless,
              WirelessManager.splitHostPort("192.168.1.13:5555")?.port == 5555,
              WirelessManager.splitHostPort("192.168.1.13") == nil,
              WirelessManager.isLocalNetworkBlockError("failed to connect to '192.168.1.13:5555': No route to host"),
              !WirelessManager.isLocalNetworkBlockError("Connection refused"),
              WirelessLog.runUnitSelfTest(),
              AppLog.runUnitSelfTest() else {
            print("无线设备解析自检失败")
            exit(1)
        }

        // 构建后空闲定时回收器解析校验
        let gradleIdleStatus = """
           PID STATUS   INFO
         12345 IDLE     9.0.0
        """
        let gradleBusyStatus = """
           PID STATUS   INFO
         12345 IDLE     9.0.0
         12346 BUSY     9.0.0
        """
        guard BuildReaper.delaySeconds(isRelease: true, debugIdleMinutes: 15) == 180,
              BuildReaper.delaySeconds(isRelease: false, debugIdleMinutes: 15) == 900,
              BuildReaper.hasIdleGradleDaemon(gradleIdleStatus),
              !BuildReaper.hasBusyGradleDaemon(gradleIdleStatus),
              BuildReaper.hasBusyGradleDaemon(gradleBusyStatus),
              !BuildReaper.hasIdleGradleDaemon("No Gradle daemons are running.") else {
            print("构建进程回收器自检失败")
            exit(1)
        }

        guard HealthController.runUnitSelfTest() else {
            print("健康助手自检失败")
            exit(1)
        }
        guard CleanupEngine.runUnitSelfTest() else {
            print("原生清理引擎自检失败")
            exit(1)
        }
        guard BuildHistoryStore.runUnitSelfTest() else {
            print("打包历史记录自检失败")
            exit(1)
        }

        // 原生并发设备发现解析与超时保护校验
        let adbSample = """
        List of devices attached
        192.168.1.105:5555     device product:kalama model:2304FPN6DC device:ishtar transport_id:4
        OFFLINE01              unauthorized transport_id:5
        """
        let parsedAndroid = DeviceDiscovery.parseAndroidDevices(adbSample)
        let hdcSample = """
        192.168.1.108:5555	TCP	Connected	localhost
        192.168.1.109:5555	TCP	Unauthorized	localhost
        [Empty]
        """
        let parsedHarmony = DeviceDiscovery.parseHarmonyConnectedSerials(hdcSample)
        let timeoutCheck = Shell.run(URL(fileURLWithPath: "/bin/sleep"), ["5"], timeout: 0.25)
        let parsedPhases = ProcessRunner.parsePhaseMetrics(from: "[阶段耗时] 编译 12.4s · 安装 2.1s · 启动 0.4s")
        let parsedABI = ProcessRunner.parseInjectedABI(from: "定向架构加速：仅打包目标真机 ABI (arm64-v8a)")
        guard parsedAndroid.count == 1,
              parsedAndroid[0].serial == "192.168.1.105:5555",
              parsedAndroid[0].label == "2304FPN6DC",
              parsedHarmony == ["192.168.1.108:5555"],
              timeoutCheck.status == 124,
              parsedPhases?.build == 12.4,
              parsedPhases?.install == 2.1,
              parsedPhases?.launch == 0.4,
              parsedABI == "arm64-v8a" else {
            print("原生设备发现、阶段耗时或超时保护自检失败")
            exit(1)
        }

        // 日志解析与过滤校验
        let sample = LogLine("11-24 10:00:00.123 10234 123 456 E ExampleTag : Request Failed", android: true)
        guard sample.uid == 10234, sample.level == 5, sample.tag == "ExampleTag",
              sample.displayText(compact: true) == "11-24 10:00:00.123 E ExampleTag: Request Failed",
              sample.displayText(compact: false) == sample.raw,
              sample.matches(level: 4, uids: [10234], tag: "ExampleTag", keyword: "request"),
              !sample.matches(level: 6, uids: [10234], tag: "ExampleTag", keyword: ""),
              !sample.matches(level: 0, uids: [10000], tag: "", keyword: ""),
              !sample.matches(level: 0, uids: nil, tag: "Other", keyword: ""),
              !sample.matches(level: 0, uids: nil, tag: "", keyword: "success") else { exit(1) }

        let query = LogQuery(#"package:mine tag:ExampleTag level:warn "Request Failed""#, android: true, configuredPackage: "org.example.android")
        guard query.package == "org.example.android", query.tag == "ExampleTag",
              query.level == 4, query.words == ["Request Failed"], query.error == nil,
              LogQuery("level:unknown", android: true).error != nil,
              LogQuery("level:warn", android: false).level == 4,
              LogQuery("level:e", android: true).level == 5 else { exit(1) }

        // 排除语法、多 Tag 模糊匹配、精确匹配与标记线穿透自检
        let advQuery = LogQuery("tag:http,net -tag:Noise -heartbeat level:d", android: true)
        let httpOk = LogLine("11-24 10:00:00.123 10234 123 456 I HttpClient : ok", android: true)
        let httpNoise = LogLine("11-24 10:00:00.124 10234 123 456 I HttpNoise : ping", android: true)
        let httpHeartbeat = LogLine("11-24 10:00:00.125 10234 123 456 I NetWork : heartbeat tick", android: true)
        let markerLine = LogLine.marker("──── 标记 #1 · 10:00:00 ────")
        guard advQuery.tags == ["http", "net"],
              advQuery.excludedTags == ["Noise"],
              advQuery.excludedWords == ["heartbeat"],
              httpOk.matches(advQuery, android: true, uids: nil),
              !httpNoise.matches(advQuery, android: true, uids: nil),
              !httpHeartbeat.matches(advQuery, android: true, uids: nil),
              markerLine.matches(advQuery, android: true, uids: nil),
              LogLine("11-24 10:00:00.126 10234 123 456 I ExactTag : hi", android: true).matches(LogQuery("tag:=ExactTag", android: true), android: true, uids: nil),
              !LogLine("11-24 10:00:00.126 10234 123 456 I ExactTagSub : hi", android: true).matches(LogQuery("tag:=ExactTag", android: true), android: true, uids: nil) else {
            print("设备日志高级筛选自检失败")
            exit(1)
        }

        let harmonyQuery = LogQuery("package:mine tag:Http_Request level:verbose", android: false, configuredPackage: "org.example.harmony")
        let harmonyLines = [
            "11-24 10:00:00.123 4321 123 D A00001/org.example.harmony/Http_Request: Request started",
            "11-24 10:00:01.123 5678 124 W A00001/org.example.harmony:worker/Http_Request: Request failed",
            "11-24 10:00:02.123 6789 125 E A00001/org.example.harmony.other/Http_Request: Wrong package",
            "11-24 10:00:03.123 4321 123 E A00001/org.example.harmony/Other: Wrong tag",
        ].map { LogLine($0, android: false) }
        let harmonyMatches = harmonyLines.filter {
            $0.matches(level: harmonyQuery.level, uids: nil, tag: harmonyQuery.tag,
                       keyword: "request", processPackage: harmonyQuery.package)
        }
        guard harmonyQuery.package == "org.example.harmony",
              harmonyMatches.map(\.level) == [2, 4],
              harmonyMatches.last?.message == "Request failed",
              harmonyLines[0].displayText(compact: true) == "11-24 10:00:00.123 D Http_Request: Request started",
              LogLine("日志已停止", android: false).displayText(compact: true) == "日志已停止",
              !harmonyLines[0].matches(level: 4, uids: nil, tag: "", keyword: "") else { exit(1) }

        let inbox = LogInbox()
        inbox.append(Data(repeating: 65, count: 300 * 1024))
        let (stored, skipped, _) = inbox.drain()
        guard skipped, stored.count == 256 * 1024 else { exit(1) }

        guard LogStartFilter.parseDeviceTimestamp("12-02_19:45:12.000\n") == "12-02 19:45:12.000",
              LogStartFilter.parseDeviceTimestamp("12-02_19:45:12\r\n") == "12-02 19:45:12.000",
              LogStartFilter.parseDeviceTimestamp("invalid") == nil,
              var startFilter = LogStartFilter(since: "12-02 19:45:12.000") else { exit(1) }
        let chunk1 = "--------- beginning of main\n12-02 19:45:11.999 100 200 I Tag: 旧日志\n12-02 19:45:12.000 100 200 I Tag: 新日志1\n12-02 19:45:12."
        let chunk2 = "500 100 200 I Tag: 新日志2\n"
        let out1 = String(decoding: startFilter.filter(Data(chunk1.utf8)), as: UTF8.self)
        let out2 = String(decoding: startFilter.filter(Data(chunk2.utf8)), as: UTF8.self)
        guard out1 + out2 == "12-02 19:45:12.000 100 200 I Tag: 新日志1\n12-02 19:45:12.500 100 200 I Tag: 新日志2\n",
              LogStartFilter.isLineAtOrAfter("01-01 00:00:01.000 1 2 I T: new year", startTimestamp: "12-31 23:59:59.000", startMonth: 12) == true,
              LogStartFilter.isLineAtOrAfter("12-31 23:59:59.000 1 2 I T: old year", startTimestamp: "01-01 00:00:01.000", startMonth: 1) == false else {
            print("历史日志过滤自检失败")
            exit(1)
        }

        selectPage(.logs)
        logController.startStream(
            tool: Paths.shell,
            arguments: ["-c", #"printf '11-24 10:00:00.123 123 456 W A00001/org.example.harmony/Test: 模拟设备日志\n'"#],
            device: devices[0]
        )
        logController.selectDeviceForSelfTest(devices[1])
        guard logController.selectedDeviceForSelfTest == devices[1] else { exit(1) }

        let favoritesKey = "savedLogQueries"
        let savedFavorites = UserDefaults.standard.object(forKey: favoritesKey)
        let sampleFavorite = "message:toolbox-test-\(UUID())"
        logController.configureForSelfTest(query: sampleFavorite)
        logController.toggleFavoriteForSelfTest()
        let storedFavorite = logController.favorites.first == sampleFavorite
        logController.configureForSelfTest(query: "")
        logController.selectFavoriteForSelfTest(at: 1)
        let appliedFavorite = logController.currentQueryForSelfTest == sampleFavorite
        logController.configureForSelfTest(query: "")
        UserDefaults.standard.set(savedFavorites, forKey: favoritesKey)
        logController.refreshFavorites()
        guard storedFavorite, appliedFavorite else { exit(1) }

        // 右键快捷筛选（带空格 Tag 替换与精确去重排除）自检
        logController.configureForSelfTest(query: #"package:mine tag:"Old Tag" "Request Failed""#)
        logController.applyTagFilter("NewTag", exclude: false)
        let replacedTagOK = logController.currentQueryForSelfTest == #"package:mine "Request Failed" tag:NewTag"#
        logController.applyTagFilter("HttpClient", exclude: true)
        logController.applyTagFilter("Http", exclude: true)
        logController.applyTagFilter("Http", exclude: true)
        let excludedTagOK = logController.currentQueryForSelfTest == #"package:mine "Request Failed" tag:NewTag -tag:HttpClient -tag:Http"#
        logController.resetAllFilters()
        guard replacedTagOK, excludedTagOK, logController.currentQueryForSelfTest.isEmpty else {
            print("右键快捷筛选自检失败")
            exit(1)
        }

        runner.onSelfTestCheck = { [weak self] in
            self?.window?.contentView?.layoutSubtreeIfNeeded()
            guard let self,
                  let toolboxWindow = self.window as? ToolboxWindow,
                  toolboxWindow.shouldZoomOnDoubleClick(at: NSPoint(x: 300, y: toolboxWindow.frame.height - 24)),
                  !toolboxWindow.shouldZoomOnDoubleClick(at: NSPoint(x: 400, y: 120)),
                  self.runButton.map({ button in
                      let pt = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                      return !toolboxWindow.shouldZoomOnDoubleClick(at: pt)
                  }) ?? false,
                  self.tabs.selectedTabViewItem?.identifier as? Int == Page.logs.rawValue,
                  self.runner.isHidden == true,
                  self.logController.logScrollHeightForSelfTest > 360,
                  self.logController.textView.string.hasSuffix("模拟设备日志\n"),
                  self.logController.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemOrange,
                  !self.logController.isFollowOnForSelfTest,
                  self.runner.outputString.contains("标准输出"),
                  self.runner.outputString.contains("错误输出"),
                  self.runner.outputString.contains("确认收到 CLEAN"),
                  self.runner.outputString.contains("退出码 7"),
                  self.runner.hasErrorsForSelfTest,
                  self.runner.isErrorBannerVisibleForSelfTest,
                  self.runner.isStderrHighlightedForSelfTest,
                  self.runner.formattedErrorReportForAI().contains("退出码：7"),
                  self.runner.formattedErrorReportForAI().contains("错误输出"),
                  self.runner.firstErrorForSelfTest == "错误输出",
                  ProcessRunner.isLikelyErrorLine("e: file:///Example.kt:12 Unresolved reference"),
                  ProcessRunner.isLikelyErrorLine("ERROR: Build failed"),
                  !ProcessRunner.isLikelyErrorLine("Build succeeded with 0 errors"),
                  !ProcessRunner.isLikelyErrorLine("0 failed, build succeeded"),
                  !ProcessRunner.isLikelyErrorLine("Handling exception fallback safely") else {
                if let self, let window = self.window as? ToolboxWindow {
                    print("内嵌日志或输出布局失败", self.logController.logScrollHeightForSelfTest,
                          "日志页", self.currentPage == .logs, "输出已隐藏", self.runner.isHidden,
                          "标题栏双击", window.shouldZoomOnDoubleClick(at: NSPoint(x: 300, y: window.frame.height - 24)))
                }
                exit(1)
            }
            guard self.logController.focusQueryFieldForSelfTest(),
                  self.checkShortcut("f", keyCode: 3),
                  self.logController.isFindBarVisibleForSelfTest else {
                print("日志查找快捷键检查失败")
                exit(1)
            }
            self.logController.hideFindBarForSelfTest()
            NSApp.activate(ignoringOtherApps: true)
            toolboxWindow.makeKeyAndOrderFront(nil)
            guard self.logController.focusQueryFieldForSelfTest(),
                  let editor = self.logController.queryFieldEditorForSelfTest(),
                  toolboxWindow.firstResponder === editor, editor.responds(to: #selector(NSText.paste(_:))),
                  !toolboxWindow.isKeyWindow || NSApp.target(forAction: #selector(NSText.paste(_:))) as AnyObject? === editor,
                  NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).contains(where: {
                      $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v"
                          && $0.keyEquivalentModifierMask == .command
                  }) == true else {
                print("日志筛选框粘贴快捷键检查失败，窗口激活：", toolboxWindow.isKeyWindow, "编辑器：", self.logController.queryFieldEditorForSelfTest() != nil, "粘贴目标：", NSApp.target(forAction: #selector(NSText.paste(_:))).map { String(describing: type(of: $0)) } ?? "无")
                exit(1)
            }
            self.logController.clearLogs()
            guard self.logController.textView.string.isEmpty else { exit(1) }
            editor.string = "模拟设备日志"
            self.runner.onSelfTestCheck = { [weak self] in
                guard let self,
                      self.runner.outputString.contains("正常进度"),
                      !self.runner.hasErrorsForSelfTest,
                      !self.runner.isErrorBannerVisibleForSelfTest else {
                    print("成功任务误报错误检查失败")
                    exit(1)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    guard self.logController.textView.string.isEmpty else { exit(1) }
                    print("侧栏、日志筛选、清空日志、输出和关闭／查找／粘贴快捷键自检通过")
                    exit(0)
                }
            }
            self.runner.run(
                Paths.shell,
                arguments: ["-c", #"printf '正常进度\n' >&2; exit 0"#],
                name: "成功自检",
                workingDirectory: self.scriptsDirectory,
                needsConfirmation: false
            )
        }

        runner.run(
            Paths.shell,
            arguments: ["-c", #"printf '标准输出\n输入 CLEAN 移到废纸篓\n'; printf '错误输出\n' >&2; read -r token; printf '确认收到 %s\n' "$token"; exit 7"#],
            name: "自检",
            workingDirectory: scriptsDirectory,
            needsConfirmation: true
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard !self.runner.isConfirmationHidden else { exit(1) }
            self.runner.finishConfirmation("CLEAN")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(1) }
    }

    private func runSnapshot(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        showWindow()
        if let window {
            if CommandLine.arguments.contains("--snapshot-minimum") {
                window.setContentSize(window.contentMinSize)
                runDevicePicker.prefersCompactMenu = true
            } else {
                window.setContentSize(NSSize(width: 1040, height: 740))
                runDevicePicker.prefersCompactMenu = false
            }
        }
        setDevices([
            Device(platform: .android, serial: "emulator-5554", label: "Android Pixel 8 (emulator-5554)"),
            Device(platform: .harmony, serial: "demo-harmony", label: L("鸿蒙演示设备", "HarmonyOS Demo")),
        ])
        let resetScroll: () -> Void = { [weak self] in
            guard let self else { return }
            self.sidebar.scrollRowToVisible(0)
            if let scroll = self.tabs.selectedTabViewItem?.view as? NSScrollView {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        // 缓存视图无法还原窗口合成器绘制的玻璃。只采集本进程的工具箱窗口。
        if #available(macOS 14.4, *), let window, !CommandLine.arguments.contains("--snapshot-offscreen") {
            Task { @MainActor in
                do {
                    let content = try await SCShareableContent.currentProcess
                    guard let ownWindow = content.windows.first(where: { Int($0.windowID) == window.windowNumber }) else {
                        print("无法定位工具箱快照窗口")
                        exit(1)
                    }
                    let filter = SCContentFilter(desktopIndependentWindow: ownWindow)
                    let config = SCStreamConfiguration()
                    config.width = Int(window.frame.width * window.backingScaleFactor)
                    config.height = Int(window.frame.height * window.backingScaleFactor)
                    config.ignoreShadowsSingleWindow = true
                    config.showsCursor = false
                    for page in Page.allCases {
                        self.selectPage(page)
                        window.contentView?.layoutSubtreeIfNeeded()
                        resetScroll()
                        try await Task.sleep(nanoseconds: 220_000_000)
                        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { exit(1) }
                        try png.write(to: directory.appendingPathComponent("page-\(page.rawValue)-\(page).png"))
                    }
                    exit(0)
                } catch {
                    print("生成窗口快照失败：", error.localizedDescription)
                    exit(1)
                }
            }
            return
        }
        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        var bgColor = NSColor.windowBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            bgColor = NSColor.windowBackgroundColor.usingColorSpace(.deviceRGB) ?? .windowBackgroundColor
        }
        for page in Page.allCases {
            selectPage(page)
            window?.contentView?.layoutSubtreeIfNeeded()
            resetScroll()
            guard let target = window?.contentView?.superview ?? window?.contentView,
                  let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { continue }
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                bgColor.setFill()
                target.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            target.cacheDisplay(in: target.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: directory.appendingPathComponent("page-\(page.rawValue)-\(page).png"))
            }
        }
        exit(0)
    }
}

private final class ToolboxWindow: NSWindow {
    var topBarHeightProvider: (() -> CGFloat)?
    private var consumedDoubleClickZoom = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if CommandLine.arguments.contains("--snapshot-offscreen") {
            return frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            if event.clickCount == 2, shouldZoomOnDoubleClick(at: event.locationInWindow) {
                consumedDoubleClickZoom = true
                handleTitlebarDoubleClick()
                return
            }
            consumedDoubleClickZoom = false
        } else if event.type == .leftMouseUp, consumedDoubleClickZoom {
            consumedDoubleClickZoom = false
            return
        }
        super.sendEvent(event)
    }

    private func handleTitlebarDoubleClick() {
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        switch action {
        case "Minimize":
            miniaturize(nil)
        case "None":
            break
        default:
            zoom(nil)
        }
    }

    func shouldZoomOnDoubleClick(at point: NSPoint) -> Bool {
        let titlebarHeight = max(64, topBarHeightProvider?() ?? 64)
        guard point.y >= frame.height - titlebarHeight, point.y <= frame.height else {
            return false
        }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for type in buttons {
            if let button = standardWindowButton(type) {
                let rect = button.convert(button.bounds, to: nil)
                if rect.contains(point) { return false }
            }
        }
        guard let hit = contentView?.hitTest(point) else { return true }
        var current: NSView? = hit
        while let view = current, view !== contentView {
            if let textField = view as? NSTextField, !textField.isEditable, !textField.isSelectable {
                current = view.superview
                continue
            }
            if view is NSControl || view is NSTextView || !view.mouseDownCanMoveWindow {
                return false
            }
            current = view.superview
        }
        return true
    }
}

enum SidebarMotionStyle: String, CaseIterable {
    case magnetic
    case minimal
}

enum SidebarMotionPreferences {
    private static let styleKey = "sidebarMotionStyle"
    private static let directionalKey = "sidebarDirectionalTransition"

    static var style: SidebarMotionStyle {
        get {
            guard let raw = UserDefaults.standard.string(forKey: styleKey),
                  let parsed = SidebarMotionStyle(rawValue: raw) else { return .magnetic }
            return parsed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: styleKey) }
    }

    static var directionalTransition: Bool {
        get {
            if UserDefaults.standard.object(forKey: directionalKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: directionalKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: directionalKey) }
    }
}

/// 支持浮动选中滑块（磁吸弹簧 / 极简平滑）与鼠标 Hover 跟随的侧栏表格视图。
private final class AnimatedSidebarTableView: NSTableView {
    var motionStyle: SidebarMotionStyle = .magnetic {
        didSet {
            updateIndicatorColors()
            if selectedRow >= 0 {
                moveSelectionPill(toRow: selectedRow, animated: false)
            }
        }
    }

    private let selectionPillLayer = CALayer()
    private let accentBarLayer = CALayer()
    private let hoverPillLayer = CALayer()
    private var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var hasPositionedSelection = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        wantsLayer = true
        selectionPillLayer.cornerRadius = 8
        selectionPillLayer.cornerCurve = .continuous
        selectionPillLayer.zPosition = -1
        selectionPillLayer.opacity = 0

        accentBarLayer.cornerRadius = 1.5
        accentBarLayer.cornerCurve = .continuous
        selectionPillLayer.addSublayer(accentBarLayer)

        hoverPillLayer.cornerRadius = 8
        hoverPillLayer.cornerCurve = .continuous
        hoverPillLayer.zPosition = -2
        hoverPillLayer.opacity = 0

        ensureLayersAttached()
        updateIndicatorColors()
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if hoverPillLayer.superlayer !== root { root.addSublayer(hoverPillLayer) }
        if selectionPillLayer.superlayer !== root { root.addSublayer(selectionPillLayer) }
    }

    private func updateIndicatorColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            switch motionStyle {
            case .magnetic:
                selectionPillLayer.backgroundColor = UI.workbenchAccent.withAlphaComponent(isDark ? 0.17 : 0.13).cgColor
                selectionPillLayer.borderWidth = 0.75
                selectionPillLayer.borderColor = UI.workbenchAccent.withAlphaComponent(isDark ? 0.30 : 0.22).cgColor
                accentBarLayer.backgroundColor = UI.workbenchAccent.cgColor
                accentBarLayer.opacity = 1
            case .minimal:
                selectionPillLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.11 : 0.075).cgColor
                selectionPillLayer.borderWidth = 0
                selectionPillLayer.borderColor = nil
                accentBarLayer.opacity = 0
            }
            hoverPillLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.065 : 0.045).cgColor
            CATransaction.commit()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateIndicatorColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        let row = self.row(at: pt)
        updateHover(row: row)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHover(row: -1)
    }

    private func isRowSelectable(_ row: Int) -> Bool {
        guard row >= 0, row < numberOfRows else { return false }
        return delegate?.tableView?(self, shouldSelectRow: row) ?? true
    }

    private func updateHover(row: Int) {
        let validRow = (row != selectedRow && isRowSelectable(row)) ? row : -1
        guard validRow != hoveredRow else { return }
        hoveredRow = validRow
        ensureLayersAttached()

        if validRow < 0 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.14)
            hoverPillLayer.opacity = 0
            CATransaction.commit()
            return
        }

        let target = pillRect(forRow: validRow)
        let wasHidden = hoverPillLayer.opacity < 0.01
        CATransaction.begin()
        CATransaction.setDisableActions(wasHidden || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.14)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        hoverPillLayer.frame = target
        hoverPillLayer.opacity = 1
        CATransaction.commit()
    }

    private func pillRect(forRow row: Int) -> CGRect {
        rect(ofRow: row).insetBy(dx: 6, dy: 2)
    }

    private func layoutAccentBar(in pillBounds: CGRect) {
        let barHeight: CGFloat = 16
        let barY = (pillBounds.height - barHeight) / 2
        accentBarLayer.frame = CGRect(x: 4, y: barY, width: 3, height: barHeight)
    }

    func moveSelectionPill(toRow row: Int, animated: Bool) {
        ensureLayersAttached()
        guard row >= 0, row < numberOfRows else {
            selectionPillLayer.opacity = 0
            return
        }
        if hoveredRow == row { updateHover(row: -1) }
        let target = pillRect(forRow: row)
        guard target.width > 1, target.height > 1 else { return }

        let targetPos = CGPoint(x: target.midX, y: target.midY)
        let targetBounds = CGRect(origin: .zero, size: target.size)
        let shouldAnimate = animated && hasPositionedSelection && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !shouldAnimate {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionPillLayer.removeAllAnimations()
            selectionPillLayer.bounds = targetBounds
            selectionPillLayer.position = targetPos
            selectionPillLayer.opacity = 1
            layoutAccentBar(in: targetBounds)
            CATransaction.commit()
            hasPositionedSelection = true
            return
        }

        let currentPos = selectionPillLayer.presentation()?.position ?? selectionPillLayer.position
        let currentBounds = selectionPillLayer.presentation()?.bounds ?? selectionPillLayer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionPillLayer.bounds = targetBounds
        selectionPillLayer.position = targetPos
        selectionPillLayer.opacity = 1
        layoutAccentBar(in: targetBounds)
        CATransaction.commit()

        selectionPillLayer.removeAnimation(forKey: "pillMove")
        selectionPillLayer.removeAnimation(forKey: "pillBounds")
        accentBarLayer.removeAnimation(forKey: "barStretch")

        switch motionStyle {
        case .magnetic:
            let posAnim = CASpringAnimation(keyPath: "position")
            posAnim.fromValue = currentPos
            posAnim.toValue = targetPos
            posAnim.stiffness = 380
            posAnim.damping = 28
            posAnim.mass = 0.85
            posAnim.duration = posAnim.settlingDuration
            selectionPillLayer.add(posAnim, forKey: "pillMove")

            if currentBounds.size != targetBounds.size {
                let boundsAnim = CASpringAnimation(keyPath: "bounds")
                boundsAnim.fromValue = currentBounds
                boundsAnim.toValue = targetBounds
                boundsAnim.stiffness = 380
                boundsAnim.damping = 28
                boundsAnim.mass = 0.85
                boundsAnim.duration = boundsAnim.settlingDuration
                selectionPillLayer.add(boundsAnim, forKey: "pillBounds")
            }

            let stretch = CAKeyframeAnimation(keyPath: "transform.scale.y")
            stretch.values = [1.0, 1.32, 0.94, 1.0]
            stretch.keyTimes = [0, 0.35, 0.72, 1.0]
            stretch.duration = 0.28
            stretch.timingFunction = CAMediaTimingFunction(name: .easeOut)
            accentBarLayer.add(stretch, forKey: "barStretch")

        case .minimal:
            let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            let posAnim = CABasicAnimation(keyPath: "position")
            posAnim.fromValue = currentPos
            posAnim.toValue = targetPos
            posAnim.duration = 0.20
            posAnim.timingFunction = timing
            selectionPillLayer.add(posAnim, forKey: "pillMove")

            if currentBounds.size != targetBounds.size {
                let boundsAnim = CABasicAnimation(keyPath: "bounds")
                boundsAnim.fromValue = currentBounds
                boundsAnim.toValue = targetBounds
                boundsAnim.duration = 0.20
                boundsAnim.timingFunction = timing
                selectionPillLayer.add(boundsAnim, forKey: "pillBounds")
            }
        }
        hasPositionedSelection = true
    }

    override func layout() {
        super.layout()
        if selectedRow >= 0 {
            moveSelectionPill(toRow: selectedRow, animated: false)
        }
        if hoveredRow >= 0, hoveredRow != selectedRow {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverPillLayer.frame = pillRect(forRow: hoveredRow)
            CATransaction.commit()
        }
    }
}

private final class SidebarPageCellView: NSTableCellView {
    private let iconView: NSImageView
    private let titleField: NSTextField

    init(symbol: String, title: String) {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        icon.contentTintColor = UI.workbenchAccent
        icon.setAccessibilityElement(false)
        icon.wantsLayer = true
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true

        let label = UI.label(title, size: 13, weight: .medium)
        self.iconView = icon
        self.titleField = label
        super.init(frame: .zero)
        setAccessibilityLabel(title)

        let rowView = UI.hstack([icon, label], spacing: 8)
        addSubview(rowView)
        rowView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            rowView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rowView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            rowView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func applySelection(isSelected: Bool, style: SidebarMotionStyle, animated: Bool) {
        titleField.font = .systemFont(ofSize: 13, weight: isSelected ? .semibold : .regular)
        titleField.textColor = isSelected ? .labelColor : .labelColor.withAlphaComponent(0.84)
        switch style {
        case .magnetic:
            iconView.contentTintColor = isSelected ? UI.workbenchAccent : UI.workbenchAccent.withAlphaComponent(0.76)
        case .minimal:
            iconView.contentTintColor = isSelected ? UI.workbenchAccent : .secondaryLabelColor
        }

        if animated && isSelected && style == .magnetic && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let iconLayer = iconView.layer {
            let bounds = iconLayer.bounds
            if bounds.width > 0, bounds.height > 0 {
                let cx = bounds.midX
                let cy = bounds.midY
                func centeredScale(_ s: CGFloat) -> CATransform3D {
                    var t = CATransform3DIdentity
                    t = CATransform3DTranslate(t, cx, cy, 0)
                    t = CATransform3DScale(t, s, s, 1)
                    t = CATransform3DTranslate(t, -cx, -cy, 0)
                    return t
                }
                let pop = CAKeyframeAnimation(keyPath: "transform")
                pop.values = [centeredScale(0.86), centeredScale(1.12), centeredScale(1.0)].map { NSValue(caTransform3D: $0) }
                pop.keyTimes = [0, 0.55, 1.0]
                pop.duration = 0.24
                pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
                iconLayer.add(pop, forKey: "iconPop")
            }
        }
    }
}

private final class SidebarRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        // 选中高亮由 AnimatedSidebarTableView 的浮动滑块层统一绘制与动画驱动。
    }
}
