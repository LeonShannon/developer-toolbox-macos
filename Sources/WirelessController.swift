import AppKit

// MARK: - 无线设备数据模型

struct DiscoveredWirelessService: Equatable {
    enum Kind: String {
        case adbConnect = "_adb-tls-connect._tcp"
        case adbPairing = "_adb-tls-pairing._tcp"
        case adbLegacy = "_adb._tcp"

        var isPairing: Bool { self == .adbPairing }

        var localizedLabel: String {
            switch self {
            case .adbConnect: L("Android 无线调试", "Android Wireless Debugging")
            case .adbPairing: L("Android 无线配对", "Android Wireless Pairing")
            case .adbLegacy: L("Android TCP 调试", "Android TCP Debugging")
            }
        }
    }

    let instanceName: String
    let kind: Kind
    let endpoint: String

    var displayName: String {
        if instanceName.hasPrefix("adb-") {
            let parts = instanceName.split(separator: "-")
            if parts.count >= 2 { return "Android (\(parts[1]))" }
        }
        return instanceName
    }
}

struct SavedWirelessDevice: Codable, Equatable {
    let platform: String // Device.Platform.rawValue
    var endpoint: String
    var label: String
    var lastConnectedAt: TimeInterval

    var devicePlatform: Device.Platform {
        Device.Platform(rawValue: platform) ?? .android
    }
}

enum WirelessDeviceStore {
    private static var storeURL: URL {
        ToolboxConfig.supportDirectory.appendingPathComponent("wireless-devices.json")
    }

    static func load() -> [SavedWirelessDevice] {
        guard let data = try? Data(contentsOf: storeURL),
              let list = try? JSONDecoder().decode([SavedWirelessDevice].self, from: data) else {
            return []
        }
        return list.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    }

    static func save(_ devices: [SavedWirelessDevice]) {
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(devices) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    static func record(platform: Device.Platform, endpoint: String, label: String?) {
        var list = load()
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEndpoint.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let cleanLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = WirelessManager.extractHost(from: cleanEndpoint)
        // 同平台同 IP 更换动态端口时直接原地更新，避免历史列表堆积失效端口。
        if let idx = list.firstIndex(where: {
            $0.platform == platform.rawValue
                && ($0.endpoint == cleanEndpoint || (host != nil && WirelessManager.extractHost(from: $0.endpoint) == host))
        }) {
            list[idx].endpoint = cleanEndpoint
            if !cleanLabel.isEmpty { list[idx].label = cleanLabel }
            list[idx].lastConnectedAt = now
        } else {
            let fallback = cleanLabel.isEmpty ? "\(platform.localizedName) (\(cleanEndpoint))" : cleanLabel
            list.insert(SavedWirelessDevice(
                platform: platform.rawValue,
                endpoint: cleanEndpoint,
                label: fallback,
                lastConnectedAt: now
            ), at: 0)
        }
        save(Array(list.prefix(12)))
    }

    static func remove(platform: Device.Platform, endpoint: String) {
        let list = load().filter { !($0.platform == platform.rawValue && $0.endpoint == endpoint) }
        save(list)
    }
}

// MARK: - 无线连接与解析服务

enum WirelessManager {
    struct ActionResult {
        let success: Bool
        let message: String
        let endpoint: String?
        let needsAuthorization: Bool

        init(success: Bool, message: String, endpoint: String?, needsAuthorization: Bool = false) {
            self.success = success
            self.message = message
            self.endpoint = endpoint
            self.needsAuthorization = needsAuthorization
        }
    }

