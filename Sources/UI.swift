import AppKit
import QuartzCore

// MARK: - 按钮

/// 用闭包处理点击的按钮。
final class ActionButton: NSButton {
    enum Style { case normal, prominent, destructive, icon }

    var handler: () -> Void

    init(_ title: String, symbol: String? = nil, style: Style = .normal, handler: @escaping () -> Void = {}) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = style == .icon ? "" : title
        bezelStyle = .rounded
        font = .systemFont(ofSize: 13, weight: style == .prominent ? .semibold : .regular)
        controlSize = .regular
        target = self
        action = #selector(performAction)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = style == .icon ? .imageOnly : .imageLeading
            imageHugsTitle = true
        }
        switch style {
        case .normal:
            if #available(macOS 26, *) {
                bezelColor = UI.workbenchAccent
                tintProminence = .secondary
            }
        case .prominent:
            bezelColor = UI.workbenchAccent
            keyEquivalent = ""
        case .destructive:
            hasDestructiveAction = true
            contentTintColor = .systemRed
        case .icon:
            toolTip = title
            setAccessibilityLabel(title)
        }
    }

    private var savedImage: NSImage?
    private var refreshRing: SpinningDotsRing?

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.height = max(size.height, 28)
        if imagePosition == .imageOnly { size.width = max(size.width, 28) }
        return size
    }

    required init?(coder: NSCoder) { nil }

    func setRefreshing(_ refreshing: Bool) {
        if refreshing {
            if refreshRing == nil {
                savedImage = image
                let ring = SpinningDotsRing(dots: 6, size: 14, color: UI.workbenchAccent)
                addSubview(ring)
                NSLayoutConstraint.activate([
                    ring.centerXAnchor.constraint(equalTo: centerXAnchor),
                    ring.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
                refreshRing = ring
            }
            image = nil
            refreshRing?.isHidden = false
            refreshRing?.startSpinning()
        } else {
            refreshRing?.stopSpinning()
            refreshRing?.isHidden = true
            if let savedImage { image = savedImage }
        }
    }

    @objc private func performAction() { handler() }
}

// MARK: - 卡片与图标

/// 圆角卡片容器，随系统外观自动更新背景与顶部高光渐变描边。
final class Card: NSStackView {
    var borderTint: NSColor? {
        didSet { needsDisplay = true }
    }
    override var wantsUpdateLayer: Bool { true }

    private let gradientBorderLayer = CAGradientLayer()
    private let borderMaskLayer = CAShapeLayer()

    init(spacing: CGFloat = 12, insets: NSEdgeInsets = NSEdgeInsets(top: 16, left: UI.cardInset, bottom: 16, right: UI.cardInset)) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        edgeInsets = insets
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateGradientBorderPath()
    }

    private func ensureGradientBorderInstalled(on layer: CALayer) {
        if gradientBorderLayer.superlayer !== layer {
            borderMaskLayer.fillColor = nil
            borderMaskLayer.strokeColor = NSColor.white.cgColor
            gradientBorderLayer.mask = borderMaskLayer
            gradientBorderLayer.zPosition = 999
            layer.addSublayer(gradientBorderLayer)
        }
    }

    private func updateGradientBorderPath() {
        guard layer != nil, !gradientBorderLayer.isHidden, bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientBorderLayer.frame = bounds
        let lineWidth: CGFloat = 1.0
        let insetRect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let radius = max(0, UI.cardCornerRadius - lineWidth / 2)
        borderMaskLayer.frame = bounds
        borderMaskLayer.lineWidth = lineWidth
        borderMaskLayer.path = CGPath(roundedRect: insetRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }

    override func updateLayer() {
        guard let layer else { return }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let bgAlpha: CGFloat = reduceTransparency ? 1.0 : UI.cardBackgroundAlpha
        let borderAlpha: CGFloat = increaseContrast ? 0.60 : UI.cardBorderAlpha

        layer.cornerRadius = UI.cardCornerRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(bgAlpha).cgColor

        if borderTint != nil || increaseContrast {
            gradientBorderLayer.isHidden = true
            layer.borderWidth = 1.5
            layer.borderColor = (borderTint ?? NSColor.separatorColor.withAlphaComponent(borderAlpha)).cgColor
        } else {
            ensureGradientBorderInstalled(on: layer)
            layer.borderWidth = 0
            layer.borderColor = nil

            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let topColor = isDark
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.black.withAlphaComponent(0.08)
            let bottomColor = isDark
                ? NSColor.white.withAlphaComponent(0.05)
                : NSColor.black.withAlphaComponent(0.15)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradientBorderLayer.isHidden = false
            gradientBorderLayer.colors = [topColor.cgColor, bottomColor.cgColor]
            gradientBorderLayer.startPoint = CGPoint(x: 0.5, y: layer.isGeometryFlipped ? 0.0 : 1.0)
            gradientBorderLayer.endPoint = CGPoint(x: 0.5, y: layer.isGeometryFlipped ? 1.0 : 0.0)
            CATransaction.commit()
            updateGradientBorderPath()
        }
    }
}

/// 支持随系统外观动态刷新描边与底色的圆角容器（用于日志视图等嵌入区域）。
final class BorderedContainer: NSView {
    private let radius: CGFloat
    override var wantsUpdateLayer: Bool { true }

    init(cornerRadius: CGFloat = UI.innerCornerRadius) {
        self.radius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        guard let layer else { return }
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.borderWidth = increaseContrast ? 1.5 : 1
        layer.borderColor = NSColor.separatorColor.withAlphaComponent(increaseContrast ? 0.60 : UI.cardBorderAlpha).cgColor
        layer.backgroundColor = NSColor.textBackgroundColor.cgColor
    }
}

/// 带彩色底的 SF Symbol 图标，`solid` 为实心底白色图标（类似系统设置的侧栏）。
/// 配置 `onPullRefresh` 后支持 Pull to Refresh 弹性下拉拉伸与 6 点旋转环动画。
final class IconBadge: NSView {
    private let tint: NSColor
    private let solid: Bool
    private let radius: CGFloat
    private let icon = NSImageView()
    private let ring: SpinningDotsRing
    private let onPullRefresh: (() -> Void)?
    private var dragStartWindowY: CGFloat = 0
    private var isDraggingPull = false
    private var crossedThreshold = false
    private var isRefreshing = false
    private var refreshStartTime: TimeInterval = 0
    private let pullThreshold: CGFloat = 18
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { onPullRefresh == nil }

    init(symbol: String, tint: NSColor, size: CGFloat, solid: Bool = false, onPullRefresh: (() -> Void)? = nil) {
        self.tint = tint
        self.solid = solid
        self.onPullRefresh = onPullRefresh
        self.radius = size * 0.27
        self.ring = SpinningDotsRing(dots: 6, size: max(13, size * 0.56), color: solid ? .white : tint)
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
        icon.symbolConfiguration = .init(pointSize: size * 0.5, weight: .semibold)
        icon.contentTintColor = solid ? .white : tint
        addSubview(icon)
        addSubview(ring)
        ring.isHidden = true
        ring.alphaValue = 0
        icon.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            ring.centerXAnchor.constraint(equalTo: centerXAnchor),
            ring.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        if onPullRefresh != nil {
            toolTip = L("下拉图标刷新设备", "Pull down to refresh devices")
        }
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (solid ? tint : tint.withAlphaComponent(0.14)).cgColor
    }

    func beginRefreshingAnimation() {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshStartTime = ProcessInfo.processInfo.systemUptime
        icon.alphaValue = 0
        ring.isHidden = false
        ring.alphaValue = 1
        ring.startSpinning()
    }

    func endRefreshing() {
        guard isRefreshing else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - refreshStartTime
        let remaining = max(0, 0.75 - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.isRefreshing else { return }
            self.isRefreshing = false
            self.ring.stopSpinning()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                self.ring.animator().alphaValue = 0
                self.icon.animator().alphaValue = 1
            } completionHandler: {
                self.ring.isHidden = true
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard onPullRefresh != nil, !isRefreshing else {
            super.mouseDown(with: event)
            return
        }
        isDraggingPull = true
        crossedThreshold = false
        dragStartWindowY = event.locationInWindow.y
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingPull else {
            super.mouseDragged(with: event)
            return
        }
        let rawPull = max(0, dragStartWindowY - event.locationInWindow.y)
        let stretched = 28 * (1 - exp(-rawPull / 28))
        let scaleY = 1 + stretched / max(1, bounds.height)
        let scaleX = max(0.86, 1 / sqrt(scaleY))
        let progress = min(1, rawPull / pullThreshold)

        if let layer {
            let px = bounds.midX - layer.anchorPoint.x * bounds.width
            let py = bounds.maxY - layer.anchorPoint.y * bounds.height
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, px, py, 0)
            transform = CATransform3DScale(transform, scaleX, scaleY, 1)
            transform = CATransform3DTranslate(transform, -px, -py, 0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            CATransaction.commit()
        }

        ring.isHidden = progress <= 0.05
        ring.setPullProgress(progress)
        icon.alphaValue = max(0, 1 - progress * 1.3)

        if rawPull >= pullThreshold && !crossedThreshold {
            crossedThreshold = true
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        } else if rawPull < pullThreshold {
            crossedThreshold = false
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingPull else {
            super.mouseUp(with: event)
            return
        }
        isDraggingPull = false
        springBackTransform()
        if crossedThreshold {
            beginRefreshingAnimation()
            onPullRefresh?()
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                self.ring.animator().alphaValue = 0
                self.icon.animator().alphaValue = 1
            } completionHandler: {
                self.ring.isHidden = true
            }
        }
    }

    private func springBackTransform() {
        guard let layer else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = layer.transform
        spring.toValue = CATransform3DIdentity
        spring.mass = 0.8
        spring.stiffness = 320
        spring.damping = 19
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        layer.add(spring, forKey: "pullSpring")
    }
}

/// 状态胶囊：空闲 / 运行中 / 成功 / 失败。
final class StatusPill: NSView {
    enum State { case idle, running, success, warning, failure }

    private let spinner = SpinningDotsRing(dots: 6, size: 13, color: UI.workbenchAccent)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var displayedState: State?
    private var tint: NSColor = .secondaryLabelColor
    override var wantsUpdateLayer: Bool { true }

    var text: String { label.stringValue }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        icon.symbolConfiguration = .init(pointSize: 11, weight: .bold)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [spinner, icon, label])
        row.spacing = 5
        row.edgeInsets = NSEdgeInsets(top: 3, left: 9, bottom: 3, right: 10)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        set(.idle, L("空闲", "Idle"))
    }

    required init?(coder: NSCoder) { nil }

    func set(_ state: State, _ text: String) {
        if let displayedState, displayedState != state { UI.fadeIn(self) }
        displayedState = state
        label.stringValue = text
        let symbol: String?
        switch state {
        case .idle: tint = .secondaryLabelColor; symbol = "circle.fill"
        case .running: tint = UI.workbenchAccent; symbol = nil
        case .success: tint = .systemGreen; symbol = "checkmark.circle.fill"
        case .warning: tint = .systemOrange; symbol = "exclamationmark.triangle.fill"
        case .failure: tint = .systemRed; symbol = "xmark.circle.fill"
        }
        if state == .running { spinner.startSpinning() } else { spinner.stopSpinning() }
        spinner.isHidden = state != .running
        icon.isHidden = symbol == nil
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        if state == .idle { icon.symbolConfiguration = .init(pointSize: 7, weight: .bold) }
        else { icon.symbolConfiguration = .init(pointSize: 11, weight: .bold) }
        icon.contentTintColor = tint
        label.textColor = state == .idle ? .secondaryLabelColor : tint
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
}

// MARK: - 设备选择

/// 设备较少时可直接切换，设备较多时通过菜单选择。
final class DevicePicker: NSView {
    private let allowsEmptySelection: Bool
    private let maxWidth: CGFloat
    private let stack = NSStackView()
    private let menuPicker = NSPopUpButton()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var items: [(device: Device, button: NSButton)] = []
    private var currentSelection: Device?
    var prefersCompactMenu = false {
        didSet {
            if oldValue != prefersCompactMenu && items.count == 2 {
                reload(devices, selected: currentSelection, emptyTitle: emptyLabel.stringValue)
            }
        }
    }
    private var usesDeviceMenu: Bool { items.count > 2 || (items.count == 2 && prefersCompactMenu) }

    var onChange: ((Device?) -> Void)?
    var selectedDevice: Device? { currentSelection }
    var devices: [Device] { items.map(\.device) }
    override var mouseDownCanMoveWindow: Bool { false }

    init(allowsEmptySelection: Bool = false, maxWidth: CGFloat = 460) {
        self.allowsEmptySelection = allowsEmptySelection
        self.maxWidth = maxWidth
        super.init(frame: .zero)
        setupUI()
        reload([], selected: nil, emptyTitle: L("正在读取设备…", "Scanning devices…"))
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.lineBreakMode = .byTruncatingTail
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        menuPicker.bezelColor = UI.workbenchAccent
        menuPicker.target = self
        menuPicker.action = #selector(menuSelectionChanged(_:))
        menuPicker.controlSize = .small
        menuPicker.lineBreakMode = .byTruncatingMiddle
        menuPicker.translatesAutoresizingMaskIntoConstraints = false
        menuPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        menuPicker.setAccessibilityLabel(L("选择设备", "Select device"))

        addSubview(stack)
        addSubview(emptyLabel)
        addSubview(menuPicker)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),

            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),

            menuPicker.leadingAnchor.constraint(equalTo: leadingAnchor),
            menuPicker.trailingAnchor.constraint(equalTo: trailingAnchor),
            menuPicker.centerYAnchor.constraint(equalTo: centerYAnchor),

            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// 重建单选列表。`selected` 不在列表中时：允许空选则清空选中，否则自动选中第一台设备。
    func reload(_ devices: [Device], selected: Device?, emptyTitle: String) {
        for entry in items {
            entry.button.removeFromSuperview()
        }
        items.removeAll()
        menuPicker.removeAllItems()
        menuPicker.isHidden = true

        guard !devices.isEmpty else {
            currentSelection = nil
            stack.isHidden = true
            emptyLabel.isHidden = false
            emptyLabel.stringValue = emptyTitle
            invalidateIntrinsicContentSize()
            return
        }

        emptyLabel.isHidden = true

        let labelCounts = Dictionary(devices.map { ($0.label, 1) }, uniquingKeysWith: +)
        for (index, device) in devices.enumerated() {
            let duplicate = (labelCounts[device.label] ?? 0) > 1
            let baseTitle = duplicate ? "\(device.label) (\(device.serial.suffix(4)))" : device.label
            let title = device.isWireless ? "\(baseTitle) [Wi-Fi]" : baseTitle
            let button = NSButton(radioButtonWithTitle: title, target: self, action: #selector(radioClicked(_:)))
            button.bezelColor = UI.workbenchAccent
            button.tag = index
            button.font = .systemFont(ofSize: 12.5, weight: .regular)
            button.controlSize = .small
            button.lineBreakMode = .byTruncatingMiddle
            let mode = device.isWireless ? "Wi-Fi" : "USB"
            button.toolTip = "\(device.platform.localizedName) · \(mode) · \(device.label) (\(device.serial))"
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(button)
            items.append((device, button))
        }

        stack.isHidden = usesDeviceMenu
        menuPicker.isHidden = !usesDeviceMenu
        if usesDeviceMenu {
            if allowsEmptySelection { menuPicker.addItem(withTitle: L("选择设备…", "Select device…")) }
            for (_, button) in items {
                let item = NSMenuItem(title: button.title, action: nil, keyEquivalent: "")
                item.toolTip = button.toolTip
                menuPicker.menu?.addItem(item)
            }
        }

        select(selected)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func select(_ device: Device?) {
        if let device, let index = items.firstIndex(where: { $0.device.identifies(device) }) {
            setSelectedIndex(index)
        } else if allowsEmptySelection || items.isEmpty {
            setSelectedIndex(nil)
        } else {
            setSelectedIndex(0)
        }
    }

    func buttonFrameForSelfTest(at index: Int) -> NSRect? {
        guard index >= 0, index < items.count else { return nil }
        let button = items[index].button
        return button.convert(button.bounds, to: nil)
    }

    func radioButtonForSelfTest(at index: Int) -> NSButton? {
        guard index >= 0, index < items.count else { return nil }
        return items[index].button
    }

    override var intrinsicContentSize: NSSize {
        if items.isEmpty {
            let textSize = emptyLabel.intrinsicContentSize
            return NSSize(width: min(maxWidth, max(80, textSize.width)), height: 24)
        }
        let pickerWidth = usesDeviceMenu ? menuPicker.intrinsicContentSize.width : stack.fittingSize.width
        return NSSize(width: min(maxWidth, max(80, pickerWidth)), height: 24)
    }

    private func setSelectedIndex(_ index: Int?) {
        for (idx, entry) in items.enumerated() {
            entry.button.state = (idx == index) ? .on : .off
        }
        currentSelection = index.map { items[$0].device }
        if usesDeviceMenu {
            let selectedRow = index.map { $0 + (allowsEmptySelection ? 1 : 0) } ?? 0
            menuPicker.selectItem(at: selectedRow)
        }
    }

    @objc private func menuSelectionChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - (allowsEmptySelection ? 1 : 0)
        setSelectedIndex(items.indices.contains(index) ? index : nil)
        onChange?(currentSelection)
    }

    @objc private func radioClicked(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0, index < items.count else { return }
        setSelectedIndex(index)
        onChange?(currentSelection)
    }
}

// MARK: - 布局辅助

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

enum UI {
    static let pageMargin: CGFloat = 24
    static let sectionGap: CGFloat = 16
    static let titleSize: CGFloat = 25
    static let cardInset: CGFloat = 16
    static let cardCornerRadius: CGFloat = 12
    static let innerCornerRadius: CGFloat = 8
    static let cardBackgroundAlpha: CGFloat = 0.82
    static let cardBorderAlpha: CGFloat = 0.25

    static func fadeIn(_ view: NSView) {
        revealPage(view, direction: 0)
    }

    /// 页面切换过渡：direction > 0 表示侧栏向下切（新页从下方微浮），< 0 表示向上切，0 为纯淡入。
    static func revealPage(_ view: NSView, direction: Int) {
        guard view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: "toolboxReveal")

        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        if direction == 0 {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.55
            fade.toValue = 1
            fade.duration = 0.16
            fade.timingFunction = timing
            layer.add(fade, forKey: "toolboxReveal")
            return
        }

        let offset: CGFloat = 9
        let signedOffset: CGFloat = {
            if layer.isGeometryFlipped {
                return direction > 0 ? offset : -offset
            } else {
                return direction > 0 ? -offset : offset
            }
        }()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.42
        fade.toValue = 1.0

        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = signedOffset
        slide.toValue = 0

        let group = CAAnimationGroup()
        group.animations = [fade, slide]
        group.duration = 0.20
        group.timingFunction = timing
        layer.add(group, forKey: "toolboxReveal")
    }

    /// 随浅色/深色外观及「增强对比度」无障碍选项自适应的工作台强调色。
    static let workbenchAccent = NSColor(name: nil) { appearance in
        let best = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
        let isDark = (best == .darkAqua || best == .accessibilityHighContrastDarkAqua)
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            || best == .accessibilityHighContrastAqua
            || best == .accessibilityHighContrastDarkAqua
        if isDark {
            return highContrast
                ? NSColor(srgbRed: 145.0 / 255, green: 187.0 / 255, blue: 255.0 / 255, alpha: 1)
                : NSColor(srgbRed: 107.0 / 255, green: 161.0 / 255, blue: 255.0 / 255, alpha: 1)
        }
        return highContrast
            ? NSColor(srgbRed: 30.0 / 255, green: 70.0 / 255, blue: 168.0 / 255, alpha: 1)
            : NSColor(srgbRed: 49.0 / 255, green: 95.0 / 255, blue: 196.0 / 255, alpha: 1)
    }
    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        return field
    }

    /// 可换行的说明文字。
    static func note(_ text: String, size: CGFloat = 12) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size)
        field.textColor = .secondaryLabelColor
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    static func vstack(_ views: [NSView] = [], spacing: CGFloat = 8,
                       alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = alignment
        stack.spacing = spacing
        return stack
    }

    static func hstack(_ views: [NSView] = [], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    /// 卡片标题行：图标 + 标题 + 说明。
    static func cardHeader(symbol: String, title: String, detail: String) -> NSStackView {
        let labels = vstack([label(title, size: 15, weight: .semibold), note(detail)], spacing: 4)
        let row = hstack([IconBadge(symbol: symbol, tint: workbenchAccent, size: 30), labels], spacing: 12)
        row.alignment = .centerY
        return row
    }

    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    static func monospacedTextView(fontSize: CGFloat = 12) -> (NSScrollView, NSTextView) {
        let text = NSTextView()
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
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
        return (scroll, text)
    }
}

