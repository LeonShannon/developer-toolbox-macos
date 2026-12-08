import AppKit
import QuartzCore

// MARK: - Pull to Refresh 旋转圆点环（对应 bencho.dev/blocks/pull）

/// 6 点（可配置 3~10 点）渐进透明旋转加载环，用于下拉刷新图标、刷新按钮及状态胶囊。
final class SpinningDotsRing: NSView {
    private let dotCount: Int
    private let ringSize: CGFloat
    private let dotDiameter: CGFloat
    private var dotColor: NSColor
    private let spinnerLayer = CALayer()
    private var dotLayers: [CAShapeLayer] = []
    private(set) var isSpinning = false

    override var wantsUpdateLayer: Bool { true }

    init(dots: Int = 6, size: CGFloat = 16, dotDiameter: CGFloat? = nil, color: NSColor = .white) {
        self.dotCount = max(3, min(10, dots))
        self.ringSize = size
        self.dotDiameter = dotDiameter ?? max(2.2, size * 0.19)
        self.dotColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
        buildDots()
        ensureLayersAttached()
    }

    required init?(coder: NSCoder) { nil }

    func setColor(_ color: NSColor) {
        dotColor = color
        updateDotColors()
    }

    private func buildDots() {
        spinnerLayer.bounds = CGRect(x: 0, y: 0, width: ringSize, height: ringSize)
        spinnerLayer.position = CGPoint(x: ringSize / 2, y: ringSize / 2)

        let orbitRadius = (ringSize - dotDiameter) * 0.42
        let center = CGPoint(x: ringSize / 2, y: ringSize / 2)
        for index in 0..<dotCount {
            let angle = (CGFloat(index) / CGFloat(dotCount)) * (.pi * 2) - (.pi / 2)
            let dot = CAShapeLayer()
            dot.bounds = CGRect(x: 0, y: 0, width: dotDiameter, height: dotDiameter)
            dot.path = CGPath(ellipseIn: dot.bounds, transform: nil)
            dot.position = CGPoint(
                x: center.x + cos(angle) * orbitRadius,
                y: center.y + sin(angle) * orbitRadius
            )
            let progress = CGFloat(index) / CGFloat(dotCount)
            dot.opacity = Float(0.24 + 0.76 * progress)
            let scale = 0.72 + 0.28 * progress
            dot.transform = CATransform3DMakeScale(scale, scale, 1)
            spinnerLayer.addSublayer(dot)
            dotLayers.append(dot)
        }
        updateDotColors()
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if spinnerLayer.superlayer !== root {
            root.addSublayer(spinnerLayer)
        }
        spinnerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func updateDotColors() {
        let cg = dotColor.cgColor
        for dot in dotLayers {
            dot.fillColor = cg
        }
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateDotColors()
    }

    override func layout() {
        super.layout()
        ensureLayersAttached()
    }

    func startSpinning() {
        ensureLayersAttached()
        guard !isSpinning else { return }
        isSpinning = true
        isHidden = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0
        rotation.toValue = -Double.pi * 2
        rotation.duration = 0.85
        rotation.repeatCount = .infinity
        rotation.timingFunction = CAMediaTimingFunction(name: .linear)
        rotation.isRemovedOnCompletion = false
        spinnerLayer.add(rotation, forKey: "pullSpin")
    }

    func stopSpinning() {
        guard isSpinning else { return }
        isSpinning = false
        spinnerLayer.removeAnimation(forKey: "pullSpin")
    }

    /// 根据下拉进度（0...1）预览圆点环角度与透明度。
    func setPullProgress(_ progress: CGFloat) {
        ensureLayersAttached()
        let clamped = max(0, min(1, progress))
        alphaValue = clamped
        guard !isSpinning else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerLayer.transform = CATransform3DMakeRotation(-clamped * .pi * 1.35, 0, 0, 1)
        CATransaction.commit()
    }
}

// MARK: - Magnetic Select（对应 bencho.dev/blocks/magnetic-select）

private final class PaddedSegmentButton: NSButton {
    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(66, base.width + 24), height: max(24, base.height + 6))
    }
}

