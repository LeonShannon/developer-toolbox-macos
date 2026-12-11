import AppKit
import QuartzCore

// MARK: - 环形进度组件（GPU 驱动 strokeEnd + 减动效降级）

final class HealthProgressRingView: NSView {
    private let ringSize: CGFloat
    private let lineWidth: CGFloat
    private var accentColor: NSColor
    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private var currentProgress: CGFloat = 0
    private var isPulsing = false

    override var wantsUpdateLayer: Bool { true }

    init(size: CGFloat = 76, lineWidth: CGFloat = 6.5, accent: NSColor = UI.workbenchAccent) {
        self.ringSize = size
        self.lineWidth = lineWidth
        self.accentColor = accent
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.progressIndicator)
        setAccessibilityValue(0)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
        setupLayers()
    }

    required init?(coder: NSCoder) { nil }

    private func setupLayers() {
        trackLayer.fillColor = nil
        trackLayer.lineWidth = lineWidth
        trackLayer.lineCap = .round

        progressLayer.fillColor = nil
        progressLayer.lineWidth = lineWidth
        progressLayer.lineCap = .round
        progressLayer.strokeStart = 0
        progressLayer.strokeEnd = 0

        ensureLayersAttached()
        updatePaths()
        updateColors()
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if trackLayer.superlayer !== root { root.addSublayer(trackLayer) }
        if progressLayer.superlayer !== root { root.addSublayer(progressLayer) }
    }

    private func updatePaths() {
        let rect = CGRect(x: 0, y: 0, width: ringSize, height: ringSize)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(1, (ringSize - lineWidth) / 2)
        // 顶部 12 点钟方向顺时针绘制（非翻转坐标系中 pi/2 为顶部，clockwise: true 为顺时针）
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: .pi / 2, endAngle: .pi / 2 - .pi * 2, clockwise: true)
        trackLayer.frame = rect
        trackLayer.path = path
        progressLayer.frame = rect
        progressLayer.path = path
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            trackLayer.strokeColor = NSColor.labelColor.withAlphaComponent(highContrast ? 0.22 : 0.11).cgColor
            progressLayer.strokeColor = accentColor.cgColor
        }
    }

    func setAccent(_ color: NSColor) {
        accentColor = color
        updateColors()
    }

    func setProgress(_ value: CGFloat, animated: Bool) {
        let clamped = max(0, min(1, value))
        guard abs(clamped - currentProgress) > 0.001 || !animated else { return }
        let old = currentProgress
        currentProgress = clamped
        setAccessibilityValue(Int((clamped * 100).rounded()))
        ensureLayersAttached()

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CASpringAnimation(keyPath: "strokeEnd")
            anim.fromValue = old
            anim.toValue = clamped
            anim.mass = 0.8
            anim.stiffness = 280
            anim.damping = 26
            anim.duration = anim.settlingDuration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.strokeEnd = clamped
            CATransaction.commit()
            progressLayer.add(anim, forKey: "ringProgress")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.strokeEnd = clamped
            CATransaction.commit()
        }
    }

    func setOverduePulse(_ active: Bool) {
        guard active != isPulsing else { return }
        isPulsing = active
        progressLayer.removeAnimation(forKey: "overduePulse")
        guard active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.45
        pulse.duration = 1.05
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        progressLayer.add(pulse, forKey: "overduePulse")
    }

    override func updateLayer() {
        ensureLayersAttached()
        updatePaths()
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
}

// MARK: - 页面顶部控制栏

final class HealthHeaderControls: NSStackView {
    private let statusPill = StatusPill()
    private let pauseButton: ActionButton
    private let quickWaterButton: ActionButton

