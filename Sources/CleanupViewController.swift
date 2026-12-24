import AppKit
import Darwin
import Foundation

/// 空间与缓存清理可视化工作台控制器：
/// 采用「一次全量扫描 → 顶部 4 维分类概览切换（零重扫）→ 中间分类明细勾选 → 底部固定结算栏右滑清理」的线性交互模型。
/// 完整复用 `CleanupEngine` 与 `AICleanupEngine` 的 APFS 并发扫描与安全护栏，所有删除仅移入 `~/.Trash`。
final class CleanupViewController {
    enum Category: Int, CaseIterable {
        case dailySafe = 0
        case aiSpace = 1
        case buildCold = 2
        case skills = 3

        var title: String {
            switch self {
            case .dailySafe: return L("日常安全", "Daily Safe")
            case .aiSpace: return L("AI 空间", "AI Space")
            case .buildCold: return L("构建与冷缓存", "Build & Cold")
            case .skills: return L("Skills 体检", "Skills Audit")
            }
        }

        var symbol: String {
            switch self {
            case .dailySafe: return "checkmark.shield.fill"
            case .aiSpace: return "sparkles"
            case .buildCold: return "hammer.fill"
            case .skills: return "stethoscope"
            }
        }

        var tint: NSColor {
            switch self {
            case .dailySafe: return UI.workbenchAccent
            case .aiSpace: return .systemIndigo
            case .buildCold: return .systemOrange
            case .skills: return .systemTeal
            }
        }
    }

    enum RecoveryTone {
        case safe
        case info
        case warning
        case readOnly
    }

    struct DetailEntry {
        let label: String
        let sizeBytes: UInt64
        let url: URL?
    }

    enum ExecutionKind {
        case directories([(projectName: String, root: URL, relative: String, requireGit: Bool)])
        case sessionFiles(toolName: String, files: [(url: URL, label: String, sizeBytes: UInt64)])
        case worktree(repoName: String, repoRoot: URL, path: URL)
        case ollamaOrphans([URL])
        case gradleGlobal(URL)
        case readOnly
    }

    struct CleanupItem {
        let id: String
        let category: Category
        let scope: String
        let title: String
        let subtitle: String
        let recoveryBadge: String
        let recoveryTone: RecoveryTone
        let reboundNote: String?
        let sizeBytes: UInt64
        let revealURL: URL?
        let details: [DetailEntry]
        let isCheckable: Bool
        let lockReason: String?
        let executionKind: ExecutionKind
        var isChecked: Bool
        var isExpanded: Bool = false
    }

    private let onRunLegacyHistory: () -> Void

    // 状态
    private var items: [CleanupItem] = []
    private var skillsReport = AICleanupEngine.SkillAuditReport()
    private var ollamaUnreadableManifests: [String] = []
    private var activeProtectedSessionCount = 0
    private var activeProtectedSessionBytes: UInt64 = 0
    private var activeBuildProcesses: [String] = []
    private var selectedCategory: Category = .dailySafe
    private var aiSessionDays: Int = 30
    private var buildRetentionDays: Int = 21
    private var hasScannedOnce = false
    private var isScanning = false
    private var isPartialScanning = false
    private var isCleaning = false
    private var lastScanDate: Date?
    private var lastTrashBatchURL: URL?
    private var lastCleanSummary: String?

    private let cancelLock = NSLock()
    private var scanGeneration: Int = 0
    private var cancelRequested = false

    // UI 引用
    private var pageRootView: NSView?
    private let lastScanLabel = UI.note("", size: 11.5)
    private var scanButton: ActionButton?
    private var stopButton: ActionButton?

    private let progressRow = UI.vstack([], spacing: 5)
    private let progressIndicator = NSProgressIndicator()
    private let progressLabel = UI.note("", size: 11.5)

    private var categoryTiles: [Category: CleanupCategoryTile] = [:]
    private let listStack = UI.vstack([], spacing: UI.sectionGap)
    private var checkboxMap: [String: NSButton] = [:]

    // 底部固定结算栏
    private let checkoutPrimaryLabel = UI.label(L("未选择清理项", "Nothing selected"), size: 14, weight: .semibold)
    private let checkoutBreakdownLabel = UI.note(L("勾选上方项目后向右滑动确认；所有删除均移入废纸篓可还原", "Select items above and slide to confirm; all deletions move to Trash"), size: 11.5)
    private var openTrashButton: ActionButton?
    private var selectSafeButton: ActionButton?
    private var clearSelectionButton: ActionButton?
    private var slideConfirm: SlideToConfirmView?

    init(onRunLegacyHistory: @escaping () -> Void) {
        self.onRunLegacyHistory = onRunLegacyHistory
    }

    // MARK: - 独立页面装配（顶部固定概览 + 中间可滚动明细 + 底部固定结算栏）