/// 带磁吸弹性滑块的分段选择器，兼容 NSSegmentedControl 常用属性。
final class MagneticSegmentedControl: NSView {
    private var labels: [String]
    private var buttons: [NSButton] = []
    private let stack = NSStackView()
    private let thumbLayer = CALayer()
    private var trackingAreaRef: NSTrackingArea?
    private var magneticOffset: CGFloat = 0

    var onChange: ((Int) -> Void)?
    var selectedSegmentBezelColor: NSColor? {
        didSet { updateColors() }
    }
    var isEnabled: Bool = true {
        didSet {
            for button in buttons { button.isEnabled = isEnabled }
            alphaValue = isEnabled ? 1.0 : 0.55
            if !isEnabled, magneticOffset != 0 {
                magneticOffset = 0
                layoutThumb(animated: false)
            }
        }
    }
    var selectedSegment: Int = 0 {
        didSet {
            let clamped = max(0, min(labels.count - 1, selectedSegment))
            if selectedSegment != clamped {
                selectedSegment = clamped
                return
            }
            if oldValue != selectedSegment {
                animateThumb(to: selectedSegment, animated: window?.isVisible == true)
                updateButtonTitles()
            }
        }
    }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(labels: [String], selected: Int = 0, onChange: ((Int) -> Void)? = nil) {
        self.labels = labels
        self.selectedSegment = max(0, min(labels.count - 1, selected))
        self.onChange = onChange
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        thumbLayer.cornerRadius = 7
        thumbLayer.cornerCurve = .continuous
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.12
        thumbLayer.shadowRadius = 3
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.5)

        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for (index, title) in labels.enumerated() {
            let btn = PaddedSegmentButton(title: title, target: self, action: #selector(segmentClicked(_:)))
            btn.isBordered = false
            btn.font = .systemFont(ofSize: 12.5, weight: .medium)
            btn.tag = index
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(btn)
            buttons.append(btn)
        }

        ensureLayersAttached()
        updateColors()
        updateButtonTitles()
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        root.cornerRadius = 9
        root.cornerCurve = .continuous
        if thumbLayer.superlayer !== root {
            root.insertSublayer(thumbLayer, at: 0)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard isEnabled, !buttons.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let idx = buttons.firstIndex(where: { convert($0.bounds, from: $0).contains(point) }) {
            let btnMidX = convert(buttons[idx].bounds, from: buttons[idx]).midX
            let delta = (point.x - btnMidX) * 0.10
            magneticOffset = idx == selectedSegment ? max(-4, min(4, delta)) : 0
        } else {
            magneticOffset = 0
        }
        layoutThumb(animated: false)
    }

    override func mouseExited(with event: NSEvent) {
        magneticOffset = 0
        layoutThumb(animated: true)
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateColors()
        layoutThumb(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateColors()
        }
    }

    func selectedSegmentCenter(in targetView: NSView) -> NSPoint? {
        guard buttons.indices.contains(selectedSegment) else { return nil }
        let button = buttons[selectedSegment]
        return button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: targetView)
    }

