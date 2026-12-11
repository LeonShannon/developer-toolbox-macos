import AppKit
import QuartzCore

// MARK: - 菜单栏偏好模型

enum MenuBarIconStyle: String, CaseIterable {
    case terminal
    case toolbox
    case hammer
    case package
    case chip

    var symbolName: String {
        switch self {
        case .terminal: return "terminal"
        case .toolbox: return "wrench.and.screwdriver"
        case .hammer: return "hammer"
        case .package: return "shippingbox"
        case .chip: return "cpu"
        }
    }

    var localizedTitle: String {
        switch self {
        case .terminal: return L("终端", "Terminal")
        case .toolbox: return L("工具箱", "Toolbox")
        case .hammer: return L("构建", "Build")
        case .package: return L("打包", "Package")
        case .chip: return L("极客", "Dev")
        }
    }
}

enum MenuBarClickAction: String, CaseIterable {
    case openWindow
    case showMenu

    var localizedTitle: String {
        switch self {
        case .openWindow: return L("打开窗口", "Open Window")
        case .showMenu: return L("展开菜单", "Quick Menu")
        }
    }

    var localizedHint: String {
        switch self {
        case .openWindow:
            return L("左键直接呼出主窗口，右键点击图标可随时展开快捷菜单。", "Left-click opens the main window; right-click opens the quick menu.")
        case .showMenu:
            return L("左键展开常用操作与设备快捷菜单，右键点击图标可直接呼出主窗口。", "Left-click opens the quick actions menu; right-click opens the main window.")
        }
    }
}

enum MenuBarStatusBadge: String, CaseIterable {
    case iconOnly
    case buildStatus
    case deviceCount

    var localizedTitle: String {
        switch self {
        case .iconOnly: return L("仅图标", "Icon Only")
        case .buildStatus: return L("任务状态", "Task State")
        case .deviceCount: return L("设备数", "Devices")
        }
    }
}

enum MenuBarPreferences {
    private static let showMainItemKey = "menuBarShowMainItem"
    private static let iconStyleKey = "menuBarIconStyle"
    private static let clickActionKey = "menuBarClickAction"
    private static let statusBadgeKey = "menuBarStatusBadge"

    static var showMainItem: Bool {
        get {
            if UserDefaults.standard.object(forKey: showMainItemKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: showMainItemKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: showMainItemKey) }
    }

    static var iconStyle: MenuBarIconStyle {
        get {
            guard let raw = UserDefaults.standard.string(forKey: iconStyleKey),
                  let parsed = MenuBarIconStyle(rawValue: raw) else { return .terminal }
            return parsed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: iconStyleKey) }
    }

    static var clickAction: MenuBarClickAction {
        get {
            guard let raw = UserDefaults.standard.string(forKey: clickActionKey),
                  let parsed = MenuBarClickAction(rawValue: raw) else { return .openWindow }
            return parsed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: clickActionKey) }
    }

    static var statusBadge: MenuBarStatusBadge {
        get {
            guard let raw = UserDefaults.standard.string(forKey: statusBadgeKey),
                  let parsed = MenuBarStatusBadge(rawValue: raw) else { return .iconOnly }
            return parsed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: statusBadgeKey) }
    }

    static func statusTitle(isRunning: Bool, deviceCount: Int, badge: MenuBarStatusBadge = statusBadge) -> String {
        switch badge {
        case .iconOnly:
            return ""
        case .buildStatus:
            return isRunning ? " " + L("运行中", "Busy") : ""
        case .deviceCount:
            return deviceCount > 0 ? " \(deviceCount)" : ""
        }
    }
}

// MARK: - 菜单栏实时预览条（参考 Ice / Raycast / macOS 系统设置）

final class MenuBarPreviewStrip: NSView {
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private let barLayer = CALayer()
    private let highlightPill = NSView()
    private let mainItemStack = NSStackView()
    private let mainIconView = NSImageView()
    private let mainBadgeLabel = NSTextField(labelWithString: "")
    private let healthItemStack = NSStackView()
    private let healthIconView = NSImageView()
    private let healthTextLabel = NSTextField(labelWithString: "20m")
    private let emptyHintLabel = NSTextField(labelWithString: "")
    private let clockLabel = NSTextField(labelWithString: "")
    private let systemIcons: [NSImageView]

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init() {
        let symbols = ["wifi", "battery.100", "switch.2"]
        self.systemIcons = symbols.map { name in
            let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
            view.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
            view.contentTintColor = .secondaryLabelColor
            view.setAccessibilityElement(false)
            return view
        }
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        barLayer.cornerRadius = 9
        barLayer.cornerCurve = .continuous

        let appleDot = NSImageView(image: NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil) ?? NSImage())
        appleDot.symbolConfiguration = .init(pointSize: 11.5, weight: .semibold)
        appleDot.contentTintColor = .secondaryLabelColor