    func makePageView(title: String, subtitle: String) -> NSView {
        if let existing = pageRootView {
            return existing
        }

        let container = NSView()

        // 1. 顶部固定区：标题栏 + 扫描进度条（仅扫描时显示）+ 4 张可点击分类概览卡
        let topSection = UI.vstack([], spacing: 12)
        topSection.translatesAutoresizingMaskIntoConstraints = false

        let titleBlock = UI.vstack([
            UI.label(title, size: UI.titleSize, weight: .semibold),
            UI.note(subtitle),
        ], spacing: 3)
        titleBlock.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let historyBtn = ActionButton(L("历史产物", "History"), symbol: "archivebox") { [weak self] in
            self?.onRunLegacyHistory()
        }
        historyBtn.toolTip = L("盘点项目历史构建产物（脚本输出）", "Inspect historical build artifacts")

        let stopBtn = ActionButton(L("停止", "Stop"), symbol: "stop.fill") { [weak self] in
            self?.cancelCurrentScan()
        }
        stopBtn.isHidden = true
        stopButton = stopBtn

        let scanBtn = ActionButton(L("重新扫描", "Rescan"), symbol: "arrow.clockwise", style: .prominent) { [weak self] in
            self?.startFullScan()
        }
        scanBtn.toolTip = L("全量重新扫描：日常安全、AI 空间、构建与冷缓存、Skills 体检", "Rescan all 4 categories: Daily Safe, AI Space, Build & Cold, Skills Audit")
        scanButton = scanBtn

        lastScanLabel.setContentHuggingPriority(.required, for: .horizontal)
        let headerRow = UI.hstack([titleBlock, UI.spacer(), lastScanLabel, historyBtn, stopBtn, scanBtn], spacing: 8)
        topSection.addFullWidth(headerRow)

        // 真正的扫描进度条（仅在扫描进行中显示，扫完立即收起，绝不误导）
        progressIndicator.style = .bar
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 4
        progressIndicator.doubleValue = 0
        progressIndicator.controlSize = .small
        progressRow.addFullWidth(progressIndicator)
        progressRow.addFullWidth(progressLabel)
        progressRow.isHidden = true
        topSection.addFullWidth(progressRow)

        // 4 张分类汇总卡（点击仅切换下方筛选视图，绝不重新扫描）
        let tilesRow = NSStackView()
        tilesRow.orientation = .horizontal
        tilesRow.distribution = .fillEqually
        tilesRow.alignment = .top
        tilesRow.spacing = 10
        categoryTiles.removeAll()
        for category in Category.allCases {
            let tile = CleanupCategoryTile(category: category) { [weak self] picked in
                self?.switchCategory(to: picked)
            }
            categoryTiles[category] = tile
            tilesRow.addArrangedSubview(tile)
        }
        topSection.addFullWidth(tilesRow)

        // 2. 中间可滚动明细区
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false

        listStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(listStack)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            listStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            listStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: UI.pageMargin),
            listStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -UI.pageMargin),
            listStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
        ])

        // 3. 底部固定结算栏（跨分类汇总已选大小 + 右滑确认）
        let bottomSeparator = UI.separator()
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        let bottomBar = NSBox()
        bottomBar.boxType = .custom
        bottomBar.borderWidth = 0
        bottomBar.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55)
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        checkoutPrimaryLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        checkoutPrimaryLabel.lineBreakMode = .byTruncatingTail
        checkoutPrimaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkoutBreakdownLabel.lineBreakMode = .byTruncatingTail
        checkoutBreakdownLabel.maximumNumberOfLines = 2
        checkoutBreakdownLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let summaryStack = UI.vstack([checkoutPrimaryLabel, checkoutBreakdownLabel], spacing: 2)
        summaryStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let openTrash = ActionButton(L("打开废纸篓", "Open Trash"), symbol: "trash") { [weak self] in
            let target = self?.lastTrashBatchURL ?? Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
        openTrash.isHidden = true
        openTrashButton = openTrash

        let selectSafe = ActionButton(L("仅选日常安全", "Safe Only"), symbol: "checkmark.shield") { [weak self] in
            self?.selectOnlyDailySafe()
        }
        selectSafeButton = selectSafe

        let clearSel = ActionButton(L("清空", "Clear"), symbol: "xmark.circle") { [weak self] in
            self?.clearAllSelections()
        }
        clearSelectionButton = clearSel

        let slider = SlideToConfirmView(
            title: L("右滑移入废纸篓", "Slide to Trash"),
            confirmedTitle: L("正在移入废纸篓…", "Moving to Trash…"),
            width: 232
        ) { [weak self] in
            self?.executeSelectedCleanup()
        }
        slideConfirm = slider

        let bottomInner = UI.hstack([summaryStack, UI.spacer(), openTrash, selectSafe, clearSel, slider], spacing: 8)
        bottomInner.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(bottomInner)
        NSLayoutConstraint.activate([
            bottomInner.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: UI.pageMargin),
            bottomInner.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -UI.pageMargin),
            bottomInner.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 10),
            bottomInner.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor, constant: -10),
        ])

        container.addSubview(topSection)
        container.addSubview(scroll)
        container.addSubview(bottomSeparator)
        container.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            topSection.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            topSection.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: UI.pageMargin),
            topSection.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -UI.pageMargin),

            scroll.topAnchor.constraint(equalTo: topSection.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomSeparator.topAnchor),

            bottomSeparator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        pageRootView = container
        refreshTiles()
        updateCheckoutBar()
        rebuildListUI()
        return container
    }

    func scanIfNeeded() {
        guard !hasScannedOnce, !isScanning, !isCleaning else { return }
        startFullScan()
    }

    // MARK: - 分类切换（纯本地筛选，不重扫）

    private func switchCategory(to category: Category) {
        guard selectedCategory != category else { return }
        selectedCategory = category
        refreshTiles()
        rebuildListUI()
    }

    // MARK: - 全量扫描控制

    func cancelCurrentScan() {
        cancelLock.lock()
        cancelRequested = true
        cancelLock.unlock()
        progressLabel.stringValue = L("正在停止扫描…", "Stopping scan…")
    }

    private func isCancelledFor(generation: Int) -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelRequested || scanGeneration != generation
    }

    func startFullScan() {
        guard !isCleaning else { return }
        cancelLock.lock()
        scanGeneration += 1
        let gen = scanGeneration
        cancelRequested = false
        cancelLock.unlock()

        isScanning = true
        isPartialScanning = false
        lastCleanSummary = nil
        scanButton?.isEnabled = false
        stopButton?.isHidden = false
        openTrashButton?.isHidden = true
        progressRow.isHidden = false
        progressIndicator.doubleValue = 0
        progressLabel.stringValue = L("正在全量扫描 4 个维度（日常安全 / AI 空间 / 构建与冷缓存 / Skills 体检）…", "Scanning all 4 categories (Daily Safe / AI Space / Build & Cold / Skills)…")
        lastScanLabel.stringValue = L("扫描中 0/4…", "Scanning 0/4…")
        updateCheckoutBar()
        rebuildListUI()

        let sessionDays = aiSessionDays
        let buildDays = buildRetentionDays
        let configURL = ToolboxConfig.activeConfigURL
        let showHarmony = ModuleVisibility.showHarmony

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let cancelCheck: () -> Bool = { [weak self] in
                self?.isCancelledFor(generation: gen) ?? true
            }

            let group = DispatchGroup()
            let collectLock = NSLock()
            var collected: [CleanupItem] = []
            var skills = AICleanupEngine.SkillAuditReport()
            var unreadableManifests: [String] = []
            var protectedCount = 0
            var protectedBytes: UInt64 = 0
            var completedSteps = 0

            let markStepDone: (String) -> Void = { [weak self] stepName in
                collectLock.lock()
                completedSteps += 1
                let current = completedSteps
                collectLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isCancelledFor(generation: gen) else { return }
                    self.progressIndicator.doubleValue = Double(current)
                    self.lastScanLabel.stringValue = L("扫描中 \(current)/4…", "Scanning \(current)/4…")
                    self.progressLabel.stringValue = L("已完成：\(stepName)（\(current)/4）", "Done: \(stepName) (\(current)/4)")
                }
            }

            // 检测正在运行的构建守护进程（供构建与冷缓存提示）
            let runningDaemons = Self.detectRunningBuildProcesses()

            // 1. 日常安全项（默认勾选）
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    markStepDone(L("日常安全", "Daily Safe"))
                    group.leave()
                }
                let localItems = Self.scanDailySafeItems(configURL: configURL, isCancelled: cancelCheck)
                if cancelCheck() { return }
                collectLock.lock()
                collected.append(contentsOf: localItems)
                collectLock.unlock()
            }

            // 2. AI 空间（会话 + Worktree + 本地大模型与 Ollama 孤儿 Blob，均默认不勾选）
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    markStepDone(L("AI 空间", "AI Space"))
                    group.leave()
                }
                let sessionResult = Self.scanAISessionItems(days: sessionDays, isCancelled: cancelCheck)
                let worktreeItems = Self.scanWorktreeItems(configURL: configURL, isCancelled: cancelCheck)
                let modelResult = Self.scanModelItems(isCancelled: cancelCheck)
                if cancelCheck() { return }
                collectLock.lock()
                protectedCount = sessionResult.protectedCount
                protectedBytes = sessionResult.protectedBytes
                unreadableManifests = modelResult.unreadableManifests
                collected.append(contentsOf: sessionResult.items)
                collected.append(contentsOf: worktreeItems)
                collected.append(contentsOf: modelResult.items)
                collectLock.unlock()
            }

            // 3. 构建与冷缓存（过期构建中间态 + Android 配置缓存 + 鸿蒙项目缓存 + Gradle 全局构建缓存，均默认不勾选）
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    markStepDone(L("构建与冷缓存", "Build & Cold"))
                    group.leave()
                }
                let buildItems = Self.scanBuildIntermediateItems(configURL: configURL, days: buildDays, isCancelled: cancelCheck)
                let coldItems = Self.scanColdCacheItems(configURL: configURL, showHarmony: showHarmony, isCancelled: cancelCheck)
                if cancelCheck() { return }
                collectLock.lock()
                collected.append(contentsOf: buildItems)
                collected.append(contentsOf: coldItems)
                collectLock.unlock()
            }

            // 4. AI Skills 只读体检
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    markStepDone(L("Skills 体检", "Skills Audit"))
                    group.leave()
                }
                let report = AICleanupEngine.auditSkills(isCancelled: cancelCheck)
                if cancelCheck() { return }
                collectLock.lock()
                skills = report
                collectLock.unlock()
            }

            group.wait()

            let cancelled = cancelCheck()
            let sorted = Self.sortItems(collected)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.scanGeneration == gen else { return }
                self.isScanning = false
                self.scanButton?.isEnabled = true
                self.stopButton?.isHidden = true
                self.progressRow.isHidden = true

                if cancelled {
                    self.lastScanLabel.stringValue = L("已取消扫描", "Scan cancelled")
                    self.refreshTiles()
                    self.updateCheckoutBar()
                    self.rebuildListUI()
                    return
                }

                self.hasScannedOnce = true
                self.lastScanDate = Date()
                self.items = sorted
                self.skillsReport = skills
                self.ollamaUnreadableManifests = unreadableManifests
                self.activeProtectedSessionCount = protectedCount
                self.activeProtectedSessionBytes = protectedBytes
                self.activeBuildProcesses = runningDaemons
                self.updateLastScanLabel()
                self.refreshTiles()
                self.updateCheckoutBar()
                self.rebuildListUI()
            }
        }
    }

    /// 仅局部重扫 AI 历史会话（切换保留天数时调用，不打断其它分类与其它条目的勾选状态）
    private func rescanAISessionsOnly() {
        guard !isScanning, !isCleaning else { return }
        isPartialScanning = true
        let days = aiSessionDays
        let gen = scanGeneration
        rebuildListUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.scanAISessionItems(days: days, isCancelled: { [weak self] in
                self?.isCancelledFor(generation: gen) ?? true
            })
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == gen else { return }
                self.isPartialScanning = false
                self.activeProtectedSessionCount = result.protectedCount
                self.activeProtectedSessionBytes = result.protectedBytes
                self.items.removeAll { $0.id.hasPrefix("ai-session:") }
                self.items.append(contentsOf: result.items)
                self.items = Self.sortItems(self.items)
                self.refreshTiles()
                self.updateCheckoutBar()
                self.rebuildListUI()
            }
        }
    }

    /// 仅局部重扫过期项目构建中间态（切换保留天数时调用，不打断其它分类与其它条目的勾选状态）
    private func rescanBuildIntermediatesOnly() {
        guard !isScanning, !isCleaning else { return }
        isPartialScanning = true
        let days = buildRetentionDays
        let configURL = ToolboxConfig.activeConfigURL
        let gen = scanGeneration
        rebuildListUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let newItems = Self.scanBuildIntermediateItems(configURL: configURL, days: days, isCancelled: { [weak self] in
                self?.isCancelledFor(generation: gen) ?? true
            })
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == gen else { return }
                self.isPartialScanning = false
                self.items.removeAll { $0.id.hasPrefix("build:") }
                self.items.append(contentsOf: newItems)
                self.items = Self.sortItems(self.items)
                self.refreshTiles()
                self.updateCheckoutBar()
                self.rebuildListUI()
            }
        }
    }

    // MARK: - 静态并发扫描模块（复用 CleanupEngine & AICleanupEngine）

    private static func sortItems(_ list: [CleanupItem]) -> [CleanupItem] {
        list.sorted { lhs, rhs in
            if lhs.category.rawValue != rhs.category.rawValue {
                return lhs.category.rawValue < rhs.category.rawValue
            }
            if lhs.isCheckable != rhs.isCheckable {
                return lhs.isCheckable && !rhs.isCheckable
            }
            return lhs.sizeBytes > rhs.sizeBytes
        }
    }

    private static func detectRunningBuildProcesses() -> [String] {
        let out = Shell.run(URL(fileURLWithPath: "/bin/ps"), ["-eo", "comm="], timeout: 3.0).output
        var found: [String] = []
        if out.contains("GradleDaemon") { found.append("GradleDaemon") }
        if out.localizedCaseInsensitiveContains("hvigor") { found.append("Hvigor") }
        return found
    }

    private static func scanDailySafeItems(configURL: URL, isCancelled: @escaping () -> Bool) -> [CleanupItem] {
        let safeDefs = CleanupEngine.availableDailySafeItems(configURL: configURL)
        var localItems: [CleanupItem] = []

        for def in safeDefs {
            if isCancelled() { break }
            let specs: [CleanupEngine.ProjectSpec]
            let requireGit: Bool
            if def.scope == "android-logs" {
                specs = (try? CleanupEngine.configuredProjects(configURL: configURL, mode: "Cache", selected: "AndroidLogs")) ?? []
                requireGit = true
            } else {
                specs = CleanupEngine.agentCaches(scope: def.scope)
                requireGit = false
            }

            var totalBytes: UInt64 = 0
            var details: [DetailEntry] = []
            var targets: [(projectName: String, root: URL, relative: String, requireGit: Bool)] = []

            for spec in specs {
                if isCancelled() { break }
                let result = (try? CleanupEngine.scanCacheCandidates(
                    project: spec.root,
                    roots: spec.relativeRoots,
                    days: 0,
                    requireGit: requireGit,
                    snapshot: false,
                    parallel: false,
                    ctx: nil
                )) ?? ([], [])
                for c in result.0 where c.sizeBytes > 0 {
                    totalBytes &+= c.sizeBytes
                    let fullURL = spec.root.appendingPathComponent(c.relative)
                    details.append(DetailEntry(label: "\(spec.name)/\(c.relative)", sizeBytes: c.sizeBytes, url: fullURL))
                    targets.append((spec.name, spec.root, c.relative, requireGit))
                }
            }
            guard totalBytes > 0 else { continue }
            details.sort { $0.sizeBytes > $1.sizeBytes }
            let rebound = AICleanupEngine.CleanHistoryStore.reboundHint(scope: "cache:\(def.scope)", currentBytes: totalBytes)
            localItems.append(CleanupItem(
                id: "safe:\(def.scope)",
                category: .dailySafe,
                scope: "cache:\(def.scope)",
                title: def.title,
                subtitle: def.note,
                recoveryBadge: L("零构建影响", "Zero Build Impact"),
                recoveryTone: .safe,
                reboundNote: rebound,
                sizeBytes: totalBytes,
                revealURL: details.first?.url,
                details: details,
                isCheckable: true,
                lockReason: nil,
                executionKind: .directories(targets),
                isChecked: true
            ))
        }
        return localItems
    }

    private static func scanAISessionItems(
        days: Int,
        isCancelled: @escaping () -> Bool
    ) -> (items: [CleanupItem], protectedCount: Int, protectedBytes: UInt64) {
        let scan = AICleanupEngine.scanAISessions(days: days, isCancelled: isCancelled)
        if isCancelled() { return ([], 0, 0) }
        let grouped = Dictionary(grouping: scan.candidates, by: \.toolName)
        var localItems: [CleanupItem] = []
        for toolName in grouped.keys.sorted() {
            let list = (grouped[toolName] ?? []).sorted { $0.sizeBytes > $1.sizeBytes }
            let bytes = list.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
            guard bytes > 0 else { continue }
            let details = list.prefix(20).map {
                DetailEntry(label: $0.displayLabel, sizeBytes: $0.sizeBytes, url: $0.url)
            }
            let files = list.map { ($0.url, $0.displayLabel, $0.sizeBytes) }
            let rebound = AICleanupEngine.CleanHistoryStore.reboundHint(scope: "ai-sessions", currentBytes: bytes)
            localItems.append(CleanupItem(
                id: "ai-session:\(toolName)",
                category: .aiSpace,
                scope: "ai-sessions",
                title: L("\(toolName) 过期会话（\(list.count) 个）", "\(toolName) Stale Sessions (\(list.count))"),
                subtitle: L("超过 \(days) 天未修改；最近 24 小时活跃会话已强制保护", "Unmodified > \(days)d; 24h active sessions hard-protected"),
                recoveryBadge: L("废纸篓可还原", "Restorable in Trash"),
                recoveryTone: .info,
                reboundNote: rebound,
                sizeBytes: bytes,
                revealURL: list.first?.url.deletingLastPathComponent(),
                details: details,
                isCheckable: true,
                lockReason: nil,
                executionKind: .sessionFiles(toolName: toolName, files: files),
                isChecked: false
            ))
        }
        return (localItems, scan.activeProtectedCount, scan.activeProtectedBytes)
    }

    private static func scanWorktreeItems(configURL: URL, isCancelled: @escaping () -> Bool) -> [CleanupItem] {
        let worktrees = AICleanupEngine.scanWorktrees(configURL: configURL, ctx: nil, isCancelled: isCancelled)
        if isCancelled() { return [] }
        var localItems: [CleanupItem] = []
        for wt in worktrees {
            let branchLabel = wt.branch.isEmpty ? "HEAD" : wt.branch
            let lockText = wt.lockReasons.isEmpty ? nil : wt.lockReasons.joined(separator: "；")
            localItems.append(CleanupItem(
                id: "worktree:\(wt.path.path)",
                category: .aiSpace,
                scope: "ai-worktrees",
                title: L("Worktree · \(wt.repoName)（\(branchLabel)）", "Worktree · \(wt.repoName) (\(branchLabel))"),
                subtitle: wt.path.path.replacingOccurrences(of: Paths.home.path, with: "~"),
                recoveryBadge: wt.isSafeToClean ? L("可清理（保留分支）", "Safe (Keeps Branch)") : L("已安全锁定", "Locked"),
                recoveryTone: wt.isSafeToClean ? .info : .warning,
                reboundNote: nil,
                sizeBytes: wt.sizeBytes,
                revealURL: wt.path,
                details: [DetailEntry(label: wt.path.lastPathComponent, sizeBytes: wt.sizeBytes, url: wt.path)],
                isCheckable: wt.isSafeToClean,
                lockReason: lockText,
                executionKind: wt.isSafeToClean ? .worktree(repoName: wt.repoName, repoRoot: wt.repoRoot, path: wt.path) : .readOnly,
                isChecked: false
            ))
        }
        return localItems
    }

    private static func scanModelItems(isCancelled: @escaping () -> Bool) -> (items: [CleanupItem], unreadableManifests: [String]) {
        let ollamaRoot = Paths.home.appendingPathComponent(".ollama/models", isDirectory: true)
        let ollama = AICleanupEngine.auditOllamaModels(ollamaRoot: ollamaRoot, isCancelled: isCancelled)
        let others = AICleanupEngine.scanOtherLocalModels(isCancelled: isCancelled)
        if isCancelled() { return ([], []) }
        var localItems: [CleanupItem] = []

        let orphanBytes = ollama.orphanBlobs.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
        if orphanBytes > 0, ollama.unreadableManifests.isEmpty {
            let details = ollama.orphanBlobs.prefix(20).map { entry in
                DetailEntry(label: entry.url.lastPathComponent, sizeBytes: entry.sizeBytes, url: entry.url)
            }
            localItems.append(CleanupItem(
                id: "ollama:orphans",
                category: .aiSpace,
                scope: "ollama-orphans",
                title: L("Ollama 孤儿 Blob（\(ollama.orphanBlobs.count) 个）", "Ollama Orphan Blobs (\(ollama.orphanBlobs.count))"),
                subtitle: L("零 Manifest 引用的残留层文件，清理不影响任何已安装模型", "Zero-reference orphan blobs; keeps all installed models intact"),
                recoveryBadge: L("安全回收", "Safe Reclaim"),
                recoveryTone: .safe,
                reboundNote: nil,
                sizeBytes: orphanBytes,
                revealURL: ollama.orphanBlobs.first?.url.deletingLastPathComponent(),
                details: details,
                isCheckable: true,
                lockReason: nil,
                executionKind: .ollamaOrphans(ollama.orphanBlobs.map(\.url)),
                isChecked: false
            ))
        }

        let totalOllamaBytes = ollama.models.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
        if totalOllamaBytes > 0 {
            let details = ollama.models.prefix(15).map {
                DetailEntry(label: $0.name, sizeBytes: $0.sizeBytes, url: ollamaRoot)
            }
            localItems.append(CleanupItem(
                id: "models:ollama-ledger",
                category: .aiSpace,
                scope: "models-ledger",
                title: L("Ollama 已安装模型（\(ollama.models.count) 个）", "Ollama Installed Models (\(ollama.models.count))"),
                subtitle: L("只读占用台账；如需卸载请使用 `ollama rm <model>`", "Read-only ledger; use `ollama rm <model>` to uninstall"),
                recoveryBadge: L("只读台账", "Read-Only"),
                recoveryTone: .readOnly,
                reboundNote: nil,
                sizeBytes: totalOllamaBytes,
                revealURL: ollamaRoot,
                details: details,
                isCheckable: false,
                lockReason: nil,
                executionKind: .readOnly,
                isChecked: false
            ))
        }

        let groupedOthers = Dictionary(grouping: others, by: \.store)
        for store in groupedOthers.keys.sorted() {
            let list = (groupedOthers[store] ?? []).sorted { $0.sizeBytes > $1.sizeBytes }
            let bytes = list.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
            guard bytes > 0 else { continue }
            let details = list.prefix(15).map { DetailEntry(label: $0.name, sizeBytes: $0.sizeBytes, url: nil) }
            localItems.append(CleanupItem(
                id: "models:other:\(store)",
                category: .aiSpace,
                scope: "models-ledger",
                title: L("\(store) 本地模型（\(list.count) 个）", "\(store) Local Models (\(list.count))"),
                subtitle: L("只读占用台账；避免误删本地大模型权重，请按需在对应工具中管理", "Read-only ledger; manage model weights in the corresponding tool"),
                recoveryBadge: L("只读台账", "Read-Only"),
                recoveryTone: .readOnly,
                reboundNote: nil,
                sizeBytes: bytes,
                revealURL: nil,
                details: details,
                isCheckable: false,
                lockReason: nil,
                executionKind: .readOnly,
                isChecked: false
            ))
        }

        return (localItems, ollama.unreadableManifests)
    }

    private static func scanBuildIntermediateItems(
        configURL: URL,
        days: Int,
        isCancelled: @escaping () -> Bool
    ) -> [CleanupItem] {
        let specs = (try? CleanupEngine.configuredProjects(configURL: configURL, mode: "Build", selected: "All")) ?? []
        var localItems: [CleanupItem] = []

        for spec in specs {
            if isCancelled() { break }
            let result = (try? CleanupEngine.scanCacheCandidates(
                project: spec.root,
                roots: spec.relativeRoots,
                days: days,
                requireGit: true,
                snapshot: false,
                parallel: false,
                ctx: nil
            )) ?? ([], [])
            var bytes: UInt64 = 0
            var details: [DetailEntry] = []
            var targets: [(projectName: String, root: URL, relative: String, requireGit: Bool)] = []
            for c in result.0 where c.sizeBytes > 0 {
                bytes &+= c.sizeBytes
                details.append(DetailEntry(label: c.relative, sizeBytes: c.sizeBytes, url: spec.root.appendingPathComponent(c.relative)))
                targets.append((spec.name, spec.root, c.relative, true))
            }
            guard bytes > 0 else { continue }
            details.sort { $0.sizeBytes > $1.sizeBytes }
            let subtitle = days == 0
                ? L("全部中间态（含活跃模块）；不重下三方依赖，但下次触发全量冷构建", "All intermediates incl. active modules; keeps dependencies, triggers cold build")
                : L("仅超过 \(days) 天未改动的模块中间态；不重下依赖，保护活跃增量编译", "Modules unmodified > \(days)d; keeps dependencies & active incremental caches")
            localItems.append(CleanupItem(
                id: "build:\(spec.name)",
                category: .buildCold,
                scope: "build:\(spec.name)",
                title: L("\(spec.name) 构建中间态（\(targets.count) 处）", "\(spec.name) Build Intermediates (\(targets.count))"),
                subtitle: subtitle,
                recoveryBadge: days == 0 ? L("触发冷构建", "Cold Build") : L("仅清过期模块", "Stale Only"),
                recoveryTone: days == 0 ? .warning : .info,
                reboundNote: nil,
                sizeBytes: bytes,
                revealURL: details.first?.url,
                details: details,
                isCheckable: true,
                lockReason: nil,
                executionKind: .directories(targets),
                isChecked: false
            ))
        }
        return localItems
    }

    private static func scanColdCacheItems(
        configURL: URL,
        showHarmony: Bool,
        isCancelled: @escaping () -> Bool
    ) -> [CleanupItem] {
        var localItems: [CleanupItem] = []

        let coldDefs: [(scope: String, selected: String, title: String, note: String, isHarmony: Bool)] = [
            (
                "android-config",
                "AndroidConfig",
                L("Android 配置缓存", "Android Configuration Cache"),
                L(".gradle/configuration-cache；不重下三方依赖，但下次编译需重新配置任务（约慢十几秒至一分钟）", ".gradle/configuration-cache; keeps dependencies, re-runs Gradle config phase next build"),
                false
            ),
            (
                "harmony",
                "Harmony",
                L("鸿蒙项目构建缓存", "HarmonyOS Project Caches"),
                L(".hvigor/cache 与 project_caches；绝不碰 oh_modules 依赖，但下次构建退化为冷构建", ".hvigor/cache & project_caches; keeps oh_modules, triggers cold build"),
                true
            ),
        ]

        for def in coldDefs {
            if isCancelled() { break }
            if def.isHarmony, !showHarmony { continue }
            let specs = (try? CleanupEngine.configuredProjects(configURL: configURL, mode: "Cache", selected: def.selected)) ?? []
            var bytes: UInt64 = 0
            var details: [DetailEntry] = []
            var targets: [(projectName: String, root: URL, relative: String, requireGit: Bool)] = []
            for spec in specs {
                let result = (try? CleanupEngine.scanCacheCandidates(
                    project: spec.root,
                    roots: spec.relativeRoots,
                    days: 0,
                    requireGit: true,
                    snapshot: false,
                    parallel: false,
                    ctx: nil
                )) ?? ([], [])
                for c in result.0 where c.sizeBytes > 0 {
                    bytes &+= c.sizeBytes
                    details.append(DetailEntry(label: "\(spec.name)/\(c.relative)", sizeBytes: c.sizeBytes, url: spec.root.appendingPathComponent(c.relative)))
                    targets.append((spec.name, spec.root, c.relative, true))
                }
            }
            guard bytes > 0 else { continue }
            let rebound = AICleanupEngine.CleanHistoryStore.reboundHint(scope: "cache:\(def.scope)", currentBytes: bytes)
            localItems.append(CleanupItem(
                id: "cold:\(def.scope)",
                category: .buildCold,
                scope: "cache:\(def.scope)",
                title: def.title,
                subtitle: def.note,
                recoveryBadge: L("触发冷构建 · 不重下依赖", "Cold Build · Keeps Deps"),
                recoveryTone: .warning,
                reboundNote: rebound,
                sizeBytes: bytes,
                revealURL: details.first?.url,
                details: details,
                isCheckable: true,
                lockReason: nil,
                executionKind: .directories(targets),
                isChecked: false
            ))
        }

        // Gradle 全局构建缓存（尊重 GRADLE_USER_HOME，仅清 caches/build-cache-1，绝不碰 modules-2 与 wrapper）
        let envGradle = ProcessInfo.processInfo.environment["GRADLE_USER_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gradleHomeURL = envGradle.isEmpty
            ? Paths.home.appendingPathComponent(".gradle", isDirectory: true)
            : URL(fileURLWithPath: envGradle, isDirectory: true)
        let gradleCache = gradleHomeURL.appendingPathComponent("caches/build-cache-1", isDirectory: true)
        if !isCancelled(), CleanupEngine.isNonSymlinkDirectory(gradleCache) {
            let bytes = CleanupEngine.diskUsageBytes(at: gradleCache.path, isCancelled: isCancelled)
            if bytes > 0 {
                let displayPath = gradleCache.path.replacingOccurrences(of: Paths.home.path, with: "~")
                localItems.append(CleanupItem(
                    id: "cold:gradle-global",
                    category: .buildCold,
                    scope: "gradle-global",
                    title: L("Gradle 全局构建缓存（build-cache-1）", "Gradle Global Build Cache (build-cache-1)"),
                    subtitle: L("仅清任务产物缓存 \(displayPath)；保留 modules-2 三方依赖与 wrapper，绝不重下依赖，但下次切分支编译会变慢", "Task cache only (\(displayPath)); keeps modules-2 jars & wrapper, never re-downloads deps"),
                    recoveryBadge: L("触发冷构建 · 不重下依赖", "Cold Build · Keeps Deps"),
                    recoveryTone: .warning,
                    reboundNote: AICleanupEngine.CleanHistoryStore.reboundHint(scope: "gradle-global", currentBytes: bytes),
                    sizeBytes: bytes,
                    revealURL: gradleCache,
                    details: [DetailEntry(label: displayPath, sizeBytes: bytes, url: gradleCache)],
                    isCheckable: true,
                    lockReason: nil,
                    executionKind: .gradleGlobal(gradleCache),
                    isChecked: false
                ))
            }
        }

        return localItems
    }

    // MARK: - 快捷勾选与顶部概览 / 底部结算栏同步

    private func selectOnlyDailySafe() {
        for i in items.indices {
            items[i].isChecked = items[i].isCheckable && items[i].category == .dailySafe
        }
        syncCheckboxesFromModel()
        refreshTiles()
        updateCheckoutBar()
    }

    private func clearAllSelections() {
        for i in items.indices {
            items[i].isChecked = false
        }
        syncCheckboxesFromModel()
        refreshTiles()
        updateCheckoutBar()
    }

    private func syncCheckboxesFromModel() {
        for item in items {
            if let btn = checkboxMap[item.id] {
                btn.state = item.isChecked ? .on : .off
            }
        }
    }

    private func updateLastScanLabel() {
        guard let date = lastScanDate else {
            lastScanLabel.stringValue = ""
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastScanLabel.stringValue = L("上次扫描 \(formatter.string(from: date))", "Scanned \(formatter.string(from: date))")
    }

    private func refreshTiles() {
        for category in Category.allCases {
            guard let tile = categoryTiles[category] else { continue }
            let isSelectedTab = (selectedCategory == category)

            if category == .skills {
                let totalSkills = skillsReport.rootSummaries.reduce(0) { $0 + $1.count }
                let issues = skillsReport.brokenSymlinks.count + skillsReport.divergedDuplicates.count
                let primary: String
                let secondary: String
                let secondaryHighlight: NSColor
                if !hasScannedOnce {
                    primary = isScanning ? L("扫描中…", "Scanning…") : L("待扫描", "Pending")
                    secondary = L("只读体检", "Read-only")
                    secondaryHighlight = .secondaryLabelColor
                } else if totalSkills == 0 {
                    primary = L("未发现", "None")
                    secondary = L("只读 · 0 个技能", "Read-only · 0 skills")
                    secondaryHighlight = .secondaryLabelColor
                } else if issues > 0 {
                    primary = L("\(totalSkills) 个技能", "\(totalSkills) skills")
                    secondary = L("只读 · \(issues) 处异常", "Read-only · \(issues) issues")
                    secondaryHighlight = .systemOrange
                } else {
                    primary = L("\(totalSkills) 个技能", "\(totalSkills) skills")
                    secondary = L("只读 · 状态健康", "Read-only · Healthy")
                    secondaryHighlight = .systemGreen
                }
                tile.configure(
                    primaryText: primary,
                    secondaryText: secondary,
                    secondaryColor: secondaryHighlight,
                    isActive: isSelectedTab
                )
            } else {
                let catItems = items.filter { $0.category == category }
                let cleanableItems = catItems.filter(\.isCheckable)
                let totalBytes = catItems.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
                let checkedItems = cleanableItems.filter(\.isChecked)
                let checkedBytes = checkedItems.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }

                let primary: String
                let secondary: String
                let secondaryColor: NSColor
                if !hasScannedOnce {
                    primary = isScanning ? L("扫描中…", "Scanning…") : L("待扫描", "Pending")
                    secondary = L("点击查看", "Click to view")
                    secondaryColor = .secondaryLabelColor
                } else if catItems.isEmpty {
                    primary = "0 B"
                    secondary = L("暂无待清理项", "Clean")
                    secondaryColor = .secondaryLabelColor
                } else {
                    primary = CleanupEngine.formatSize(totalBytes)
                    if checkedBytes > 0 {
                        secondary = L("已选 \(CleanupEngine.formatSize(checkedBytes))（\(checkedItems.count) 项）", "Selected \(CleanupEngine.formatSize(checkedBytes)) (\(checkedItems.count))")
                        secondaryColor = category.tint
                    } else if cleanableItems.isEmpty {
                        secondary = L("共 \(catItems.count) 项 · 只读/锁定", "\(catItems.count) read-only/locked")
                        secondaryColor = .secondaryLabelColor
                    } else {
                        secondary = L("共 \(catItems.count) 项 · 未选", "\(catItems.count) items · None selected")
                        secondaryColor = .secondaryLabelColor
                    }
                }
                tile.configure(
                    primaryText: primary,
                    secondaryText: secondary,
                    secondaryColor: secondaryColor,
                    isActive: isSelectedTab
                )
            }
        }
    }

    private func updateCheckoutBar() {
        let checked = items.filter { $0.isCheckable && $0.isChecked }
        let selectedBytes = checked.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }

        // 按分类拆解跨分类已选清单，杜绝“切了 Tab 不知道还勾着什么”
        var breakdownParts: [String] = []
        for cat in [Category.dailySafe, .aiSpace, .buildCold] {
            let sub = checked.filter { $0.category == cat }
            guard !sub.isEmpty else { continue }
            let subBytes = sub.reduce(0 as UInt64) { $0 &+ $1.sizeBytes }
            breakdownParts.append("\(cat.title) \(sub.count) 项 (\(CleanupEngine.formatSize(subBytes)))")
        }

        if isCleaning {
            checkoutPrimaryLabel.textColor = .labelColor
            checkoutPrimaryLabel.stringValue = L("正在移入废纸篓…", "Moving to Trash…")
            checkoutBreakdownLabel.stringValue = L("逐项安全复核中，请稍候", "Re-verifying safety checks before moving to Trash")
        } else if isScanning {
            checkoutPrimaryLabel.textColor = .labelColor
            checkoutPrimaryLabel.stringValue = L("正在全量扫描本机空间…", "Scanning local space…")
            checkoutBreakdownLabel.stringValue = L("扫完后可切换上方 4 张分类卡查看明细，切换分类不会重扫", "Switch the 4 category cards above to review results without rescanning")
        } else if let summary = lastCleanSummary, checked.isEmpty {
            checkoutPrimaryLabel.textColor = .systemGreen
            checkoutPrimaryLabel.stringValue = summary
            checkoutBreakdownLabel.stringValue = L("已安全移入废纸篓，随时可还原；勾选其它项可继续清理", "Moved to Trash safely; select more items to continue")
        } else if checked.isEmpty {
            checkoutPrimaryLabel.textColor = .labelColor
            checkoutPrimaryLabel.stringValue = L("待移入废纸篓：0 B", "Ready to Trash: 0 B")
            checkoutBreakdownLabel.stringValue = L("当前未勾选任何清理项；勾选上方条目后即可右滑确认", "No items selected; check items above to enable slide-to-clean")
        } else {
            checkoutPrimaryLabel.textColor = .labelColor
            checkoutPrimaryLabel.stringValue = L(
                "待移入废纸篓：\(CleanupEngine.formatSize(selectedBytes))（共 \(checked.count) 项）",
                "Ready to Trash: \(CleanupEngine.formatSize(selectedBytes)) (\(checked.count) items)"
            )
            checkoutBreakdownLabel.stringValue = breakdownParts.joined(separator: "  +  ")
        }

        let hasAnySafe = items.contains { $0.isCheckable && $0.category == .dailySafe }
        selectSafeButton?.isEnabled = !isScanning && !isCleaning && hasAnySafe
        clearSelectionButton?.isEnabled = !isScanning && !isCleaning && !checked.isEmpty
        slideConfirm?.isHidden = isScanning || isCleaning || checked.isEmpty
    }

    // MARK: - 中间明细列表渲染（仅展示当前选中的分类）

    private func rebuildListUI() {
        checkboxMap.removeAll()
        listStack.arrangedSubviews.forEach {
            listStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        if isScanning && !hasScannedOnce {
            let loadingCard = Card(spacing: 8)
            loadingCard.addFullWidth(UI.cardHeader(
                symbol: "magnifyingglass",
                title: L("正在全量扫描本机空间…", "Scanning local space…"),
                detail: L("使用 APFS 并发扫描，完成后点击上方 4 张分类卡可秒切视图，无需重复扫描。", "Concurrent APFS scan; switch the 4 category cards afterward with zero rescanning.")
            ))
            listStack.addFullWidth(loadingCard)
            return
        }

        if selectedCategory == .skills {
            listStack.addFullWidth(makeSkillsAuditCard())
            return
        }

        let catItems = items.filter { $0.category == selectedCategory }
        switch selectedCategory {
        case .dailySafe:
            listStack.addFullWidth(makeSectionCard(
                category: .dailySafe,
                title: L("日常安全缓存（零构建影响 · 默认勾选）", "Daily Safe Caches (Zero Build Impact · Selected by Default)"),
                detail: L("仅清理各 IDE / AI CLI 日志与可再生缓存，绝不触碰三方依赖库、配置缓存、登录凭据与活跃会话。", "Regenerable IDE & AI CLI caches only; never touches dependencies, config caches, credentials, or active sessions."),
                items: catItems
            ))

        case .aiSpace:
            listStack.addFullWidth(makeSectionCard(
                category: .aiSpace,
                title: L("AI 空间专项（默认不勾选 · 移入废纸篓）", "AI Workspace (Unchecked by Default · Move to Trash)"),
                detail: L("包含过期 AI 会话、Agent Git Worktree 与本地大模型台账；24h 活跃会话与脏 Worktree 自动锁定。", "Stale AI sessions, agent git worktrees & local LLM ledger; 24h active sessions & dirty worktrees auto-locked."),
                items: catItems
            ))

        case .buildCold:
            listStack.addFullWidth(makeSectionCard(
                category: .buildCold,
                title: L("构建与冷缓存（不会重下三方依赖 · 默认不勾选）", "Build & Cold Caches (Never Re-downloads Dependencies · Unchecked)"),
                detail: L("已保护 ~/.gradle/caches/modules-2、wrapper 与 oh_modules，不会重新下载三方依赖；但清理后下次编译会退化为冷构建/冷配置，建议仅在磁盘紧张时勾选。", "Protects modules-2, wrapper & oh_modules so dependencies are never re-downloaded, but triggers a cold build next time."),
                items: catItems
            ))

        case .skills:
            break
        }
    }

    private func makeSectionCard(category: Category, title: String, detail: String, items: [CleanupItem]) -> Card {
        let card = Card(spacing: 8)
        let header = UI.cardHeader(symbol: category.symbol, title: title, detail: detail)

        if category == .aiSpace {
            let retentionPicker = MagneticSegmentedControl(
                labels: [L("超过 7 天", "> 7d"), L("超过 30 天", "> 30d"), L("超过 90 天", "> 90d")],
                selected: [7, 30, 90].firstIndex(of: aiSessionDays) ?? 1
            ) { [weak self] idx in
                guard let self else { return }
                let days = [7, 30, 90][max(0, min(idx, 2))]
                guard days != self.aiSessionDays else { return }
                self.aiSessionDays = days
                self.rescanAISessionsOnly()
            }
            retentionPicker.selectedSegmentBezelColor = UI.workbenchAccent
            card.addFullWidth(UI.hstack([header, UI.spacer(), retentionPicker], spacing: 8))
        } else if category == .buildCold {
            let buildPicker = MagneticSegmentedControl(
                labels: [L("全部（冷构建）", "All (Cold)"), L("超过 7 天", "> 7d"), L("超过 21 天", "> 21d")],
                selected: [0, 7, 21].firstIndex(of: buildRetentionDays) ?? 2
            ) { [weak self] idx in
                guard let self else { return }
                let days = [0, 7, 21][max(0, min(idx, 2))]
                guard days != self.buildRetentionDays else { return }
                self.buildRetentionDays = days
                self.rescanBuildIntermediatesOnly()
            }
            buildPicker.selectedSegmentBezelColor = UI.workbenchAccent
            card.addFullWidth(UI.hstack([header, UI.spacer(), buildPicker], spacing: 8))
        } else {
            card.addFullWidth(header)
        }

        if isPartialScanning {
            let updating = UI.note(L("正在按新阈值局部刷新当前分类，其它分类的勾选保持不变…", "Refreshing this category with new retention threshold; other selections preserved…"), size: 11.5)
            updating.textColor = UI.workbenchAccent
            card.addFullWidth(updating)
        }

        if category == .aiSpace && activeProtectedSessionCount > 0 {
            card.addFullWidth(UI.note(
                L("🛡 已自动保护最近 24 小时活跃会话：\(activeProtectedSessionCount) 个（\(CleanupEngine.formatSize(activeProtectedSessionBytes))），不会出现在可清理列表中。",
                  "🛡 Hard-protected \(activeProtectedSessionCount) active sessions within 24h (\(CleanupEngine.formatSize(activeProtectedSessionBytes)))."),
                size: 11.5
            ))
        }

        if category == .aiSpace && !ollamaUnreadableManifests.isEmpty {
            let warn = UI.note(
                L("⚠️ 检测到 \(ollamaUnreadableManifests.count) 个损坏或不可读的 Ollama Manifest，已触发 Fail-Closed 保护，自动跳过孤儿 Blob 回收。",
                  "⚠️ \(ollamaUnreadableManifests.count) unreadable Ollama manifest(s) detected; Fail-Closed protection disabled orphan blob reclaim."),
                size: 11.5
            )
            warn.textColor = .systemOrange
            card.addFullWidth(warn)
        }

        if category == .buildCold && !activeBuildProcesses.isEmpty {
            let warn = UI.note(
                L("⚠️ 检测到 \(activeBuildProcesses.joined(separator: " / ")) 正在运行，建议等当前编译结束后再清理构建缓存。",
                  "⚠️ Detected active \(activeBuildProcesses.joined(separator: " / ")) process; wait for builds to finish before cleaning."),
                size: 11.5
            )
            warn.textColor = .systemOrange
            card.addFullWidth(warn)
        }

        if items.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.note(L("本机此分类下暂无可清理项。", "No cleanable items found in this category.")))
            return card
        }

        for item in items {
            card.addFullWidth(UI.separator())
            card.addFullWidth(makeItemRow(item))
        }
        return card
    }

    private func makeItemRow(_ item: CleanupItem) -> NSView {
        let container = UI.vstack([], spacing: 6)

        let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        checkbox.state = item.isChecked ? .on : .off
        checkbox.isEnabled = item.isCheckable && !isScanning && !isCleaning
        if !item.isCheckable && item.lockReason == nil {
            checkbox.isHidden = true
        }
        checkbox.onClick { [weak self] btn in
            guard let self, let idx = self.items.firstIndex(where: { $0.id == item.id }) else { return }
            self.items[idx].isChecked = (btn.state == .on)
            self.refreshTiles()
            self.updateCheckoutBar()
        }
        checkboxMap[item.id] = checkbox

        let titleLabel = UI.label(item.title, size: 13, weight: .medium)
        let badge = makeTagPill(text: item.recoveryBadge, tone: item.recoveryTone)
        let titleLine = UI.hstack([titleLabel, badge, UI.spacer()], spacing: 6)

        var infoLines: [NSView] = [titleLine, UI.note(item.subtitle, size: 11.5)]
        if let lock = item.lockReason {
            let lockNote = UI.note(L("🔒 锁定原因：\(lock)", "🔒 Locked: \(lock)"), size: 11)
            lockNote.textColor = .systemOrange
            infoLines.append(lockNote)
        }
        if let rebound = item.reboundNote {
            let reboundLabel = UI.note("↻ \(rebound)", size: 11)
            reboundLabel.textColor = .systemOrange
            infoLines.append(reboundLabel)
        }
        let infoStack = UI.vstack(infoLines, spacing: 2)
        infoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let sizeLabel = UI.label(CleanupEngine.formatSize(item.sizeBytes), size: 13, weight: .semibold)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)

        var trailing: [NSView] = [sizeLabel]

        if !item.details.isEmpty {
            let expandTitle = item.isExpanded ? L("收起", "Hide") : L("明细 (\(item.details.count))", "Details (\(item.details.count))")
            let expandBtn = ActionButton(expandTitle, symbol: item.isExpanded ? "chevron.up" : "chevron.down") { [weak self] in
                guard let self, let idx = self.items.firstIndex(where: { $0.id == item.id }) else { return }
                self.items[idx].isExpanded.toggle()
                self.rebuildListUI()
            }
            trailing.append(expandBtn)
        }

        if let revealURL = item.revealURL {
            let finderBtn = ActionButton(L("定位", "Reveal"), symbol: "folder", style: .icon) {
                NSWorkspace.shared.activateFileViewerSelecting([revealURL])
            }
            finderBtn.toolTip = L("在 Finder 中定位", "Reveal in Finder")
            trailing.append(finderBtn)
        }

        let leadingViews: [NSView] = checkbox.isHidden ? [infoStack] : [checkbox, infoStack]
        let mainRow = UI.hstack(leadingViews + [UI.spacer()] + trailing, spacing: 8)
        container.addFullWidth(mainRow)

        if item.isExpanded && !item.details.isEmpty {
            let detailBox = UI.vstack([], spacing: 4)
            detailBox.edgeInsets = NSEdgeInsets(top: 4, left: 26, bottom: 2, right: 4)
            for entry in item.details.prefix(15) {
                let dSize = UI.label(CleanupEngine.formatSize(entry.sizeBytes), size: 11, weight: .medium, color: .secondaryLabelColor)
                dSize.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
                dSize.setContentHuggingPriority(.required, for: .horizontal)

                let dPath = UI.note(entry.label, size: 11)
                dPath.lineBreakMode = .byTruncatingMiddle
                dPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                var rowViews: [NSView] = [dPath, UI.spacer(), dSize]
                if let url = entry.url {
                    let reveal = ActionButton("", symbol: "arrow.up.forward.square", style: .icon) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    reveal.toolTip = L("在 Finder 中显示", "Reveal in Finder")
                    rowViews.append(reveal)
                }
                detailBox.addFullWidth(UI.hstack(rowViews, spacing: 8))
            }
            if item.details.count > 15 {
                detailBox.addFullWidth(UI.note(L("… 其余 \(item.details.count - 15) 项已折叠", "… \(item.details.count - 15) more items"), size: 11))
            }
            container.addFullWidth(detailBox)
        }

        return container
    }

    private func makeSkillsAuditCard() -> Card {
        let card = Card(spacing: 8)
        card.addFullWidth(UI.cardHeader(
            symbol: "stethoscope",
            title: L("AI Skills 目录只读体检（不参与清理）", "AI Skills Directory Audit (Read-Only)"),
            detail: L("汇总 ~/.agents、Claude、Codex、Gemini、OpenCode、Cursor 技能分布，标出失效软链与内容分叉副本。", "Audits ~/.agents, Claude, Codex, Gemini, OpenCode & Cursor skills for broken symlinks & diverged duplicates.")
        ))

        if skillsReport.rootSummaries.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.note(L("未在本机常见路径发现 AI Skills 目录。", "No AI Skills directories found on this Mac.")))
            return card
        }

        for dir in skillsReport.rootSummaries {
            card.addFullWidth(UI.separator())
            let url = URL(fileURLWithPath: (dir.path as NSString).expandingTildeInPath)
            let reveal = ActionButton(L("定位", "Reveal"), symbol: "folder", style: .icon) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            reveal.toolTip = L("在 Finder 中打开", "Reveal in Finder")
            card.addFullWidth(UI.hstack([
                UI.vstack([
                    UI.label("\(dir.toolName)  ·  \(dir.count) " + L("个技能", "skills"), size: 13, weight: .medium),
                    UI.note(dir.path, size: 11),
                ], spacing: 2),
                UI.spacer(),
                UI.label(CleanupEngine.formatSize(dir.bytes), size: 12.5, weight: .semibold),
                reveal,
            ], spacing: 8))
        }

        if !skillsReport.brokenSymlinks.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.label(L("⚠️ 失效软链（\(skillsReport.brokenSymlinks.count) 个）", "⚠️ Broken Symlinks (\(skillsReport.brokenSymlinks.count))"), size: 12.5, weight: .semibold, color: .systemOrange))
            for item in skillsReport.brokenSymlinks.prefix(10) {
                card.addFullWidth(UI.note("• [\(item.toolName)] \(item.name) — \(item.path)", size: 11))
            }
        }

        if !skillsReport.divergedDuplicates.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.label(L("⚠️ 内容已分叉的同名技能（\(skillsReport.divergedDuplicates.count) 组）", "⚠️ Diverged Duplicate Skills (\(skillsReport.divergedDuplicates.count))"), size: 12.5, weight: .semibold, color: .systemOrange))
            for item in skillsReport.divergedDuplicates.prefix(10) {
                card.addFullWidth(UI.note("• \(item.name)：\(item.locations.joined(separator: " | "))", size: 11))
            }
        }

        if !skillsReport.identicalDuplicates.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.label(L("ℹ️ 内容一致的重复副本（\(skillsReport.identicalDuplicates.count) 组）", "ℹ️ Identical Duplicate Copies (\(skillsReport.identicalDuplicates.count))"), size: 12.5, weight: .medium, color: .secondaryLabelColor))
            for item in skillsReport.identicalDuplicates.prefix(8) {
                card.addFullWidth(UI.note("• \(item.name)：\(item.locations.joined(separator: " | "))", size: 11))
            }
        }

        if skillsReport.brokenSymlinks.isEmpty && skillsReport.divergedDuplicates.isEmpty {
            card.addFullWidth(UI.separator())
            card.addFullWidth(UI.label(L("✓ 所有 Skills 目录健康，无失效软链或分叉副本。", "✓ All Skills directories look healthy with no broken links or diverged copies."), size: 12, weight: .medium, color: .systemGreen))
        }

        return card
    }

    private func makeTagPill(text: String, tone: RecoveryTone) -> NSView {
        let pill = NSBox()
        pill.boxType = .custom
        pill.borderWidth = 0
        pill.cornerRadius = 5
        pill.contentViewMargins = .zero

        let (bg, fg): (NSColor, NSColor) = {
            switch tone {
            case .safe: return (NSColor.systemGreen.withAlphaComponent(0.14), .systemGreen)
            case .info: return (UI.workbenchAccent.withAlphaComponent(0.14), UI.workbenchAccent)
            case .warning: return (NSColor.systemOrange.withAlphaComponent(0.15), .systemOrange)
            case .readOnly: return (NSColor.secondaryLabelColor.withAlphaComponent(0.12), .secondaryLabelColor)
            }
        }()
        pill.fillColor = bg

        let label = UI.label(text, size: 10.5, weight: .medium, color: fg)
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
        ])
        return pill
    }

    // MARK: - 执行已勾选清理（仅移入废纸篓 + 二次安全校验）

    private func executeSelectedCleanup() {
        let targets = items.filter { $0.isCheckable && $0.isChecked }
        guard !targets.isEmpty, !isCleaning else {
            slideConfirm?.reset()
            return
        }

        isCleaning = true
        lastCleanSummary = nil
        scanButton?.isEnabled = false
        updateCheckoutBar()
        rebuildListUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let trash = Paths.home.appendingPathComponent(".Trash", isDirectory: true)
            guard let batch = try? CleanupEngine.createTempDirectory(prefix: "开发工具箱清理.", in: trash) else {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isCleaning = false
                    self.scanButton?.isEnabled = true
                    self.slideConfirm?.reset()
                    self.updateCheckoutBar()
                    ToastCenter.shared.show(L("无法访问废纸篓", "Trash unavailable"), style: .error)
                }
                return
            }

            let fm = FileManager.default
            let gitURL = URL(fileURLWithPath: "/usr/bin/git")
            let activeCutoff = Date().addingTimeInterval(-AICleanupEngine.activeSessionProtectionSeconds)
            var totalMovedBytes: UInt64 = 0
            var totalMovedItems = 0
            var skippedNotes: [String] = []
            var touchedWorktreeRepos = Set<URL>()

            for item in targets {
                var itemMovedBytes: UInt64 = 0
                var itemMovedCount = 0

                switch item.executionKind {
                case .directories(let dirs):
                    for d in dirs {
                        let source = d.root.appendingPathComponent(d.relative)
                        guard AICleanupEngine.isSafeUserTarget(source),
                              !CleanupEngine.hasSymlinkInChain(source),
                              CleanupEngine.isRealDirectory(source) else { continue }
                        if d.requireGit {
                            let ignored = Shell.run(gitURL, ["-C", d.root.path, "check-ignore", "-q", d.relative], timeout: 5.0).status == 0
                            if !ignored {
                                skippedNotes.append("\(d.projectName)/\(d.relative)（未匹配 gitignore）")
                                continue
                            }
                        }
                        let size = CleanupEngine.diskUsageBytes(at: source.path)
                        var dest = batch.appendingPathComponent(d.projectName).appendingPathComponent(d.relative)
                        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if fm.fileExists(atPath: dest.path) {
                            dest = dest.deletingLastPathComponent().appendingPathComponent("\(dest.lastPathComponent)-\(UUID().uuidString.prefix(4))")
                        }
                        if AICleanupEngine.movePathToTrashDestination(from: source, to: dest) {
                            itemMovedCount += 1
                            itemMovedBytes &+= size
                        } else {
                            skippedNotes.append(d.relative)
                        }
                    }

                case .sessionFiles(let toolName, let files):
                    for f in files {
                        guard AICleanupEngine.isSafeUserTarget(f.url) else { continue }
                        var st = stat()
                        guard lstat(f.url.path, &st) == 0 else { continue }
                        let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                        if mtime >= activeCutoff {
                            skippedNotes.append("\(f.label)（变为24h活跃）")
                            continue
                        }
                        var dest = batch.appendingPathComponent("AI-会话").appendingPathComponent(toolName).appendingPathComponent(f.label)
                        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if fm.fileExists(atPath: dest.path) {
                            dest = dest.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString.prefix(4))-\(dest.lastPathComponent)")
                        }
                        if AICleanupEngine.movePathToTrashDestination(from: f.url, to: dest) {
                            itemMovedCount += 1
                            itemMovedBytes &+= f.sizeBytes
                        }
                    }

                case .worktree(let repoName, let repoRoot, let wtPath):
                    guard AICleanupEngine.isSafeUserTarget(wtPath) else { continue }
                    let recheck = Shell.run(gitURL, ["-C", wtPath.path, "status", "--porcelain"], timeout: 8.0)
                    guard recheck.status == 0, recheck.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        skippedNotes.append("\(repoName) worktree（确认后产生未提交改动）")
                        continue
                    }
                    let size = CleanupEngine.diskUsageBytes(at: wtPath.path)
                    var dest = batch.appendingPathComponent("Worktree").appendingPathComponent("\(repoName)-\(wtPath.lastPathComponent)")
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dest.path) {
                        dest = batch.appendingPathComponent("Worktree").appendingPathComponent("\(repoName)-\(wtPath.lastPathComponent)-\(UUID().uuidString.prefix(4))")
                    }
                    if AICleanupEngine.movePathToTrashDestination(from: wtPath, to: dest) {
                        itemMovedCount += 1
                        itemMovedBytes &+= size
                        touchedWorktreeRepos.insert(repoRoot)
                    }

                case .ollamaOrphans(let blobs):
                    for blob in blobs {
                        guard AICleanupEngine.isSafeUserTarget(blob) else { continue }
                        let size = CleanupEngine.diskUsageBytes(at: blob.path)
                        let dest = batch.appendingPathComponent("Ollama-孤儿Blob").appendingPathComponent(blob.lastPathComponent)
                        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if AICleanupEngine.movePathToTrashDestination(from: blob, to: dest) {
                            itemMovedCount += 1
                            itemMovedBytes &+= size
                        }
                    }

                case .gradleGlobal(let gradleDir):
                    guard AICleanupEngine.isSafeUserTarget(gradleDir) else { continue }
                    let size = CleanupEngine.diskUsageBytes(at: gradleDir.path)
                    let dest = batch.appendingPathComponent("Gradle-全局缓存").appendingPathComponent(gradleDir.lastPathComponent)
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if AICleanupEngine.movePathToTrashDestination(from: gradleDir, to: dest) {
                        itemMovedCount += 1
                        itemMovedBytes &+= size
                    }

                case .readOnly:
                    break
                }

                if itemMovedCount > 0 {
                    AICleanupEngine.CleanHistoryStore.record(scope: item.scope, movedBytes: itemMovedBytes, movedCount: itemMovedCount)
                    totalMovedBytes &+= itemMovedBytes
                    totalMovedItems += 1
                }
            }

            for repoRoot in touchedWorktreeRepos {
                _ = Shell.run(gitURL, ["-C", repoRoot.path, "worktree", "prune"], timeout: 10.0)
            }

            if totalMovedItems == 0 {
                try? fm.removeItem(at: batch)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isCleaning = false
                self.scanButton?.isEnabled = true
                self.slideConfirm?.reset()

                if totalMovedItems > 0 {
                    self.lastTrashBatchURL = batch
                    self.openTrashButton?.isHidden = false
                    let sizeStr = CleanupEngine.formatSize(totalMovedBytes)
                    self.lastCleanSummary = L("✓ 已移入废纸篓，释放 \(sizeStr)（\(totalMovedItems) 项）", "✓ Moved to Trash, freed \(sizeStr) (\(totalMovedItems) items)")
                    let cleanedIDs = Set(targets.map(\.id))
                    self.items.removeAll { cleanedIDs.contains($0.id) }
                    ToastCenter.shared.show(
                        L("已移入废纸篓，释放 \(sizeStr)", "Freed \(sizeStr) to Trash"),
                        detail: skippedNotes.isEmpty ? L("批次：\(batch.lastPathComponent)", "Batch: \(batch.lastPathComponent)") : L("已跳过 \(skippedNotes.count) 处受保护项", "Skipped \(skippedNotes.count) protected"),
                        style: .success
                    )
                } else {
                    self.lastCleanSummary = L("未移动任何文件（所选项已被保护规则跳过或已不存在）", "No files moved (protected or already removed)")
                    ToastCenter.shared.show(L("未移动任何文件", "Nothing moved"), style: .info)
                }

                self.refreshTiles()
                self.updateCheckoutBar()
                self.rebuildListUI()
            }
        }
    }
}