    override func layout() {
        super.layout()
        stack.layoutSubtreeIfNeeded()
        ensureLayersAttached()
        layoutThumb(animated: false)
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.075).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
        let accent = selectedSegmentBezelColor ?? UI.workbenchAccent
        thumbLayer.backgroundColor = accent.cgColor
        updateButtonTitles()
    }

    private func updateButtonTitles() {
        for (index, button) in buttons.enumerated() {
            let isSelected = index == selectedSegment
            let color: NSColor = isSelected ? .white : .labelColor
            let weight: NSFont.Weight = isSelected ? .semibold : .medium
            button.attributedTitle = NSAttributedString(
                string: labels[index],
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: weight),
                    .foregroundColor: color,
                ]
            )
        }
    }

    private func targetThumbFrame(for index: Int) -> CGRect {
        guard buttons.indices.contains(index) else { return .zero }
        var frame = convert(buttons[index].bounds, from: buttons[index])
        if frame.width <= 0 { return .zero }
        frame.origin.x += magneticOffset
        return frame
    }

    private func layoutThumb(animated: Bool) {
        let target = targetThumbFrame(for: selectedSegment)
        guard target != .zero else { return }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateThumb(to: selectedSegment, animated: true)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = target
            CATransaction.commit()
        }
    }

    private func animateThumb(to index: Int, animated: Bool) {
        ensureLayersAttached()
        let target = targetThumbFrame(for: index)
        guard target != .zero else { return }
        guard animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = target
            CATransaction.commit()
            return
        }

        let oldPos = thumbLayer.position
        let newPos = CGPoint(x: target.midX, y: target.midY)

        let posAnim = CASpringAnimation(keyPath: "position")
        posAnim.fromValue = oldPos
        posAnim.toValue = newPos
        posAnim.mass = 0.85
        posAnim.stiffness = 340
        posAnim.damping = 24
        posAnim.initialVelocity = 0
        posAnim.duration = posAnim.settlingDuration

        let boundsAnim = CASpringAnimation(keyPath: "bounds")
        boundsAnim.fromValue = thumbLayer.bounds
        boundsAnim.toValue = CGRect(origin: .zero, size: target.size)
        boundsAnim.mass = 0.85
        boundsAnim.stiffness = 340
        boundsAnim.damping = 24
        boundsAnim.duration = boundsAnim.settlingDuration

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbLayer.frame = target
        CATransaction.commit()

        thumbLayer.add(posAnim, forKey: "magneticPos")
        thumbLayer.add(boundsAnim, forKey: "magneticBounds")
    }

    @objc private func segmentClicked(_ sender: NSButton) {
        guard isEnabled else { return }
        let idx = sender.tag
        guard labels.indices.contains(idx) else { return }
        magneticOffset = 0
        if selectedSegment != idx {
            selectedSegment = idx
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            onChange?(idx)
        }
    }
}

// MARK: - Slide to Confirm（对应 bencho.dev/blocks/slide-to-confirm）

/// 向右滑动确认危险操作（清理废纸篓），防止误触并替代繁琐的文字输入。
final class SlideToConfirmView: NSView {
    private let trackHeight: CGFloat = 32
    private let thumbSize: CGFloat = 26
    private let trackPadding: CGFloat = 3
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private let thumbIcon = NSImageView()
    private let promptLabel = NSTextField(labelWithString: "")