    init(onQuickWater: @escaping () -> Void, onTogglePause: @escaping () -> Void) {
        self.pauseButton = ActionButton(L("暂停", "Pause"), symbol: "pause.fill", handler: onTogglePause)
        self.quickWaterButton = ActionButton(L("喝水 +250ml", "Drink +250ml"), symbol: "drop.fill", style: .prominent, handler: onQuickWater)
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        addArrangedSubview(statusPill)
        addArrangedSubview(pauseButton)
        addArrangedSubview(quickWaterButton)
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ snap: HealthSnapshot) {
        quickWaterButton.title = L("喝水 +\(snap.settings.waterCupMl)ml", "Drink +\(snap.settings.waterCupMl)ml")

        if !snap.settings.isEnabled {
            statusPill.set(.idle, L("已关闭", "Disabled"))
            pauseButton.isEnabled = false
        } else if let reason = snap.pauseReason {
            statusPill.set(.warning, reason)
            pauseButton.isEnabled = true
            pauseButton.title = snap.isPaused ? L("恢复", "Resume") : L("暂停", "Pause")
            pauseButton.image = NSImage(systemSymbolName: snap.isPaused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        } else if snap.isSittingOverdue {
            statusPill.set(.warning, L("久坐预警", "Stand Overdue"))
            pauseButton.isEnabled = true
            pauseButton.title = L("暂停", "Pause")
            pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)
        } else {
            statusPill.set(.success, L("守护中", "Active"))
            pauseButton.isEnabled = true
            pauseButton.title = L("暂停", "Pause")
            pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)
        }
    }
}

// MARK: - 健康助手主页面

final class HealthPageView: NSStackView {
    private static let eyeAccent = NSColor(srgbRed: 48 / 255, green: 158 / 255, blue: 152 / 255, alpha: 1)
    private static let standAccent = NSColor(srgbRed: 214 / 255, green: 138 / 255, blue: 42 / 255, alpha: 1)
    private static let waterAccent = NSColor(srgbRed: 46 / 255, green: 138 / 255, blue: 224 / 255, alpha: 1)