    /// 提取 `IP:Port` 中的主机部分，用于鸿蒙等动态端口场景快速换端口重连。
    static func extractHost(from endpoint: String) -> String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            return host.isEmpty ? nil : host
        }
        return trimmed
    }

    /// 从 `hdc list targets -v` 输出中解析指定目标的连接状态（Connected / Unauthorized / Offline）。
    static func harmonyTargetState(for endpoint: String, in output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let fields = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3, fields[0] == endpoint else { continue }
            return fields[2]
        }
        return nil
    }

    /// 规范化手动输入的 `IP` 或 `IP:Port`；仅输入 IP 时默认补全 `:5555`。
    static func normalizeEndpoint(_ raw: String, defaultPort: Int = 5555) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if trimmed.contains(":") {
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, !parts[0].isEmpty,
                  let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
            return "\(parts[0]):\(port)"
        }
        let octets = trimmed.split(separator: ".")
        guard octets.count == 4, octets.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else {
            return nil
        }
        return "\(trimmed):\(defaultPort)"
    }

    /// 解析 `adb mdns services` 输出。
    static func parseMdnsServices(_ output: String) -> [DiscoveredWirelessService] {
        var seen = Set<String>()
        var results: [DiscoveredWirelessService] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.lowercased().hasPrefix("list of") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3 else { continue }
            let instance = fields[0]
            let rawType = fields[1].hasSuffix(".") ? String(fields[1].dropLast()) : fields[1]
            let endpoint = fields[2]
            guard let kind = DiscoveredWirelessService.Kind(rawValue: rawType) else { continue }
            let key = "\(kind.rawValue)|\(endpoint)"
            guard seen.insert(key).inserted else { continue }
            results.append(DiscoveredWirelessService(instanceName: instance, kind: kind, endpoint: endpoint))
        }
        return results.sorted { lhs, rhs in
            if lhs.kind.isPairing != rhs.kind.isPairing { return !lhs.kind.isPairing }
            return lhs.endpoint < rhs.endpoint
        }
    }

    /// 从 `ip route` / `ip addr` / `ifconfig` 输出中提取局域网 IPv4。
    static func parseIPv4(from output: String) -> String? {
        let patterns = [
            #"\bsrc\s+(\d{1,3}(?:\.\d{1,3}){3})\b"#,
            #"\binet\s+addr:(\d{1,3}(?:\.\d{1,3}){3})\b"#,
            #"\binet\s+(\d{1,3}(?:\.\d{1,3}){3})(?:/\d+)?\b"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(output.startIndex..., in: output)
            for match in regex.matches(in: output, range: range) {
                guard match.numberOfRanges > 1,
                      let ipRange = Range(match.range(at: 1), in: output) else { continue }
                let ip = String(output[ipRange])
                if isUsableLANIPv4(ip) { return ip }
            }
        }
        return nil
    }

    private static func isUsableLANIPv4(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if octets[0] == 127 || octets[0] == 0 { return false }
        if octets[0] == 169 && octets[1] == 254 { return false }
        return true
    }

    static func scanMdns() -> (services: [DiscoveredWirelessService], error: String?) {
        guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
            return ([], L("未找到 adb，请确认已安装 Android SDK Platform-Tools。", "adb not found. Please install Android SDK Platform-Tools."))
        }
        let result = Shell.run(Paths.adb, ["mdns", "services"], timeout: 5.0)
        if result.status != 0 {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return ([], detail.isEmpty ? L("mDNS 扫描失败。", "mDNS scan failed.") : detail)
        }
        return (parseMdnsServices(result.output), nil)
    }

    static func connect(platform: Device.Platform, endpoint: String, label: String? = nil) -> ActionResult {
        switch platform {
        case .android:
            guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
                return ActionResult(success: false, message: L("未找到 adb。", "adb not found."), endpoint: nil)
            }
            let result = Shell.run(Paths.adb, ["connect", endpoint], timeout: 8.0)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = result.status == 0
                && (text.localizedCaseInsensitiveContains("connected to")
                    || text.localizedCaseInsensitiveContains("already connected"))
            if ok {
                WirelessDeviceStore.record(platform: .android, endpoint: endpoint, label: label)
                return ActionResult(success: true, message: L("已无线连接 \(endpoint)", "Connected to \(endpoint)"), endpoint: endpoint)
            }
            return ActionResult(success: false, message: text.isEmpty ? L("连接 \(endpoint) 失败", "Failed to connect to \(endpoint)") : text, endpoint: nil)

        case .harmony:
            guard FileManager.default.isExecutableFile(atPath: Paths.hdc.path) else {
                return ActionResult(success: false, message: L("未找到 hdc（请确认已安装 DevEco Studio）。", "hdc not found (DevEco Studio required)."), endpoint: nil)
            }
            let result = Shell.run(Paths.hdc, ["tconn", endpoint], timeout: 8.0)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = text.lowercased()
            let ok = result.status == 0
                && !lowered.contains("[fail]")
                && !lowered.contains("fail")
                && (lowered.contains("connect ok") || lowered.contains("already connected") || text.isEmpty)
            if ok {
                WirelessDeviceStore.record(platform: .harmony, endpoint: endpoint, label: label)
                let targetsOut = Shell.run(Paths.hdc, ["list", "targets", "-v"], timeout: 4.0).output
                if let state = harmonyTargetState(for: endpoint, in: targetsOut),
                   state.caseInsensitiveCompare("Unauthorized") == .orderedSame {
                    return ActionResult(
                        success: true,
                        message: L("已连上 \(endpoint)，请在鸿蒙手机上点击「允许/信任」授权调试", "Connected \(endpoint) — tap Allow/Trust on your HarmonyOS device"),
                        endpoint: endpoint,
                        needsAuthorization: true
                    )
                }
                return ActionResult(success: true, message: L("已无线连接 \(endpoint)", "Connected to \(endpoint)"), endpoint: endpoint)
            }
            return ActionResult(success: false, message: text.isEmpty ? L("连接 \(endpoint) 失败", "Failed to connect to \(endpoint)") : text, endpoint: nil)
        }
    }

    static func pairAndroid(endpoint: String, code: String) -> ActionResult {
        guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
            return ActionResult(success: false, message: L("未找到 adb。", "adb not found."), endpoint: nil)
        }
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            return ActionResult(success: false, message: L("请输入配对码。", "Please enter the pairing code."), endpoint: nil)
        }
        let result = Shell.run(Paths.adb, ["pair", endpoint, cleanCode], timeout: 10.0)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = result.status == 0 && text.localizedCaseInsensitiveContains("successfully paired")
        if ok {
            return ActionResult(success: true, message: L("配对成功，正在扫描可连接端口…", "Paired successfully. Scanning connect port…"), endpoint: endpoint)
        }
        return ActionResult(success: false, message: text.isEmpty ? L("配对失败，请核对端口与配对码。", "Pairing failed. Check the port and code.") : text, endpoint: nil)
    }

    static func disconnect(platform: Device.Platform, serial: String) -> ActionResult {
        switch platform {
        case .android:
            let result = Shell.run(Paths.adb, ["disconnect", serial], timeout: 5.0)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return ActionResult(
                success: result.status == 0,
                message: result.status == 0 ? L("已断开 \(serial)", "Disconnected \(serial)") : (text.isEmpty ? L("断开失败", "Disconnect failed") : text),
                endpoint: nil
            )
        case .harmony:
            let result = Shell.run(Paths.hdc, ["tconn", serial, "-remove"], timeout: 5.0)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = result.status == 0 && !text.lowercased().contains("fail")
            return ActionResult(
                success: ok,
                message: ok ? L("已断开 \(serial)", "Disconnected \(serial)") : (text.isEmpty ? L("断开失败", "Disconnect failed") : text),
                endpoint: nil
            )
        }
    }

    /// 将当前 USB 连接的测试机切换为 Wi-Fi 无线调试（端口 5555）并自动连接。
    static func switchUSBToWireless(_ device: Device, port: Int = 5555) -> ActionResult {
        switch device.platform {
        case .android:
            guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
                return ActionResult(success: false, message: L("未找到 adb。", "adb not found."), endpoint: nil)
            }
            let routeOut = Shell.run(Paths.adb, ["-s", device.serial, "shell", "ip", "route"], timeout: 4.0).output
            let ip = parseIPv4(from: routeOut)
                ?? parseIPv4(from: Shell.run(Paths.adb, ["-s", device.serial, "shell", "ip", "-f", "inet", "addr", "show", "wlan0"], timeout: 4.0).output)
            guard let ip else {
                return ActionResult(success: false, message: L("未获取到手机 Wi-Fi IP，请确认手机与 Mac 在同一局域网。", "Could not read Wi-Fi IP. Make sure phone and Mac share the same Wi-Fi."), endpoint: nil)
            }
            let tcpip = Shell.run(Paths.adb, ["-s", device.serial, "tcpip", "\(port)"], timeout: 6.0)
            guard tcpip.status == 0 else {
                let msg = tcpip.output.trimmingCharacters(in: .whitespacesAndNewlines)
                return ActionResult(success: false, message: msg.isEmpty ? L("开启无线端口失败。", "Failed to enable TCP/IP mode.") : msg, endpoint: nil)
            }
            Thread.sleep(forTimeInterval: 1.0)
            let endpoint = "\(ip):\(port)"
            let connected = connect(platform: .android, endpoint: endpoint, label: device.label)
            if connected.success {
                return ActionResult(success: true, message: L("已切换为无线 \(endpoint)，现在可以拔掉数据线。", "Switched to Wi-Fi \(endpoint) — safe to unplug USB."), endpoint: endpoint)
            }
            return connected

        case .harmony:
            guard FileManager.default.isExecutableFile(atPath: Paths.hdc.path) else {
                return ActionResult(success: false, message: L("未找到 hdc。", "hdc not found."), endpoint: nil)
            }
            let ifconfigOut = Shell.run(Paths.hdc, ["-t", device.serial, "shell", "ifconfig", "wlan0"], timeout: 4.0).output
            let ip = parseIPv4(from: ifconfigOut)
                ?? parseIPv4(from: Shell.run(Paths.hdc, ["-t", device.serial, "shell", "ip", "-f", "inet", "addr", "show", "wlan0"], timeout: 4.0).output)
                ?? parseIPv4(from: Shell.run(Paths.hdc, ["-t", device.serial, "shell", "ip", "route"], timeout: 4.0).output)
            guard let ip else {
                return ActionResult(success: false, message: L("未获取到鸿蒙设备 Wi-Fi IP，请确认设备与 Mac 在同一局域网。", "Could not read Wi-Fi IP. Make sure device and Mac share the same Wi-Fi."), endpoint: nil)
            }
            let tmode = Shell.run(Paths.hdc, ["-t", device.serial, "tmode", "port", "\(port)"], timeout: 6.0)
            guard tmode.status == 0, !tmode.output.lowercased().contains("fail") else {
                let msg = tmode.output.trimmingCharacters(in: .whitespacesAndNewlines)
                return ActionResult(success: false, message: msg.isEmpty ? L("开启鸿蒙无线端口失败。", "Failed to switch HarmonyOS device to TCP mode.") : msg, endpoint: nil)
            }
            Thread.sleep(forTimeInterval: 1.0)
            let endpoint = "\(ip):\(port)"
            let connected = connect(platform: .harmony, endpoint: endpoint, label: device.label)
            if connected.success {
                return ActionResult(success: true, message: L("已切换为无线 \(endpoint)，现在可以拔掉数据线。", "Switched to Wi-Fi \(endpoint) — safe to unplug USB."), endpoint: endpoint)
            }
            return connected
        }
    }
}