    private var dragStartX: CGFloat = 0
    private var currentOffset: CGFloat = 0
    private var isDragging = false
    private(set) var isConfirmed = false
    private let baseTitle: String
    private let confirmedTitle: String
    var onConfirm: (() -> Void)?

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { !isConfirmed }
    override var canBecomeKeyView: Bool { !isConfirmed }
    override var focusRingMaskBounds: NSRect { bounds }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: trackHeight / 2, yRadius: trackHeight / 2).fill()
    }

    override func keyDown(with event: NSEvent) {
        guard !isConfirmed else { super.keyDown(with: event); return }
        if event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            completeSlide()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isConfirmed else { return false }
        completeSlide()
        return true
    }

    init(
        title: String = L("向右滑动确认移至废纸篓", "Slide to move to Trash"),
        confirmedTitle: String = L("已确认清理", "Confirmed"),
        width: CGFloat = 252,
        onConfirm: (() -> Void)? = nil
    ) {
        self.baseTitle = title
        self.confirmedTitle = confirmedTitle
        self.onConfirm = onConfirm
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: trackHeight))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: trackHeight),
        ])
        setupUI()
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        fillLayer.cornerRadius = trackHeight / 2
        fillLayer.cornerCurve = .continuous

        promptLabel.stringValue = baseTitle
        promptLabel.font = .systemFont(ofSize: 12, weight: .medium)
        promptLabel.alignment = .center
        promptLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(promptLabel)
        NSLayoutConstraint.activate([
            promptLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            promptLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: thumbSize + 8),
            promptLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])

        thumbLayer.cornerRadius = thumbSize / 2
        thumbLayer.cornerCurve = .continuous
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.16
        thumbLayer.shadowRadius = 3
        thumbLayer.shadowOffset = CGSize(width: 0, height: -1)

        thumbIcon.image = NSImage(systemSymbolName: "chevron.right.2", accessibilityDescription: baseTitle)
        thumbIcon.symbolConfiguration = .init(pointSize: 11, weight: .bold)
        thumbIcon.contentTintColor = .systemRed
        thumbIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(thumbIcon)

        setAccessibilityRole(.slider)
        setAccessibilityLabel(baseTitle)
        ensureLayersAttached()
        updateAppearance()
        layoutLayers(animated: false)
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        root.cornerRadius = trackHeight / 2
        root.cornerCurve = .continuous
        root.masksToBounds = true
        if fillLayer.superlayer !== root {
            root.insertSublayer(fillLayer, at: 0)
        }
        if thumbLayer.superlayer !== root {
            root.insertSublayer(thumbLayer, at: 1)
        }
    }

    private var maxOffset: CGFloat {
        max(0, bounds.width - thumbSize - trackPadding * 2)
    }

    func reset() {
        isConfirmed = false
        isDragging = false
        currentOffset = 0
        promptLabel.stringValue = baseTitle
        promptLabel.alphaValue = 1
        thumbIcon.image = NSImage(systemSymbolName: "chevron.right.2", accessibilityDescription: baseTitle)
        thumbIcon.contentTintColor = .systemRed
        ensureLayersAttached()
        updateAppearance()
        layoutLayers(animated: false)
    }

    func confirmForSelfTest() {
        completeSlide()
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        ensureLayersAttached()
        layoutLayers(animated: false)
    }

    private func updateAppearance() {
        if isConfirmed {
            layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.18).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.45).cgColor
            fillLayer.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.28).cgColor
            thumbLayer.backgroundColor = NSColor.systemGreen.cgColor
            promptLabel.textColor = .systemGreen
        } else {
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.09).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
            fillLayer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.20).cgColor
            thumbLayer.backgroundColor = NSColor.white.cgColor
            promptLabel.textColor = .systemRed
        }
    }

    private func layoutLayers(animated: Bool) {
        let x = trackPadding + currentOffset
        let thumbFrame = CGRect(x: x, y: trackPadding, width: thumbSize, height: thumbSize)
        let fillFrame = CGRect(x: 0, y: 0, width: x + thumbSize + trackPadding, height: bounds.height)

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        thumbLayer.frame = thumbFrame
        fillLayer.frame = fillFrame
        CATransaction.commit()

        thumbIcon.frame = CGRect(
            x: thumbFrame.midX - 8,
            y: thumbFrame.midY - 8,
            width: 16,
            height: 16
        )

        if !isConfirmed {
            let progress = maxOffset > 0 ? currentOffset / maxOffset : 0
            promptLabel.alphaValue = max(0.15, 1.0 - progress * 1.15)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isConfirmed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let thumbHitRect = CGRect(
            x: trackPadding + currentOffset - 8,
            y: 0,
            width: thumbSize + 16,
            height: bounds.height
        )
        guard thumbHitRect.contains(pt) else { return }
        isDragging = true
        dragStartX = pt.x - currentOffset
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, !isConfirmed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        currentOffset = max(0, min(maxOffset, pt.x - dragStartX))
        layoutLayers(animated: false)
        if maxOffset > 0, currentOffset / maxOffset >= 0.85 {
            completeSlide()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        if !isConfirmed {
            if maxOffset > 0, currentOffset / maxOffset >= 0.82 {
                completeSlide()
            } else {
                currentOffset = 0
                layoutLayers(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
    }

    private func completeSlide() {
        guard !isConfirmed else { return }
        isConfirmed = true
        isDragging = false
        currentOffset = maxOffset
        promptLabel.stringValue = confirmedTitle
        promptLabel.alphaValue = 1
        thumbIcon.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: confirmedTitle)
        thumbIcon.contentTintColor = .white
        updateAppearance()
        layoutLayers(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        onConfirm?()
    }
}

// MARK: - Wake Slider（对应 bencho.dev/blocks/wake-slider）

/// 带唤醒微膨胀和弹性填充的滑块，用于调节磨砂底色不透明度。
final class WakeSlider: NSView {
    var minValue: Double
    var maxValue: Double
    var doubleValue: Double {
        didSet {
            let clamped = max(minValue, min(maxValue, doubleValue))
            if doubleValue != clamped {
                doubleValue = clamped
                return
            }
            setAccessibilityValue("\(Int(doubleValue.rounded()))%")
            layoutFill(animated: false)
        }
    }
    var onChange: ((Double) -> Void)?

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let knobLayer = CALayer()
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isDragging = false

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func keyDown(with event: NSEvent) {
        let step: Double = event.modifierFlags.contains(.option) ? 1 : 5
        switch event.keyCode {
        case 123, 125:
            adjustValue(by: -step)
        case 124, 126:
            adjustValue(by: step)
        case 115:
            doubleValue = minValue
            onChange?(doubleValue)
        case 119:
            doubleValue = maxValue
            onChange?(doubleValue)
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformIncrement() -> Bool {
        adjustValue(by: 5)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        adjustValue(by: -5)
        return true
    }

    private func adjustValue(by delta: Double) {
        doubleValue = max(minValue, min(maxValue, doubleValue + delta))
        onChange?(doubleValue)
    }

    init(value: Double, minValue: Double = 0, maxValue: Double = 100, onChange: ((Double) -> Void)? = nil) {
        self.minValue = minValue
        self.maxValue = maxValue
        self.doubleValue = max(minValue, min(maxValue, value))
        self.onChange = onChange
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([heightAnchor.constraint(equalToConstant: 26)])
        setAccessibilityRole(.slider)
        setAccessibilityValue("\(Int(doubleValue.rounded()))%")
        configureSublayers()
        ensureLayersAttached()
    }

    required init?(coder: NSCoder) { nil }

    private func configureSublayers() {
        trackLayer.cornerCurve = .continuous
        trackLayer.masksToBounds = true

        fillLayer.cornerCurve = .continuous
        trackLayer.addSublayer(fillLayer)

        knobLayer.backgroundColor = NSColor.white.cgColor
        knobLayer.borderWidth = 0.5
        knobLayer.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.22
        knobLayer.shadowRadius = 3
        knobLayer.shadowOffset = CGSize(width: 0, height: -1)
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if trackLayer.superlayer !== root {
            root.addSublayer(trackLayer)
        }
        if fillLayer.superlayer !== trackLayer {
            trackLayer.addSublayer(fillLayer)
        }
        if knobLayer.superlayer !== root {
            root.addSublayer(knobLayer)
        }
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
        layoutFill(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDragging { layoutFill(animated: true) }
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        updateValue(from: event)
        layoutFill(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        updateValue(from: event)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        layoutFill(animated: true)
    }

    private func updateValue(from event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let ratio = bounds.width > 0 ? max(0, min(1, pt.x / bounds.width)) : 0
        doubleValue = minValue + Double(ratio) * (maxValue - minValue)
        layoutFill(animated: false)
        onChange?(doubleValue)
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateColors()
        layoutFill(animated: false)
    }

    override func layout() {
        super.layout()
        ensureLayersAttached()
        layoutFill(animated: false)
    }

    private func updateColors() {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        trackLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(highContrast ? 0.24 : 0.12).cgColor
        trackLayer.borderWidth = highContrast ? 1 : 0
        trackLayer.borderColor = NSColor.separatorColor.withAlphaComponent(0.75).cgColor
        fillLayer.backgroundColor = UI.workbenchAccent.cgColor
    }

    private func layoutFill(animated: Bool) {
        ensureLayersAttached()
        guard bounds.width > 0 else { return }
        let awake = isHovered || isDragging
        let trackHeight: CGFloat = awake ? 12 : 7
        let knobDiameter: CGFloat = awake ? 19 : 15
        let ratio = maxValue > minValue ? CGFloat((doubleValue - minValue) / (maxValue - minValue)) : 0
        let fillWidth = max(trackHeight * 0.5, bounds.width * ratio)

        let trackRect = CGRect(x: 0, y: (bounds.height - trackHeight) / 2, width: bounds.width, height: trackHeight)
        let fillRect = CGRect(x: 0, y: 0, width: fillWidth, height: trackHeight)
        let knobX = max(0, min(bounds.width - knobDiameter, bounds.width * ratio - knobDiameter / 2))
        let knobRect = CGRect(x: knobX, y: (bounds.height - knobDiameter) / 2, width: knobDiameter, height: knobDiameter)

        CATransaction.begin()
        CATransaction.setDisableActions(!animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if animated {
            CATransaction.setAnimationDuration(0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        trackLayer.frame = trackRect
        trackLayer.cornerRadius = trackHeight / 2
        fillLayer.frame = fillRect
        fillLayer.cornerRadius = trackHeight / 2
        knobLayer.frame = knobRect
        knobLayer.cornerRadius = knobDiameter / 2
        knobLayer.borderColor = awake
            ? UI.workbenchAccent.withAlphaComponent(0.55).cgColor
            : NSColor.black.withAlphaComponent(0.14).cgColor
        knobLayer.borderWidth = awake ? 1.5 : 0.5
        CATransaction.commit()
    }
}

// MARK: - Liquid Toggle（对应 bencho.dev/blocks/liquid-toggle）

/// 带液态拉伸胶囊滑块的开关控件，兼容 NSButton 常用状态接口。
final class LiquidToggle: NSView {
    private let pillWidth: CGFloat = 38
    private let pillHeight: CGFloat = 22
    private let thumbInset: CGFloat = 2.5
    private let pillLayer = CALayer()
    private let thumbLayer = CALayer()
    private let titleLabel = NSTextField(labelWithString: "")

    var bezelColor: NSColor? {
        didSet { updateAppearance(animated: false) }
    }
    var title: String {
        didSet {
            titleLabel.stringValue = title
            setAccessibilityLabel(title)
        }
    }
    var state: NSControl.StateValue = .off {
        didSet {
            setAccessibilityValue(state == .on ? 1 : 0)
            if oldValue != state {
                updateAppearance(animated: window?.isVisible == true)
            }
        }
    }
    var isEnabled: Bool = true {
        didSet { alphaValue = isEnabled ? 1.0 : 0.55 }
    }
    let trailingSwitch: Bool
    var onChange: ((Bool) -> Void)?

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 26) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { super.keyDown(with: event); return }
        if event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            toggleFromUserInteraction()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        toggleFromUserInteraction()
        return true
    }

    private func toggleFromUserInteraction() {
        state = (state == .on) ? .off : .on
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        onChange?(state == .on)
    }

    init(title: String, isOn: Bool = false, trailingSwitch: Bool = false, onChange: ((Bool) -> Void)? = nil) {
        self.title = title
        self.state = isOn ? .on : .off
        self.trailingSwitch = trailingSwitch
        self.onChange = onChange
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setupUI()
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        pillLayer.cornerRadius = pillHeight / 2
        pillLayer.cornerCurve = .continuous

        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.20
        thumbLayer.shadowRadius = 2.5
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        pillLayer.addSublayer(thumbLayer)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        if trailingSwitch {
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 26),
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -(pillWidth + 12)),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 26),
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pillWidth + 10),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
        setAccessibilityValue(state == .on ? 1 : 0)
        ensureLayersAttached()
        updateAppearance(animated: false)
    }

    private func ensureLayersAttached() {
        guard let root = layer else { return }
        if pillLayer.superlayer !== root {
            root.addSublayer(pillLayer)
        }
        if thumbLayer.superlayer !== pillLayer {
            pillLayer.addSublayer(thumbLayer)
        }
        let pillY = (bounds.height - pillHeight) / 2
        let pillX = trailingSwitch ? max(0, bounds.width - pillWidth) : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.frame = CGRect(x: pillX, y: max(0, pillY), width: pillWidth, height: pillHeight)
        CATransaction.commit()
    }

    override func updateLayer() {
        ensureLayersAttached()
        updateAppearance(animated: false)
    }

    override func layout() {
        super.layout()
        ensureLayersAttached()
        updateAppearance(animated: false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        ensureLayersAttached()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let diameter = pillHeight - thumbInset * 2
            let stretchWidth = diameter + 5
            let isOn = state == .on
            let x = isOn ? (pillWidth - thumbInset - stretchWidth) : thumbInset
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.10)
            thumbLayer.frame = CGRect(x: x, y: thumbInset, width: stretchWidth, height: diameter)
            CATransaction.commit()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            toggleFromUserInteraction()
        } else {
            updateAppearance(animated: true)
        }
    }

    private func updateAppearance(animated: Bool) {
        ensureLayersAttached()
        let isOn = state == .on
        let accent = bezelColor ?? UI.workbenchAccent
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let bgColor = isOn ? accent.cgColor : NSColor.labelColor.withAlphaComponent(highContrast ? 0.30 : 0.18).cgColor
        pillLayer.borderWidth = (!isOn && highContrast) ? 1 : 0
        pillLayer.borderColor = NSColor.separatorColor.withAlphaComponent(0.75).cgColor
        let diameter = pillHeight - thumbInset * 2
        let targetX = isOn ? (pillWidth - thumbInset - diameter) : thumbInset
        let targetFrame = CGRect(x: targetX, y: thumbInset, width: diameter, height: diameter)

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CASpringAnimation(keyPath: "position.x")
            anim.fromValue = thumbLayer.position.x
            anim.toValue = targetFrame.midX
            anim.mass = 0.75
            anim.stiffness = 380
            anim.damping = 21
            anim.duration = anim.settlingDuration

            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            pillLayer.backgroundColor = bgColor
            thumbLayer.frame = targetFrame
            thumbLayer.cornerRadius = diameter / 2
            CATransaction.commit()
            thumbLayer.add(anim, forKey: "liquidSwitch")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pillLayer.backgroundColor = bgColor
            thumbLayer.frame = targetFrame
            thumbLayer.cornerRadius = diameter / 2
            CATransaction.commit()
        }
    }
}

// MARK: - Toast Stack（对应 bencho.dev/blocks/toast-stack）

/// 轻量堆叠提示中心：在窗口右下角弹出非阻塞通知，避免频繁打断用户。
final class ToastCenter {
    enum Style {
        case info, success, warning, error

        var symbol: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.circle.fill"
            }
        }

        var tint: NSColor {
            switch self {
            case .info: return UI.workbenchAccent
            case .success: return .systemGreen
            case .warning: return .systemOrange
            case .error: return .systemRed
            }
        }
    }

    static let shared = ToastCenter()

    private weak var hostView: NSView?
    private let stackView = NSStackView()
    private var entries: [(id: UUID, card: ToastCardView, timer: Timer?)] = []
    private let maxVisible = 3

    private init() {
        stackView.orientation = .vertical
        stackView.alignment = .trailing
        stackView.spacing = 8
        stackView.wantsLayer = true
        stackView.translatesAutoresizingMaskIntoConstraints = false
    }

    func attach(to view: NSView) {
        guard hostView !== view else { return }
        hostView = view
        stackView.removeFromSuperview()
        view.addSubview(stackView)
        stackView.layer?.zPosition = 1000
        NSLayoutConstraint.activate([
            stackView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stackView.topAnchor.constraint(equalTo: view.topAnchor, constant: 68),
            stackView.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
    }

    func show(_ title: String, detail: String? = nil, style: Style = .info, duration: TimeInterval = 3.0) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.hostView, host.window?.isVisible == true else { return }
            self.stackView.layer?.zPosition = 1000

            let id = UUID()
            let card = ToastCardView(
                title: title,
                detail: detail,
                style: style,
                onHoverChange: { [weak self] hovering in
                    if hovering {
                        self?.pauseTimer(id: id)
                    } else {
                        self?.resumeTimer(id: id, delay: 2.2)
                    }
                },
                onDismiss: { [weak self] in
                    self?.dismiss(id: id)
                }
            )
            card.alphaValue = 0

            while self.entries.count >= self.maxVisible, let oldest = self.entries.first {
                self.dismiss(id: oldest.id)
            }

            let timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
                self?.dismiss(id: id)
            }
            self.entries.append((id, card, timer))
            self.stackView.addArrangedSubview(card)

            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                card.alphaValue = 1
            } else {
                card.layoutSubtreeIfNeeded()
                let slide = CASpringAnimation(keyPath: "transform.translation.y")
                slide.fromValue = 12
                slide.toValue = 0
                slide.mass = 0.8
                slide.stiffness = 340
                slide.damping = 24
                slide.duration = slide.settlingDuration
                card.layer?.add(slide, forKey: "toastSlide")

                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    card.animator().alphaValue = 1
                }
            }
        }
    }

    private func pauseTimer(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].timer?.invalidate()
        entries[idx].timer = nil
    }

    private func resumeTimer(id: UUID, delay: TimeInterval) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].timer?.invalidate()
        entries[idx].timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.dismiss(id: id)
        }
    }

    private func dismiss(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: idx)
        entry.timer?.invalidate()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            entry.card.removeFromSuperview()
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                entry.card.animator().alphaValue = 0
            }, completionHandler: {
                entry.card.removeFromSuperview()
            })
        }
    }
}