extension NSStackView {
    /// 添加子视图并使其撑满栈的宽度（垂直栈）。
    func addFullWidth(_ view: NSView) {
        addArrangedSubview(view)
        view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edgeInsets.left).isActive = true
        view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edgeInsets.right).isActive = true
    }
}

/// 应用外观主题：跟随系统、浅色或深色，支持持久化与 `--theme` 命令行覆盖。
enum AppTheme: String, CaseIterable {
    case system
    case light
    case dark

    private static let key = "toolboxAppearanceMode"

    static var preference: AppTheme {
        get {
            if let raw = UserDefaults.standard.string(forKey: key),
               let value = AppTheme(rawValue: raw) {
                return value
            }
            return .system
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    static var effective: AppTheme {
        if let idx = CommandLine.arguments.firstIndex(of: "--theme"),
           idx + 1 < CommandLine.arguments.count {
            let arg = CommandLine.arguments[idx + 1].lowercased()
            if arg == "dark" { return .dark }
            if arg == "light" { return .light }
            if arg == "system" || arg == "auto" { return .system }
        }
        return preference
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var localizedTitle: String {
        switch self {
        case .system: return L("跟随系统", "System")
        case .light: return L("浅色", "Light")
        case .dark: return L("深色", "Dark")
        }
    }

    var toastMessage: String {
        switch self {
        case .system: return L("外观已设为跟随系统", "Appearance set to System")
        case .light: return L("已切换为浅色主题", "Switched to Light theme")
        case .dark: return L("已切换为深色主题", "Switched to Dark theme")
        }
    }
}