// MARK: - 无线设备管理页面控制器

final class WirelessController: NSObject {
    private let onDevicesMutated: () -> Void
    private let onAlert: (String, String) -> Void

    private let statusPill = StatusPill()
    private var scanButton: ActionButton?
    private let discoveredList = UI.vstack([], spacing: 10)
    private let connectedList = UI.vstack([], spacing: 10)
    private let savedList = UI.vstack([], spacing: 10)
    private let manualPlatformPicker = MagneticSegmentedControl(
        labels: ["Android", L("鸿蒙", "HarmonyOS")]
    )
    private let manualEndpointField = NSTextField()
    private var manualConnectButton: ActionButton?
    private var manualPairButton: ActionButton?

    private var connectedDevices: [Device] = []
    private var discoveredServices: [DiscoveredWirelessService] = []
    private var isBusy = false

    init(onDevicesMutated: @escaping () -> Void, onAlert: @escaping (String, String) -> Void) {
        self.onDevicesMutated = onDevicesMutated
        self.onAlert = onAlert
        super.init()
    }

    func makeContentView() -> NSStackView {
        let content = UI.vstack([], spacing: UI.sectionGap)
        content.addFullWidth(makeDiscoveredCard())
        content.addFullWidth(makeConnectedCard())
        content.addFullWidth(makeSavedAndManualCard())
        reloadDiscoveredList()
        reloadConnectedList()
        reloadSavedList()
        return content
    }