private final class ToastCardView: NSView {
    private let onHoverChange: (Bool) -> Void
    private let onDismiss: () -> Void
    private var trackingAreaRef: NSTrackingArea?
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        title: String,
        detail: String?,
        style: ToastCenter.Style,
        onHoverChange: @escaping (Bool) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.onHoverChange = onHoverChange
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        let badge = IconBadge(symbol: style.symbol, tint: style.tint, size: 22)
        let titleField = UI.label(title, size: 12.5, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail

        let textStack = UI.vstack([titleField], spacing: 2)
        if let detail, !detail.isEmpty {
            let detailField = UI.label(detail, size: 11.5, color: .secondaryLabelColor)
            detailField.lineBreakMode = .byTruncatingTail
            textStack.addArrangedSubview(detailField)
        }

        let row = UI.hstack([badge, textStack], spacing: 8)
        row.edgeInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 330),
        ])
    }

    required init?(coder: NSCoder) { nil }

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
        onHoverChange(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange(false)
    }

    override func updateLayer() {
        guard let layer else { return }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer.cornerRadius = 11
        layer.cornerCurve = .continuous
        layer.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(reduceTransparency ? 1.0 : 0.96).cgColor
        layer.borderWidth = increaseContrast ? 1.5 : 1
        layer.borderColor = NSColor.separatorColor.withAlphaComponent(increaseContrast ? 0.65 : 0.32).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.16
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -3)
    }

    override func mouseDown(with event: NSEvent) {
        onDismiss()
    }
}