        let appName = UI.label(L("开发工具箱", "Developer Toolbox"), size: 11.5, weight: .semibold, color: .secondaryLabelColor)
        let menuHint1 = UI.label(L("文件", "File"), size: 11.5, weight: .regular, color: .tertiaryLabelColor)
        let menuHint2 = UI.label(L("显示", "View"), size: 11.5, weight: .regular, color: .tertiaryLabelColor)
        let leftGroup = UI.hstack([appleDot, appName, menuHint1, menuHint2], spacing: 10)

        // 高亮展示属于本应用的菜单栏图标区域
        highlightPill.wantsLayer = true
        highlightPill.translatesAutoresizingMaskIntoConstraints = false

        mainIconView.symbolConfiguration = .init(pointSize: 12.5, weight: .medium)
        mainIconView.contentTintColor = .labelColor
        mainBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        mainBadgeLabel.textColor = .labelColor
        mainItemStack.orientation = .horizontal
        mainItemStack.alignment = .centerY
        mainItemStack.spacing = 3
        mainItemStack.addArrangedSubview(mainIconView)
        mainItemStack.addArrangedSubview(mainBadgeLabel)

        healthIconView.image = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)
        healthIconView.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        healthIconView.contentTintColor = .labelColor
        healthTextLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        healthTextLabel.textColor = .labelColor
        healthItemStack.orientation = .horizontal
        healthItemStack.alignment = .centerY
        healthItemStack.spacing = 3
        healthItemStack.addArrangedSubview(healthIconView)
        healthItemStack.addArrangedSubview(healthTextLabel)

        emptyHintLabel.stringValue = L("已隐藏全部图标", "Icons Hidden")
        emptyHintLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        emptyHintLabel.textColor = .tertiaryLabelColor
        emptyHintLabel.isHidden = true

        let appItemsRow = UI.hstack([mainItemStack, healthItemStack, emptyHintLabel], spacing: 9)
        appItemsRow.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        appItemsRow.translatesAutoresizingMaskIntoConstraints = false
        highlightPill.addSubview(appItemsRow)
        NSLayoutConstraint.activate([
            appItemsRow.leadingAnchor.constraint(equalTo: highlightPill.leadingAnchor),
            appItemsRow.trailingAnchor.constraint(equalTo: highlightPill.trailingAnchor),
            appItemsRow.topAnchor.constraint(equalTo: highlightPill.topAnchor),
            appItemsRow.bottomAnchor.constraint(equalTo: highlightPill.bottomAnchor),
        ])

        clockLabel.stringValue = CommandLine.arguments.contains("--snapshot") ? "18:35" : Self.clockFormatter.string(from: Date())
        clockLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        clockLabel.textColor = .secondaryLabelColor

        let rightGroup = UI.hstack([highlightPill] + systemIcons + [clockLabel], spacing: 9)

        let row = UI.hstack([leftGroup, UI.spacer(), rightGroup], spacing: 10)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L("菜单栏实时预览", "Live menu bar preview"))
        ensureLayersAttached()
        updateColors()
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if barLayer.superlayer !== root {
            root.insertSublayer(barLayer, at: 0)
        }
        barLayer.frame = bounds
    }

    override func layout() {
        super.layout()
        ensureLayersAttached()
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateColors()
        }
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        barLayer.backgroundColor = (isDark
            ? NSColor(white: 1.0, alpha: 0.06)
            : NSColor(white: 0.0, alpha: 0.045)).cgColor
        barLayer.borderWidth = highContrast ? 1.2 : 0.75
        barLayer.borderColor = NSColor.separatorColor.withAlphaComponent(highContrast ? 0.55 : 0.28).cgColor

        highlightPill.layer?.cornerRadius = 6
        highlightPill.layer?.cornerCurve = .continuous
        let bothHidden = mainItemStack.isHidden && healthItemStack.isHidden
        highlightPill.layer?.backgroundColor = (bothHidden
            ? NSColor.labelColor.withAlphaComponent(0.04)
            : UI.workbenchAccent.withAlphaComponent(isDark ? 0.20 : 0.12)).cgColor
        highlightPill.layer?.borderWidth = bothHidden ? 0 : 0.75
        highlightPill.layer?.borderColor = UI.workbenchAccent.withAlphaComponent(isDark ? 0.42 : 0.28).cgColor
    }

    func update(
        showMain: Bool,
        iconStyle: MenuBarIconStyle,
        badge: MenuBarStatusBadge,
        isRunning: Bool,
        deviceCount: Int,
        showHealth: Bool,
        healthCountdown: String
    ) {
        mainIconView.image = NSImage(systemSymbolName: iconStyle.symbolName, accessibilityDescription: iconStyle.localizedTitle)
        mainItemStack.isHidden = !showMain

        let badgeText: String
        switch badge {
        case .iconOnly:
            badgeText = ""
        case .buildStatus:
            badgeText = isRunning ? L("运行中", "Busy") : L("空闲", "Idle")
        case .deviceCount:
            badgeText = deviceCount > 0 ? "\(deviceCount)" : "2"
        }
        mainBadgeLabel.stringValue = badgeText
        mainBadgeLabel.isHidden = badgeText.isEmpty

        healthTextLabel.stringValue = healthCountdown
        healthItemStack.isHidden = !showHealth

        if !CommandLine.arguments.contains("--snapshot") {
            clockLabel.stringValue = Self.clockFormatter.string(from: Date())
        }

        emptyHintLabel.isHidden = showMain || showHealth
        updateColors()
    }
}