// MARK: - 顶部可点击分类概览卡

private final class CleanupCategoryTile: NSView {
    private let category: CleanupViewController.Category
    private let onSelect: (CleanupViewController.Category) -> Void
    private let box = NSBox()
    private let iconView = NSImageView()
    private let titleLabel: NSTextField
    private let primaryLabel = UI.label("—", size: 15, weight: .semibold)
    private let secondaryLabel = UI.note("", size: 11)
    private var isActive = false

    override var mouseDownCanMoveWindow: Bool { false }

    init(category: CleanupViewController.Category, onSelect: @escaping (CleanupViewController.Category) -> Void) {
        self.category = category
        self.onSelect = onSelect
        self.titleLabel = UI.label(category.title, size: 12.5, weight: .semibold)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)

        if let img = NSImage(systemSymbolName: category.symbol, accessibilityDescription: category.title) {
            iconView.image = img
            iconView.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
            iconView.contentTintColor = category.tint
        }
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        primaryLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        primaryLabel.lineBreakMode = .byTruncatingTail
        primaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        secondaryLabel.lineBreakMode = .byTruncatingTail
        secondaryLabel.maximumNumberOfLines = 1
        secondaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topRow = UI.hstack([iconView, titleLabel, UI.spacer()], spacing: 6)
        let stack = UI.vstack([topRow, primaryLabel, secondaryLabel], spacing: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func handleClick() {
        onSelect(category)
    }

    func configure(primaryText: String, secondaryText: String, secondaryColor: NSColor, isActive: Bool) {
        primaryLabel.stringValue = primaryText
        secondaryLabel.stringValue = secondaryText
        secondaryLabel.textColor = secondaryColor
        self.isActive = isActive
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        if isActive {
            box.borderWidth = 1.5
            box.borderColor = category.tint
            box.fillColor = category.tint.withAlphaComponent(0.08)
        } else {
            box.borderWidth = 1
            box.borderColor = NSColor.separatorColor.withAlphaComponent(0.45)
            box.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45)
        }
    }
}

// MARK: - 按钮点击闭包辅助

private extension NSButton {
    private static var clickHandlerKey: UInt8 = 0

    func onClick(_ handler: @escaping (NSButton) -> Void) {
        let box = ButtonClosureBox(handler)
        objc_setAssociatedObject(self, &NSButton.clickHandlerKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        target = box
        action = #selector(ButtonClosureBox.invoke(_:))
    }
}

private final class ButtonClosureBox: NSObject {
    let handler: (NSButton) -> Void
    init(_ handler: @escaping (NSButton) -> Void) { self.handler = handler }
    @objc func invoke(_ sender: NSButton) { handler(sender) }
}