    // 护眼卡片
    private let eyeRing = HealthProgressRingView(size: 76, lineWidth: 6.5, accent: HealthPageView.eyeAccent)
    private let eyeClockLabel = UI.label("20:00", size: 15, weight: .semibold)
    private let eyeMetaLabel = UI.note("", size: 11.5)
    private let eyeCard = Card(spacing: 10, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))

    // 久坐减压卡片
    private let standRing = HealthProgressRingView(size: 76, lineWidth: 6.5, accent: HealthPageView.standAccent)
    private let standClockLabel = UI.label("35:00", size: 15, weight: .semibold)
    private let standMetaLabel = UI.note("", size: 11.5)
    private let standCard = Card(spacing: 10, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))

    // 喝水卡片
    private let waterRing = HealthProgressRingView(size: 76, lineWidth: 6.5, accent: HealthPageView.waterAccent)
    private let waterPercentLabel = UI.label("0%", size: 15, weight: .semibold)
    private let waterMetaLabel = UI.note("", size: 11.5)
    private let waterAddButton: ActionButton
    private let waterUndoButton: ActionButton
    private let waterCard = Card(spacing: 10, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))

    // 护眼 & 坐骨神经贴士卡
    private let tipTextLabel = UI.note("", size: 12.5)
    private var tipIndex = 0
    private var allTips: [String] {
        (HealthController.standDecompressionTips + HealthController.eyeComfortTips).map { L($0.zh, $0.en) }
    }

    // 规则配置控件
    private let enabledToggle: LiquidToggle
    private let menuBarToggle: LiquidToggle
    private let systemNotificationToggle: LiquidToggle
    private let testNotificationButton: ActionButton
    private let openNotificationSettingsButton: ActionButton
    private let stylePicker: MagneticSegmentedControl
    private let styleDetailLabel = UI.note("", size: 11.5)
    private let eyeIntervalPicker: MagneticSegmentedControl
    private let standIntervalPicker: MagneticSegmentedControl
    private let waterGoalPicker: MagneticSegmentedControl
    private let waterCupPicker: MagneticSegmentedControl
    private let smartPausePicker: MagneticSegmentedControl
    private let smartPauseHintLabel = UI.note("", size: 11.5)
    private let buildBreakToggle: LiquidToggle

    private var isSyncingControls = false
    private let onUpdateSettings: ((inout HealthSettings) -> Void) -> Void

    init(
        snapshot: HealthSnapshot,
        onLogWater: @escaping () -> Void,
        onUndoWater: @escaping () -> Void,
        onTriggerEyeBreak: @escaping () -> Void,
        onTriggerStandBreak: @escaping () -> Void,
        onTestNotification: @escaping () -> Void,
        onOpenNotificationSettings: @escaping () -> Void,
        onUpdateSettings: @escaping ((inout HealthSettings) -> Void) -> Void
    ) {
        self.onUpdateSettings = onUpdateSettings
        self.waterAddButton = ActionButton(L("+\(snapshot.settings.waterCupMl)ml", "+\(snapshot.settings.waterCupMl)ml"), symbol: "drop.fill", style: .prominent, handler: {})
        self.waterUndoButton = ActionButton(L("撤销一杯", "Undo"), symbol: "arrow.uturn.backward", style: .icon, handler: onUndoWater)

        self.enabledToggle = LiquidToggle(
            title: L("启用健康守护（关闭后停止后台计时）", "Enable wellness reminders (stops timers when off)"),
            isOn: snapshot.settings.isEnabled,
            trailingSwitch: true
        )
        self.menuBarToggle = LiquidToggle(
            title: L("在 Mac 菜单栏显示健康快捷入口与倒计时", "Show wellness quick menu & countdown in menu bar"),
            isOn: snapshot.settings.showMenuBarItem,
            trailingSwitch: true
        )
        self.systemNotificationToggle = LiquidToggle(
            title: L("发送 macOS 系统通知（含提示音与快捷操作按钮）", "Send macOS system notifications (with sound & quick actions)"),
            isOn: snapshot.settings.systemNotificationEnabled,
            trailingSwitch: true
        )
        self.testNotificationButton = ActionButton(L("测试系统通知", "Test Notification"), symbol: "bell.badge", handler: onTestNotification)
        self.openNotificationSettingsButton = ActionButton(L("系统通知设置…", "System Settings…"), symbol: "gearshape", handler: onOpenNotificationSettings)
        self.stylePicker = MagneticSegmentedControl(
            labels: HealthReminderStyle.allCases.map(\.localizedTitle),
            selected: HealthReminderStyle.allCases.firstIndex(of: snapshot.settings.reminderStyle) ?? 1
        )
        self.eyeIntervalPicker = MagneticSegmentedControl(
            labels: HealthSettings.eyeIntervalOptions.map { L("\($0) 分钟", "\($0)m") },
            selected: HealthSettings.eyeIntervalOptions.firstIndex(of: snapshot.settings.eyeIntervalMinutes) ?? 1
        )
        self.standIntervalPicker = MagneticSegmentedControl(
            labels: HealthSettings.standIntervalOptions.map { L("\($0) 分钟", "\($0)m") },
            selected: HealthSettings.standIntervalOptions.firstIndex(of: snapshot.settings.standIntervalMinutes) ?? 1
        )
        self.waterGoalPicker = MagneticSegmentedControl(
            labels: HealthSettings.waterGoalOptions.map { "\($0) ml" },
            selected: HealthSettings.waterGoalOptions.firstIndex(of: snapshot.settings.waterGoalMl) ?? 1
        )
        self.waterCupPicker = MagneticSegmentedControl(
            labels: HealthSettings.waterCupOptions.map { "\($0) ml" },
            selected: HealthSettings.waterCupOptions.firstIndex(of: snapshot.settings.waterCupMl) ?? 1
        )
        self.smartPausePicker = MagneticSegmentedControl(
            labels: [L("开启免打扰", "Enabled"), L("忽略免打扰", "Ignore DND")],
            selected: snapshot.settings.smartPauseEnabled ? 0 : 1
        )
        self.buildBreakToggle = LiquidToggle(
            title: L("编译间隙护眼提醒（构建超过 15 秒时轻柔提示远眺与眨眼）", "Build-time eye nudge (gentle blink & look-away prompt on builds > 15s)"),
            isOn: snapshot.settings.buildBreakEnabled,
            trailingSwitch: true
        )

        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = UI.sectionGap
        translatesAutoresizingMaskIntoConstraints = false

        waterAddButton.handler = { [weak self] in
            self?.pulseButton(self?.waterAddButton)
            onLogWater()
        }

        setupDashboardRow(onTriggerEyeBreak: onTriggerEyeBreak, onTriggerStandBreak: onTriggerStandBreak)
        setupTipCard()
        setupRulesCard()
        bindSettingsHandlers()
        apply(snapshot)
    }

    required init?(coder: NSCoder) { nil }

    private func configureMetricCard(
        _ card: Card,
        symbol: String,
        tint: NSColor,
        title: String,
        ring: HealthProgressRingView,
        centerLabel: NSTextField,
        metaLabel: NSTextField,
        actionView: NSView
    ) {
        centerLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        centerLabel.alignment = .center
        centerLabel.translatesAutoresizingMaskIntoConstraints = false
        ring.addSubview(centerLabel)
        NSLayoutConstraint.activate([
            centerLabel.centerXAnchor.constraint(equalTo: ring.centerXAnchor),
            centerLabel.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
        ])
        ring.setAccessibilityLabel(title)

        metaLabel.alignment = .center
        metaLabel.maximumNumberOfLines = 2

        let header = UI.hstack([
            IconBadge(symbol: symbol, tint: tint, size: 24),
            UI.label(title, size: 13.5, weight: .semibold),
            UI.spacer(),
        ], spacing: 8)
        let ringRow = UI.hstack([UI.spacer(), ring, UI.spacer()], spacing: 0)
        let actionRow = UI.hstack([UI.spacer(), actionView, UI.spacer()], spacing: 0)

        card.addFullWidth(header)
        card.addFullWidth(ringRow)
        card.addFullWidth(metaLabel)
        card.addFullWidth(actionRow)
    }

    private func setupDashboardRow(
        onTriggerEyeBreak: @escaping () -> Void,
        onTriggerStandBreak: @escaping () -> Void
    ) {
        let eyeAction = ActionButton(L("立即远眺", "Rest Eyes"), symbol: "eye", handler: onTriggerEyeBreak)
        configureMetricCard(
            eyeCard,
            symbol: "eye.fill",
            tint: Self.eyeAccent,
            title: L("护眼 · 20-20-20", "Eye Rest"),
            ring: eyeRing,
            centerLabel: eyeClockLabel,
            metaLabel: eyeMetaLabel,
            actionView: eyeAction
        )

        let standAction = ActionButton(L("立即起身", "Stand Now"), symbol: "figure.walk", handler: onTriggerStandBreak)
        configureMetricCard(
            standCard,
            symbol: "figure.walk",
            tint: Self.standAccent,
            title: L("久坐减压", "Stand Break"),
            ring: standRing,
            centerLabel: standClockLabel,
            metaLabel: standMetaLabel,
            actionView: standAction
        )

        let waterActions = UI.hstack([waterAddButton, waterUndoButton], spacing: 6)
        configureMetricCard(
            waterCard,
            symbol: "drop.fill",
            tint: Self.waterAccent,
            title: L("每日喝水", "Hydration"),
            ring: waterRing,
            centerLabel: waterPercentLabel,
            metaLabel: waterMetaLabel,
            actionView: waterActions
        )

        let grid = NSStackView(views: [eyeCard, standCard, waterCard])
        grid.orientation = .horizontal
        grid.alignment = .top
        grid.distribution = .fillEqually
        grid.spacing = 12
        addFullWidth(grid)
    }

    private func setupTipCard() {
        let card = Card(spacing: 8, insets: NSEdgeInsets(top: 12, left: UI.cardInset, bottom: 12, right: UI.cardInset))
        let nextTip = ActionButton(L("换一条", "Next Tip"), symbol: "sparkles") { [weak self] in
            guard let self else { return }
            self.tipIndex = (self.tipIndex + 1) % max(1, self.allTips.count)
            self.updateTipText(animated: true)
        }
        let row = UI.hstack([
            IconBadge(symbol: "leaf.fill", tint: Self.eyeAccent, size: 26),
            UI.vstack([
                UI.label(L("散光护眼与久坐减压贴士", "Eye & Sciatica-Friendly Tip"), size: 12.5, weight: .semibold),
                tipTextLabel,
            ], spacing: 2),
            UI.spacer(),
            nextTip,
        ], spacing: 10)
        card.addFullWidth(row)
        updateTipText(animated: false)
        addFullWidth(card)
    }

    private func setupRulesCard() {
        let card = Card(spacing: 12)
        card.addFullWidth(UI.cardHeader(
            symbol: "slider.horizontal.3",
            title: L("提醒节奏与防打扰", "Schedule & Smart Pause"),
            detail: L("所有计时与统计仅保存在本机，按需开启，不打断会议与演示。", "All timers and stats stay local on your Mac—zero cloud sync, meeting-aware.")
        ))

        for toggle in [enabledToggle, menuBarToggle, systemNotificationToggle, buildBreakToggle] {
            toggle.bezelColor = UI.workbenchAccent
        }
        for picker in [stylePicker, eyeIntervalPicker, standIntervalPicker, waterGoalPicker, waterCupPicker, smartPausePicker] {
            picker.selectedSegmentBezelColor = UI.workbenchAccent
        }

        card.addFullWidth(enabledToggle)
        card.addFullWidth(menuBarToggle)
        card.addFullWidth(systemNotificationToggle)
        card.addFullWidth(UI.hstack([UI.note(L("未授权时自动降级为屏幕右上角悬浮横幅", "Falls back to top-right floating banner if denied"), size: 11.5), UI.spacer(), testNotificationButton, openNotificationSettingsButton], spacing: 8))
        card.addFullWidth(UI.separator())

        card.addFullWidth(ruleRow(L("提醒强度", "Reminder intensity"), control: stylePicker))
        card.addFullWidth(styleDetailLabel)
        card.addFullWidth(ruleRow(L("护眼远眺间隔（每次 20 秒）", "Eye rest interval (20s break)"), control: eyeIntervalPicker))
        card.addFullWidth(ruleRow(L("久坐起身间隔（每次 2 分钟）", "Stand break interval (2m break)"), control: standIntervalPicker))
        card.addFullWidth(ruleRow(L("每日喝水目标", "Daily water goal"), control: waterGoalPicker))
        card.addFullWidth(ruleRow(L("单杯快捷容量", "Quick cup size"), control: waterCupPicker))

        card.addFullWidth(UI.separator())
        card.addFullWidth(ruleRow(L("免打扰规则", "Do Not Disturb rules"), control: smartPausePicker))
        card.addFullWidth(smartPauseHintLabel)
        card.addFullWidth(buildBreakToggle)
        addFullWidth(card)
    }

    private func ruleRow(_ title: String, control: NSView) -> NSStackView {
        let row = UI.hstack([UI.label(title, size: 13), UI.spacer(), control], spacing: 10)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        return row
    }

    private func bindSettingsHandlers() {
        enabledToggle.onChange = { [weak self] on in
            guard let self, !self.isSyncingControls else { return }
            self.onUpdateSettings { $0.isEnabled = on }
        }
        menuBarToggle.onChange = { [weak self] on in
            guard let self, !self.isSyncingControls else { return }
            self.onUpdateSettings { $0.showMenuBarItem = on }
        }
        systemNotificationToggle.onChange = { [weak self] on in
            guard let self, !self.isSyncingControls else { return }
            self.onUpdateSettings { $0.systemNotificationEnabled = on }
        }
        stylePicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls, HealthReminderStyle.allCases.indices.contains(idx) else { return }
            self.onUpdateSettings { $0.reminderStyle = HealthReminderStyle.allCases[idx] }
        }
        eyeIntervalPicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls, HealthSettings.eyeIntervalOptions.indices.contains(idx) else { return }
            self.onUpdateSettings { $0.eyeIntervalMinutes = HealthSettings.eyeIntervalOptions[idx] }
        }
        standIntervalPicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls, HealthSettings.standIntervalOptions.indices.contains(idx) else { return }
            self.onUpdateSettings { $0.standIntervalMinutes = HealthSettings.standIntervalOptions[idx] }
        }
        waterGoalPicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls, HealthSettings.waterGoalOptions.indices.contains(idx) else { return }
            self.onUpdateSettings { $0.waterGoalMl = HealthSettings.waterGoalOptions[idx] }
        }
        waterCupPicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls, HealthSettings.waterCupOptions.indices.contains(idx) else { return }
            self.onUpdateSettings { $0.waterCupMl = HealthSettings.waterCupOptions[idx] }
        }
        smartPausePicker.onChange = { [weak self] idx in
            guard let self, !self.isSyncingControls else { return }
            self.onUpdateSettings { $0.smartPauseEnabled = (idx == 0) }
        }
        buildBreakToggle.onChange = { [weak self] on in
            guard let self, !self.isSyncingControls else { return }
            self.onUpdateSettings { $0.buildBreakEnabled = on }
        }
    }

    private func updateTipText(animated: Bool) {
        let tips = allTips
        guard !tips.isEmpty else { return }
        tipTextLabel.stringValue = tips[tipIndex % tips.count]
        if animated { UI.fadeIn(tipTextLabel) }
    }

    private func pulseButton(_ button: NSButton?) {
        guard let button, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        button.wantsLayer = true
        guard let layer = button.layer else { return }
        let bounds = layer.bounds
        let cx = bounds.midX
        let cy = bounds.midY
        func centeredScale(_ s: CGFloat) -> CATransform3D {
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, s, s, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            return t
        }
        let anim = CAKeyframeAnimation(keyPath: "transform")
        anim.values = [centeredScale(1.0), centeredScale(0.94), centeredScale(1.04), centeredScale(1.0)].map { NSValue(caTransform3D: $0) }
        anim.keyTimes = [0, 0.25, 0.65, 1.0]
        anim.duration = 0.24
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(anim, forKey: "waterPop")
    }

    func apply(_ snap: HealthSnapshot) {
        let animate = window?.isVisible == true

        // 1. 护眼卡片
        let eyeTotal = max(1, snap.settings.eyeIntervalMinutes * 60)
        let eyeProgress = CGFloat(snap.eyeElapsedSeconds) / CGFloat(eyeTotal)
        eyeRing.setProgress(eyeProgress, animated: animate)
        eyeClockLabel.stringValue = HealthController.formatClock(snap.eyeRemainingSeconds)
        eyeMetaLabel.stringValue = L(
            "今日已完成 \(snap.stats.eyeBreaksCompleted) 次\n每 \(snap.settings.eyeIntervalMinutes) 分钟远眺 20 秒",
            "Completed \(snap.stats.eyeBreaksCompleted) today\n20s break every \(snap.settings.eyeIntervalMinutes)m"
        )

        // 2. 久坐减压卡片
        let standTotal = max(1, snap.settings.standIntervalMinutes * 60)
        let standProgress = CGFloat(snap.standElapsedSeconds) / CGFloat(standTotal)
        standRing.setAccent(snap.isSittingOverdue ? .systemOrange : Self.standAccent)
        standRing.setProgress(standProgress, animated: animate)
        standRing.setOverduePulse(snap.isSittingOverdue && !snap.isPaused)
        standCard.borderTint = snap.isSittingOverdue ? NSColor.systemOrange.withAlphaComponent(0.45) : nil
        standClockLabel.stringValue = HealthController.formatClock(snap.standRemainingSeconds)
        let continuousMins = snap.continuousSitSeconds / 60
        standMetaLabel.stringValue = L(
            "起身 \(snap.stats.standBreaksCompleted) 次 · 连坐 \(continuousMins) 分钟\n今日最长连续久坐 \(snap.stats.longestSitMinutes) 分钟",
            "Stood \(snap.stats.standBreaksCompleted)x · Sitting \(continuousMins)m\nLongest stretch \(snap.stats.longestSitMinutes)m"
        )

        // 3. 喝水卡片
        let goal = max(1, snap.settings.waterGoalMl)
        let waterRatio = CGFloat(snap.stats.waterMl) / CGFloat(goal)
        waterRing.setAccent(waterRatio >= 1 ? .systemGreen : Self.waterAccent)
        waterRing.setProgress(min(1, waterRatio), animated: animate)
        waterPercentLabel.stringValue = "\(min(999, Int((waterRatio * 100).rounded())))%"
        waterMetaLabel.stringValue = L(
            "\(snap.stats.waterMl) / \(snap.settings.waterGoalMl) ml（\(snap.stats.waterCups) 杯）\n距上次喝水 \(snap.minutesSinceLastWater) 分钟",
            "\(snap.stats.waterMl) / \(snap.settings.waterGoalMl) ml (\(snap.stats.waterCups) cups)\n\(snap.minutesSinceLastWater)m since last sip"
        )
        waterAddButton.title = "+\(snap.settings.waterCupMl)ml"
        waterUndoButton.isEnabled = snap.stats.waterMl > 0

        // 4. 同步规则控件
        isSyncingControls = true
        enabledToggle.state = snap.settings.isEnabled ? .on : .off
        menuBarToggle.state = snap.settings.showMenuBarItem ? .on : .off
        menuBarToggle.isEnabled = snap.settings.isEnabled
        systemNotificationToggle.state = snap.settings.systemNotificationEnabled ? .on : .off
        systemNotificationToggle.isEnabled = snap.settings.isEnabled
        testNotificationButton.isEnabled = snap.settings.isEnabled
        if let idx = HealthReminderStyle.allCases.firstIndex(of: snap.settings.reminderStyle) {
            stylePicker.selectedSegment = idx
        }
        styleDetailLabel.stringValue = snap.settings.reminderStyle.localizedDetail
        if let idx = HealthSettings.eyeIntervalOptions.firstIndex(of: snap.settings.eyeIntervalMinutes) {
            eyeIntervalPicker.selectedSegment = idx
        }
        if let idx = HealthSettings.standIntervalOptions.firstIndex(of: snap.settings.standIntervalMinutes) {
            standIntervalPicker.selectedSegment = idx
        }
        if let idx = HealthSettings.waterGoalOptions.firstIndex(of: snap.settings.waterGoalMl) {
            waterGoalPicker.selectedSegment = idx
        }
        if let idx = HealthSettings.waterCupOptions.firstIndex(of: snap.settings.waterCupMl) {
            waterCupPicker.selectedSegment = idx
        }
        smartPausePicker.selectedSegment = snap.settings.smartPauseEnabled ? 0 : 1
        smartPauseHintLabel.stringValue = snap.settings.smartPauseEnabled
            ? L("开启免打扰：离开键鼠（60s / 3m）自动重置计时，Zoom / 腾讯会议 / 原生全屏时顺延。", "Enabled: auto-resets when away (60s / 3m) and defers during Zoom, Tencent Meeting, or native fullscreen.")
            : L("已忽略免打扰：无论是否离座、开会或全屏，到点都会准时发通知提醒。", "Ignoring DND: reminders fire on schedule regardless of idle time, meetings, or fullscreen.")
        buildBreakToggle.state = snap.settings.buildBreakEnabled ? .on : .off

        let controlsEnabled = snap.settings.isEnabled
        for picker in [stylePicker, eyeIntervalPicker, standIntervalPicker, waterGoalPicker, waterCupPicker, smartPausePicker] {
            picker.isEnabled = controlsEnabled
        }
        buildBreakToggle.isEnabled = controlsEnabled
        isSyncingControls = false
    }
}