// MARK: - 菜单栏图标样式选择器

final class MenuBarIconPickerView: NSView {
    private var buttons: [IconTileButton] = []
    private let stack = NSStackView()
    var onChange: ((MenuBarIconStyle) -> Void)?

    var selectedStyle: MenuBarIconStyle = .terminal {
        didSet {
            if oldValue != selectedStyle {
                syncSelection()
            }
        }
    }

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.48
            for btn in buttons { btn.isEnabled = isEnabled }
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    init(selected: MenuBarIconStyle = .terminal, onChange: ((MenuBarIconStyle) -> Void)? = nil) {
        self.selectedStyle = selected
        self.onChange = onChange
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for style in MenuBarIconStyle.allCases {
            let tile = IconTileButton(style: style) { [weak self] picked in
                guard let self, self.isEnabled, self.selectedStyle != picked else { return }
                self.selectedStyle = picked
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                self.onChange?(picked)
            }
            stack.addArrangedSubview(tile)
            buttons.append(tile)
        }
        syncSelection()
    }

    private func syncSelection() {
        for btn in buttons {
            btn.isSelectedTile = (btn.iconStyle == selectedStyle)
        }
    }
}

private final class IconTileButton: NSButton {
    let iconStyle: MenuBarIconStyle
    private let onPick: (MenuBarIconStyle) -> Void
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false

    var isSelectedTile: Bool = false {
        didSet { updateTileAppearance() }
    }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(style: MenuBarIconStyle, onPick: @escaping (MenuBarIconStyle) -> Void) {
        self.iconStyle = style
        self.onPick = onPick
        super.init(frame: .zero)
        isBordered = false
        title = ""
        image = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: style.localizedTitle)
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: 13.5, weight: .medium)
        toolTip = style.localizedTitle
        setAccessibilityLabel(style.localizedTitle)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(clicked)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 34),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        updateTileAppearance()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func clicked() {
        onPick(iconStyle)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateTileAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateTileAppearance()
    }

    override func updateLayer() {
        updateTileAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateTileAppearance()
        }
    }

    private func updateTileAppearance() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.cornerRadius = 7
        layer.cornerCurve = .continuous
        if isSelectedTile {
            layer.backgroundColor = UI.workbenchAccent.cgColor
            layer.borderWidth = 0
            layer.borderColor = nil
            contentTintColor = .white
        } else {
            let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let alpha: CGFloat = isHovered ? (isDark ? 0.14 : 0.09) : (isDark ? 0.08 : 0.05)
            layer.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
            layer.borderWidth = highContrast ? 1.0 : 0.5
            layer.borderColor = NSColor.separatorColor.withAlphaComponent(highContrast ? 0.65 : 0.28).cgColor
            contentTintColor = .labelColor
        }
    }
}