    func makeHeaderControls() -> NSStackView {
        let scan = ActionButton(L("扫描无线设备", "Scan Wireless"), symbol: "antenna.radiowaves.left.and.right", style: .prominent) { [weak self] in
            self?.scanWirelessDevices()
        }
        scanButton = scan
        return UI.hstack([statusPill, scan], spacing: 10)
    }

    func updateConnectedDevices(_ devices: [Device]) {
        connectedDevices = devices
        // 自动记录无线已连接设备，方便下次断线后一键重连。
        for device in devices where device.isWireless {
            if let normalized = WirelessManager.normalizeEndpoint(device.serial) {
                WirelessDeviceStore.record(platform: device.platform, endpoint: normalized, label: device.label)
            }
        }
        reloadConnectedList()
        reloadDiscoveredList()
        reloadSavedList()
    }

    func refreshPlatformVisibility() {
        let showHarmony = ModuleVisibility.showHarmony
        manualPlatformPicker.isHidden = !showHarmony
        if !showHarmony {
            manualPlatformPicker.selectedSegment = 0
        }
        manualPlatformChanged()
    }

    func scanWirelessDevices() {
        guard !isBusy else { return }
        setBusy(true, message: L("正在扫描局域网无线设备…", "Scanning LAN wireless devices…"))
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WirelessManager.scanMdns()
            DispatchQueue.main.async {
                self.discoveredServices = result.services
                self.setBusy(false, message: nil)
                if let error = result.error {
                    self.statusPill.set(.failure, error)
                } else if result.services.isEmpty {
                    self.statusPill.set(.idle, L("未发现广播中的无线设备", "No wireless devices found"))
                } else {
                    self.statusPill.set(.success, L("发现 \(result.services.count) 个无线服务", "Found \(result.services.count) service(s)"))
                }
                self.reloadDiscoveredList()
            }
        }
    }

    // MARK: - 卡片构建

    private func makeDiscoveredCard() -> Card {
        let card = Card()
        card.addFullWidth(UI.cardHeader(
            symbol: "wifi.circle.fill",
            title: L("局域网发现（mDNS）", "Discovered on LAN (mDNS)"),
            detail: L("自动扫描开启「无线调试」的 Android 11+ 设备，点击即可直接连接或配对。", "Finds Android 11+ devices with Wireless Debugging enabled for one-click connect or pairing.")
        ))
        card.addFullWidth(UI.separator())
        card.addFullWidth(discoveredList)
        return card
    }

    private func makeConnectedCard() -> Card {
        let card = Card()
        card.addFullWidth(UI.cardHeader(
            symbol: "iphone.gen3.radiowaves.left.and.right",
            title: L("当前已连接设备", "Connected Devices"),
            detail: L("插线设备可一键切为无线（端口 5555）后拔掉数据线；无线设备可直接断开。", "Switch USB devices to Wi-Fi (port 5555) and unplug, or disconnect active wireless sessions.")
        ))
        card.addFullWidth(UI.separator())
        card.addFullWidth(connectedList)
        return card
    }

    private func makeSavedAndManualCard() -> Card {
        let card = Card()
        card.addFullWidth(UI.cardHeader(
            symbol: "clock.arrow.circlepath",
            title: L("常用无线设备与手动连接", "Saved Devices & Manual Connect"),
            detail: L("记住已连过的测试机地址方便一键重连；也支持手动输入 IP:端口（默认 5555）或配对码。", "Reconnect to saved test phones in one click, or enter IP:Port (default 5555) manually.")
        ))
        card.addFullWidth(UI.separator())
        card.addFullWidth(savedList)
        card.addFullWidth(UI.separator())

        manualPlatformPicker.selectedSegment = 0
        manualPlatformPicker.selectedSegmentBezelColor = UI.workbenchAccent
        manualPlatformPicker.onChange = { [weak self] _ in self?.manualPlatformChanged() }
        manualPlatformPicker.isHidden = !ModuleVisibility.showHarmony

        manualEndpointField.placeholderString = "192.168.1.x:5555"
        manualEndpointField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        manualEndpointField.setAccessibilityLabel(L("无线设备地址", "Wireless device address"))
        manualEndpointField.target = self
        manualEndpointField.action = #selector(manualEndpointSubmitted)
        manualEndpointField.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        let connectButton = ActionButton(L("连接", "Connect"), symbol: "link", style: .prominent) { [weak self] in
            self?.handleManualConnect()
        }
        let pairButton = ActionButton(L("配对…", "Pair…"), symbol: "key") { [weak self] in
            self?.promptAndroidPairing(prefilledEndpoint: self?.manualEndpointField.stringValue ?? "")
        }
        manualConnectButton = connectButton
        manualPairButton = pairButton

        let manualRow = UI.hstack([
            UI.note(L("手动连接", "Manual")),
            manualPlatformPicker,
            manualEndpointField,
            UI.spacer(),
            pairButton,
            connectButton,
        ], spacing: 8)
        card.addFullWidth(manualRow)
        return card
    }

    // MARK: - 列表刷新

    private func clearStack(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func reloadDiscoveredList() {
        clearStack(discoveredList)
        guard !discoveredServices.isEmpty else {
            discoveredList.addFullWidth(UI.note(L(
                "暂未发现局域网无线调试服务。在手机「开发者选项 → 无线调试」打开开关后，点击右上角「扫描无线设备」。",
                "No broadcasting wireless debugging services yet. Enable Wireless Debugging in Developer Options, then click Scan Wireless."
            )))
            return
        }

        for (idx, service) in discoveredServices.enumerated() {
            if idx > 0 { discoveredList.addFullWidth(UI.separator()) }
            let connectedMatch = connectedDevices.first {
                $0.isAndroid && ($0.serial == service.endpoint || $0.serial.contains(service.instanceName))
            }
            let tint: NSColor = connectedMatch != nil ? .systemGreen : (service.kind.isPairing ? .systemOrange : UI.workbenchAccent)
            let symbol = service.kind.isPairing ? "key.fill" : "wifi"
            let titleText = connectedMatch?.label ?? service.displayName
            let titleRow = UI.hstack([UI.label(titleText, size: 13.5, weight: .semibold)], spacing: 6)
            if connectedMatch != nil {
                titleRow.addArrangedSubview(UI.label(L("已连接", "Connected"), size: 11, weight: .medium, color: .systemGreen))
            } else if service.kind.isPairing {
                titleRow.addArrangedSubview(UI.label(L("待配对", "Pairing"), size: 11, weight: .medium, color: .systemOrange))
            }
            let subtitle = UI.label("\(service.endpoint) · \(service.kind.localizedLabel)", size: 11.5, color: .secondaryLabelColor)
            subtitle.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            subtitle.lineBreakMode = .byTruncatingMiddle

            let info = UI.vstack([titleRow, subtitle], spacing: 2)
            let action: NSView
            if let device = connectedMatch {
                action = ActionButton(L("断开", "Disconnect"), symbol: "wifi.slash") { [weak self] in
                    self?.performDisconnect(device)
                }
            } else if service.kind.isPairing {
                action = ActionButton(L("输入配对码…", "Pair…"), symbol: "key.fill", style: .prominent) { [weak self] in
                    self?.promptAndroidPairing(prefilledEndpoint: service.endpoint)
                }
            } else {
                action = ActionButton(L("连接", "Connect"), symbol: "link", style: .prominent) { [weak self] in
                    self?.performConnect(platform: .android, endpoint: service.endpoint, label: service.displayName)
                }
            }
            let row = UI.hstack([IconBadge(symbol: symbol, tint: tint, size: 28), info, UI.spacer(), action], spacing: 10)
            discoveredList.addFullWidth(row)
        }
    }

    private func reloadConnectedList() {
        clearStack(connectedList)
        guard !connectedDevices.isEmpty else {
            connectedList.addFullWidth(UI.note(L("当前没有已连接的设备。", "No connected devices.")))
            return
        }

        for (idx, device) in connectedDevices.enumerated() {
            if idx > 0 { connectedList.addFullWidth(UI.separator()) }
            let symbol = device.isWireless ? "wifi" : "cable.connector"
            let tint: NSColor = device.isWireless ? .systemGreen : device.platform.tint
            let modeText = device.isWireless ? "Wi-Fi" : "USB"
            let titleRow = UI.hstack([
                UI.label(device.label, size: 13.5, weight: .semibold),
                UI.label(modeText, size: 11, weight: .medium, color: device.isWireless ? .systemGreen : .secondaryLabelColor),
            ], spacing: 6)
            let subtitle = UI.label("\(device.platform.localizedName) · \(device.serial)", size: 11.5, color: .secondaryLabelColor)
            subtitle.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            subtitle.lineBreakMode = .byTruncatingMiddle
            let info = UI.vstack([titleRow, subtitle], spacing: 2)

            let button: ActionButton
            if device.isWireless {
                button = ActionButton(L("断开无线", "Disconnect"), symbol: "wifi.slash", style: .destructive) { [weak self] in
                    self?.performDisconnect(device)
                }
            } else {
                button = ActionButton(L("转无线模式", "Switch to Wi-Fi"), symbol: "wifi", style: .prominent) { [weak self] in
                    self?.performSwitchUSBToWireless(device)
                }
                button.toolTip = L("开启 5555 无线调试端口并自动连接，完成后可拔掉数据线", "Enable TCP/IP port 5555 and connect wirelessly so you can unplug USB")
            }

            let row = UI.hstack([IconBadge(symbol: symbol, tint: tint, size: 28), info, UI.spacer(), button], spacing: 10)
            connectedList.addFullWidth(row)
        }
    }

    private func reloadSavedList() {
        clearStack(savedList)
        let saved = WirelessDeviceStore.load()
        guard !saved.isEmpty else {
            savedList.addFullWidth(UI.note(L("暂无历史无线设备，成功连接一次后会自动保存在这里。", "No saved wireless devices yet. Devices appear here automatically after connecting.")))
            return
        }

        for (idx, item) in saved.enumerated() {
            if idx > 0 { savedList.addFullWidth(UI.separator()) }
            let platform = item.devicePlatform
            let connectedMatch = connectedDevices.first { $0.platform == platform && $0.serial == item.endpoint }
            let titleRow = UI.hstack([UI.label(item.label, size: 13, weight: .semibold)], spacing: 6)
            if connectedMatch != nil {
                titleRow.addArrangedSubview(UI.label(L("已连接", "Connected"), size: 11, weight: .medium, color: .systemGreen))
            }
            let subtitle = UI.label("\(platform.localizedName) · \(item.endpoint)", size: 11.5, color: .secondaryLabelColor)
            subtitle.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            let info = UI.vstack([titleRow, subtitle], spacing: 2)

            var actions: [NSView] = []
            if let device = connectedMatch {
                actions.append(ActionButton(L("断开", "Disconnect"), symbol: "wifi.slash") { [weak self] in
                    self?.performDisconnect(device)
                })
            } else {
                if let host = WirelessManager.extractHost(from: item.endpoint) {
                    let changePort = ActionButton(L("换端口", "Port"), symbol: "number") { [weak self] in
                        self?.prefillHostForNewPort(platform: platform, host: host)
                    }
                    changePort.toolTip = L("保留 IP（\(host)），直接输入手机无线调试的新端口后按回车连接", "Keep IP (\(host)) and type the new wireless debugging port, then press Return")
                    actions.append(changePort)
                }
                actions.append(ActionButton(L("重连", "Reconnect"), symbol: "link") { [weak self] in
                    self?.performConnect(platform: platform, endpoint: item.endpoint, label: item.label)
                })
            }
            let forget = ActionButton(L("移除记录", "Forget"), symbol: "trash", style: .icon) { [weak self] in
                WirelessDeviceStore.remove(platform: platform, endpoint: item.endpoint)
                self?.reloadSavedList()
            }
            actions.append(forget)
            let row = UI.hstack([
                IconBadge(symbol: "iphone", tint: platform.tint, size: 26),
                info,
                UI.spacer(),
            ] + actions, spacing: 8)
            savedList.addFullWidth(row)
        }
    }

    // MARK: - 交互操作

    private func setBusy(_ busy: Bool, message: String?) {
        isBusy = busy
        scanButton?.isEnabled = !busy
        manualConnectButton?.isEnabled = !busy
        manualPairButton?.isEnabled = !busy
        if let message {
            statusPill.set(.running, message)
        }
    }

    @objc private func manualPlatformChanged() {
        manualPairButton?.isHidden = manualPlatformPicker.selectedSegment != 0
    }

    @objc private func manualEndpointSubmitted() {
        handleManualConnect()
    }

    private func prefillHostForNewPort(platform: Device.Platform, host: String) {
        if !manualPlatformPicker.isHidden {
            manualPlatformPicker.selectedSegment = platform == .harmony ? 1 : 0
            manualPlatformChanged()
        }
        let prefix = "\(host):"
        manualEndpointField.stringValue = prefix
        manualEndpointField.window?.makeFirstResponder(manualEndpointField)
        if let editor = manualEndpointField.currentEditor() {
            let end = (prefix as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
    }

    private func handleManualConnect() {
        let platform: Device.Platform = (!manualPlatformPicker.isHidden && manualPlatformPicker.selectedSegment == 1) ? .harmony : .android
        guard let endpoint = WirelessManager.normalizeEndpoint(manualEndpointField.stringValue) else {
            onAlert(L("地址格式无效", "Invalid Address"),
                    L("请输入有效的局域网地址，例如 192.168.1.105 或 192.168.1.105:5555。", "Enter a valid LAN IP or IP:Port, e.g. 192.168.1.105 or 192.168.1.105:5555."))
            return
        }
        performConnect(platform: platform, endpoint: endpoint, label: nil)
    }

    private func promptAndroidPairing(prefilledEndpoint: String) {
        let alert = NSAlert()
        alert.messageText = L("Android 无线调试配对", "Pair Android Wireless Debugging")
        alert.informativeText = L(
            "在手机「开发者选项 → 无线调试 → 使用配对码配对设备」查看配对端口与 6 位配对码。",
            "Open Developer Options → Wireless Debugging → Pair device with pairing code on your phone."
        )
        let endpointField = NSTextField(string: prefilledEndpoint)
        endpointField.placeholderString = "192.168.1.x:37000"
        endpointField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let codeField = NSTextField(string: "")
        codeField.placeholderString = L("6 位配对码", "6-digit pairing code")
        codeField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)

        let form = UI.vstack([
            UI.note(L("配对地址（IP:端口）", "Pairing Address (IP:Port)")),
            endpointField,
            UI.note(L("配对码", "Pairing Code")),
            codeField,
        ], spacing: 6)
        form.frame = NSRect(x: 0, y: 0, width: 320, height: 102)
        endpointField.widthAnchor.constraint(equalToConstant: 320).isActive = true
        codeField.widthAnchor.constraint(equalToConstant: 320).isActive = true
        alert.accessoryView = form
        alert.addButton(withTitle: L("配对", "Pair"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let endpoint = WirelessManager.normalizeEndpoint(endpointField.stringValue) else {
            onAlert(L("配对地址无效", "Invalid Pairing Address"), L("请填写完整的 IP:端口。", "Please enter a valid IP:Port."))
            return
        }
        let code = codeField.stringValue
        performPairAndroid(endpoint: endpoint, code: code)
    }

    private func performConnect(platform: Device.Platform, endpoint: String, label: String?) {
        guard !isBusy else { return }
        setBusy(true, message: L("正在连接 \(endpoint)…", "Connecting \(endpoint)…"))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = WirelessManager.connect(platform: platform, endpoint: endpoint, label: label)
            DispatchQueue.main.async {
                guard let self else { return }
                self.setBusy(false, message: nil)
                let pillState: StatusPill.State = !result.success ? .failure : (result.needsAuthorization ? .warning : .success)
                self.statusPill.set(pillState, result.message)
                if result.success {
                    self.manualEndpointField.stringValue = ""
                    self.reloadSavedList()
                    self.onDevicesMutated()
                    if result.needsAuthorization {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                            self?.onDevicesMutated()
                        }
                    }
                } else {
                    self.onAlert(L("无线连接失败", "Wireless Connection Failed"), result.message)
                }
            }
        }
    }

    private func performPairAndroid(endpoint: String, code: String) {
        guard !isBusy else { return }
        setBusy(true, message: L("正在配对 \(endpoint)…", "Pairing \(endpoint)…"))
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WirelessManager.pairAndroid(endpoint: endpoint, code: code)
            DispatchQueue.main.async {
                self.setBusy(false, message: nil)
                self.statusPill.set(result.success ? .success : .failure, result.message)
                if result.success {
                    self.scanWirelessDevices()
                    self.onDevicesMutated()
                } else {
                    self.onAlert(L("无线配对失败", "Wireless Pairing Failed"), result.message)
                }
            }
        }
    }

    private func performDisconnect(_ device: Device) {
        guard !isBusy else { return }
        setBusy(true, message: L("正在断开 \(device.label)…", "Disconnecting \(device.label)…"))
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WirelessManager.disconnect(platform: device.platform, serial: device.serial)
            DispatchQueue.main.async {
                self.setBusy(false, message: nil)
                self.statusPill.set(result.success ? .success : .failure, result.message)
                self.onDevicesMutated()
            }
        }
    }

    private func performSwitchUSBToWireless(_ device: Device) {
        guard !isBusy else { return }
        setBusy(true, message: L("正在为 \(device.label) 开启无线调试…", "Enabling Wi-Fi debugging on \(device.label)…"))
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WirelessManager.switchUSBToWireless(device)
            DispatchQueue.main.async {
                self.setBusy(false, message: nil)
                self.statusPill.set(result.success ? .success : .failure, result.message)
                if result.success {
                    self.reloadSavedList()
                    self.onDevicesMutated()
                } else {
                    self.onAlert(L("切换无线模式失败", "Switch to Wi-Fi Failed"), result.message)
                }
            }
        }
    }
}
