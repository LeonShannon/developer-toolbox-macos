import AppKit
import Darwin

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

// MARK: - 无线调试诊断日志（复用 AppLog，同步写入 toolbox.log 与 wireless.log）

enum WirelessLog {
    static var logFileURL: URL { AppLog.wirelessLogURL }
    static var displayPath: String { AppLog.displayPath(for: AppLog.wirelessLogURL) }

    static func makeSessionID(prefix: String) -> String {
        AppLog.makeSessionID(prefix: prefix)
    }

    static func write(
        _ message: String,
        level: String = "INFO",
        session: String? = nil,
        to customFileURL: URL? = nil,
        bypassRuntimeGuard: Bool = false
    ) {
        let parsedLevel = AppLog.Level(rawValue: level) ?? .info
        AppLog.write(
            message,
            level: parsedLevel,
            category: .wireless,
            session: session,
            to: customFileURL,
            bypassRuntimeGuard: bypassRuntimeGuard
        )
    }

    static func compactOutput(_ output: String, maxLength: Int = 600) -> String {
        AppLog.compactOutput(output, maxLength: maxLength)
    }

    static func runCommand(
        _ executable: URL,
        _ arguments: [String],
        timeout: TimeInterval? = nil,
        session: String? = nil,
        redactedArguments: [String]? = nil
    ) -> (status: Int32, output: String) {
        AppLog.runCommand(
            executable,
            arguments,
            timeout: timeout,
            category: .wireless,
            session: session,
            redactedArguments: redactedArguments
        )
    }

    static func runUnitSelfTest() -> Bool {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-wireless-log-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("wireless.log")

        write("hello wireless", level: "INFO", session: "switch#test01", to: fileURL, bypassRuntimeGuard: true)
        write("second line", level: "WARN", session: "switch#test01", to: fileURL, bypassRuntimeGuard: true)
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8),
              content.contains("[INFO] [wireless] [switch#test01] hello wireless"),
              content.contains("[WARN] [wireless] [switch#test01] second line"),
              compactOutput("line1\nline2\n") == "line1 | line2",
              compactOutput("   ") == "<empty>" else {
            return false
        }
        return true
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

    private static let ignoredInterfacePrefixes = [
        "lo", "tun", "tap", "ppp", "rmnet", "ccmni", "dummy", "veth",
        "p2p", "rndis", "bt-pan", "sit", "ip6tnl", "clat", "v4-", "utun", "awdl", "llw", "bridge", "ap",
    ]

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

    /// 从 `adb devices -l` 输出中解析指定目标的连接状态（device / unauthorized / offline）。
    static func androidTargetState(for endpoint: String, in output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.lowercased().hasPrefix("list of") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, fields[0] == endpoint else { continue }
            return fields[1]
        }
        return nil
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

    private static let devRegex = try! NSRegularExpression(pattern: #"\bdev\s+([^\s]+)"#)
    private static let srcRegex = try! NSRegularExpression(pattern: #"\bsrc\s+(\d{1,3}(?:\.\d{1,3}){3})\b"#)
    private static let inetRegex = try! NSRegularExpression(pattern: #"\binet\s+(?:addr:)?(\d{1,3}(?:\.\d{1,3}){3})(?:/\d+)?\b"#)
    private static let ipAddrHeaderRegex = try! NSRegularExpression(pattern: #"^\d+:\s+([^:@\s]+)"#)
    private static let ifconfigHeaderRegex = try! NSRegularExpression(pattern: #"^([A-Za-z][A-Za-z0-9._-]*)(?::\s+flags=|\s+Link encap:)"#)
    private static let plainIPRegex = try! NSRegularExpression(pattern: #"^\d{1,3}(?:\.\d{1,3}){3}$"#)

    /// 从 `ip route` / `ip addr` / `ifconfig` / `getprop` 输出中提取候选局域网 IPv4（自动过滤 VPN/蜂窝/虚拟网卡并按置信度排序）。
    static func parseIPv4Candidates(from output: String) -> [String] {
        var scored: [(ip: String, score: Int, order: Int)] = []
        var order = 0
        var currentInterface: String?

        func addCandidate(_ ip: String, iface: String?, sourceBonus: Int) {
            guard let octets = parseIPv4Octets(ip), isUsableLANOctets(octets) else { return }
            if let iface, isIgnoredInterface(iface) { return }
            var score = sourceBonus
            if let iface, isPreferredWiFiInterface(iface) { score += 40 }
            if isPrivateRFC1918Octets(octets) { score += 30 }
            if octets.0 == 192 && octets.1 == 168 { score += 10 }
            scored.append((ip: ip, score: score, order: order))
            order += 1
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let nsRange = NSRange(location: 0, length: line.utf16.count)

            if let match = Self.ipAddrHeaderRegex.firstMatch(in: line, range: nsRange),
               let r = Range(match.range(at: 1), in: line) {
                currentInterface = String(line[r])
                continue
            }
            if let match = Self.ifconfigHeaderRegex.firstMatch(in: line, range: nsRange),
               let r = Range(match.range(at: 1), in: line) {
                currentInterface = String(line[r])
                continue
            }
            if let srcMatch = Self.srcRegex.firstMatch(in: line, range: nsRange),
               let ipRange = Range(srcMatch.range(at: 1), in: line) {
                var iface: String?
                if let devMatch = Self.devRegex.firstMatch(in: line, range: nsRange),
                   let devRange = Range(devMatch.range(at: 1), in: line) {
                    iface = String(line[devRange])
                }
                addCandidate(String(line[ipRange]), iface: iface, sourceBonus: 20)
                continue
            }
            if let inetMatch = Self.inetRegex.firstMatch(in: line, range: nsRange),
               let ipRange = Range(inetMatch.range(at: 1), in: line) {
                addCandidate(String(line[ipRange]), iface: currentInterface, sourceBonus: 15)
                continue
            }
            if Self.plainIPRegex.firstMatch(in: line, range: nsRange) != nil {
                addCandidate(line, iface: nil, sourceBonus: 5)
            }
        }

        var bestByIP: [String: (score: Int, order: Int)] = [:]
        for item in scored {
            if let existing = bestByIP[item.ip] {
                if item.score > existing.score {
                    bestByIP[item.ip] = (score: item.score, order: existing.order)
                }
            } else {
                bestByIP[item.ip] = (score: item.score, order: item.order)
            }
        }

        return bestByIP
            .sorted { lhs, rhs in
                if lhs.value.score != rhs.value.score { return lhs.value.score > rhs.value.score }
                return lhs.value.order < rhs.value.order
            }
            .map(\.key)
    }

    /// 从 `ip route` / `ip addr` / `ifconfig` 输出中提取最佳局域网 IPv4。
    static func parseIPv4(from output: String) -> String? {
        parseIPv4Candidates(from: output).first
    }

    /// 结合 Mac 本机网段对手机候选 IPv4 排序，优先选择与 Mac 同 `/24` 网段的地址。
    static func rankCandidateIPs(_ candidates: [String], macIPs: [String]) -> [String] {
        var unique: [String] = []
        var seen = Set<String>()
        for ip in candidates where isUsableLANIPv4(ip) && seen.insert(ip).inserted {
            unique.append(ip)
        }
        return unique.enumerated()
            .sorted { lhs, rhs in
                let ls = candidateScore(lhs.element, macIPs: macIPs)
                let rs = candidateScore(rhs.element, macIPs: macIPs)
                if ls != rs { return ls > rs }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func candidateScore(_ ip: String, macIPs: [String]) -> Int {
        var score = 0
        if macIPs.contains(where: { isSameSlash24Subnet($0, ip) }) { score += 100 }
        if isPrivateRFC1918(ip) { score += 50 }
        if ip.hasPrefix("192.168.") { score += 20 }
        else if ip.hasPrefix("10.") || ip.hasPrefix("172.") { score += 10 }
        return score
    }

    @inline(__always)
    private static func parseIPv4Octets(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var o0: UInt8 = 0, o1: UInt8 = 0, o2: UInt8 = 0, o3: UInt8 = 0
        var part = 0
        var value = 0
        var digits = 0
        for byte in ip.utf8 {
            if byte == 46 { // '.'
                guard digits > 0, part < 3 else { return nil }
                switch part {
                case 0: o0 = UInt8(value)
                case 1: o1 = UInt8(value)
                default: o2 = UInt8(value)
                }
                part += 1
                value = 0
                digits = 0
            } else if byte >= 48 && byte <= 57 {
                value = value * 10 + Int(byte - 48)
                if value > 255 { return nil }
                digits += 1
            } else {
                return nil
            }
        }
        guard part == 3, digits > 0 else { return nil }
        o3 = UInt8(value)
        return (o0, o1, o2, o3)
    }

    @inline(__always)
    private static func isPrivateRFC1918Octets(_ o: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        o.0 == 10 || (o.0 == 172 && o.1 >= 16 && o.1 <= 31) || (o.0 == 192 && o.1 == 168)
    }

    @inline(__always)
    private static func isUsableLANOctets(_ o: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        if o.0 == 127 || o.0 == 0 { return false }
        if o.0 == 169 && o.1 == 254 { return false }
        return true
    }

    static func isSameSlash24Subnet(_ ipA: String, _ ipB: String) -> Bool {
        guard let a = parseIPv4Octets(ipA), let b = parseIPv4Octets(ipB) else { return false }
        return a.0 == b.0 && a.1 == b.1 && a.2 == b.2
    }

    static func isPrivateRFC1918(_ ip: String) -> Bool {
        guard let o = parseIPv4Octets(ip) else { return false }
        return isPrivateRFC1918Octets(o)
    }

    private static func isIgnoredInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ignoredInterfacePrefixes.contains { lower.hasPrefix($0) }
    }

    private static func isPreferredWiFiInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("wlan") || lower.hasPrefix("wifi") || lower.hasPrefix("en") || lower.hasPrefix("eth")
    }

    private static func isUsableLANIPv4(_ ip: String) -> Bool {
        guard let o = parseIPv4Octets(ip) else { return false }
        return isUsableLANOctets(o)
    }

    /// 零子进程毫秒级读取 Mac 本机活动局域网 IPv4（优先 en0/en1 与 RFC1918）。
    static func localMacLANIPv4s() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var scored: [(ip: String, score: Int)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            guard !isIgnoredInterface(name) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: buffer)
            guard isUsableLANIPv4(ip) else { continue }
            var score = 0
            if name == "en0" { score += 50 }
            else if name.hasPrefix("en") { score += 30 }
            if isPrivateRFC1918(ip) { score += 40 }
            scored.append((ip: ip, score: score))
        }

        var seen = Set<String>()
        return scored
            .sorted { $0.score > $1.score }
            .map(\.ip)
            .filter { seen.insert($0).inserted }
    }

    /// `adb tcpip` / `hdc tmode port` 返回非 0 或超时时，判断是否仍值得用 TCP 探针检测端口是否已实际打开。
    static func shouldProbeAfterModeSwitchFailure(_ output: String) -> Bool {
        let lowered = output.lowercased()
        let fatalHints = [
            "no devices",
            "device not found",
            "unauthorized",
            "more than one device",
            "cannot find target",
            "target not found",
            "not supported",
            "permission denied",
        ]
        return !fatalHints.contains { lowered.contains($0) }
    }

    /// 非阻塞 POSIX TCP 端口探针，毫秒级确认设备端 `adbd` / `hdcd` 是否已监听目标端口。
    static func isTCPPortOpen(host: String, port: Int, timeoutMilliseconds: Int32 = 350) -> Bool {
        probeTCPPort(host: host, port: port, timeoutMilliseconds: timeoutMilliseconds).open
    }

    private static func probeTCPPort(host: String, port: Int, timeoutMilliseconds: Int32 = 350) -> (open: Bool, reason: String) {
        guard (1...65535).contains(port) else { return (false, "invalid port \(port)") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return (false, "invalid IPv4 \(host)") }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (false, "socket errno=\(errno) (\(String(cString: strerror(errno))))") }
        defer { close(fd) }

        let existingFlags = fcntl(fd, F_GETFL, 0)
        guard existingFlags >= 0, fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK) == 0 else {
            return (false, "fcntl errno=\(errno) (\(String(cString: strerror(errno))))")
        }

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 { return (true, "connected") }
        let connectErr = errno
        guard connectErr == EINPROGRESS else {
            return (false, "connect errno=\(connectErr) (\(String(cString: strerror(connectErr))))")
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = Darwin.poll(&pfd, 1, timeoutMilliseconds)
        if pollResult == 0 { return (false, "poll timeout (\(timeoutMilliseconds)ms)") }
        guard pollResult > 0 else {
            let pollErr = errno
            return (false, "poll errno=\(pollErr) (\(String(cString: strerror(pollErr))))")
        }

        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0 else {
            let optErr = errno
            return (false, "getsockopt errno=\(optErr) (\(String(cString: strerror(optErr))))")
        }
        if socketError == 0 { return (true, "connected") }
        return (false, "so_error=\(socketError) (\(String(cString: strerror(socketError))))")
    }

    /// 轮询等待候选 IP 中任意一个的 TCP 端口进入监听状态，返回最先就绪的 IP。
    private static func waitForReadyHost(
        candidates: [String],
        port: Int,
        timeout: TimeInterval = 6.0,
        session: String? = nil
    ) -> String? {
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(timeout)
        var interval: TimeInterval = 0.2
        var rounds = 0
        var lastReasons: [String: String] = [:]
        repeat {
            rounds += 1
            for host in candidates {
                let probe = probeTCPPort(host: host, port: port, timeoutMilliseconds: 300)
                lastReasons[host] = probe.reason
                if probe.open {
                    let elapsedMs = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
                    WirelessLog.write("waitForReadyHost: \(host):\(port) OPEN after \(rounds) round(s) (\(elapsedMs)ms)", session: session)
                    return host
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(interval, remaining))
            interval = min(interval + 0.1, 0.5)
        } while Date() < deadline
        let elapsedMs = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
        let detail = candidates.map { "\($0):\(port)=\(lastReasons[$0] ?? "unknown")" }.joined(separator: "; ")
        WirelessLog.write("waitForReadyHost: TIMEOUT after \(rounds) round(s) (\(elapsedMs)ms) [\(detail)]", level: "WARN", session: session)
        return nil
    }

    private static func collectAndroidIPs(serial: String, macIPs: [String], session: String? = nil) -> [String] {
        var collected: [String] = []
        let primaryCommands: [[String]] = [
            ["-s", serial, "shell", "ip", "-f", "inet", "addr", "show", "wlan0"],
            ["-s", serial, "shell", "ip", "route"],
        ]
        for args in primaryCommands {
            let out = WirelessLog.runCommand(Paths.adb, args, timeout: 3.5, session: session).output
            collected.append(contentsOf: parseIPv4Candidates(from: out))
        }
        var ranked = rankCandidateIPs(collected, macIPs: macIPs)
        // 如果主命令没拿到与 Mac 同网段的地址（例如 wlan1 或精简 ROM），继续补扫其他方式。
        let hasSameSubnet = ranked.contains { ip in macIPs.contains { isSameSlash24Subnet($0, ip) } }
        if ranked.isEmpty || !hasSameSubnet {
            WirelessLog.write("collectAndroidIPs: primary candidates=\(ranked) lack same /24 subnet as macIPs=\(macIPs), running fallback commands", session: session)
            let fallbackCommands: [[String]] = [
                ["-s", serial, "shell", "ip", "-4", "addr", "show"],
                ["-s", serial, "shell", "ifconfig", "wlan0"],
                ["-s", serial, "shell", "getprop", "dhcp.wlan0.ipaddress"],
            ]
            for args in fallbackCommands {
                let out = WirelessLog.runCommand(Paths.adb, args, timeout: 3.5, session: session).output
                collected.append(contentsOf: parseIPv4Candidates(from: out))
            }
            ranked = rankCandidateIPs(collected, macIPs: macIPs)
        }
        return ranked
    }

    private static func collectHarmonyIPs(serial: String, macIPs: [String], session: String? = nil) -> [String] {
        var collected: [String] = []
        let primaryCommands: [[String]] = [
            ["-t", serial, "shell", "ifconfig", "wlan0"],
            ["-t", serial, "shell", "ip", "-f", "inet", "addr", "show", "wlan0"],
            ["-t", serial, "shell", "ip", "route"],
        ]
        for args in primaryCommands {
            let out = WirelessLog.runCommand(Paths.hdc, args, timeout: 3.5, session: session).output
            collected.append(contentsOf: parseIPv4Candidates(from: out))
        }
        var ranked = rankCandidateIPs(collected, macIPs: macIPs)
        let hasSameSubnet = ranked.contains { ip in macIPs.contains { isSameSlash24Subnet($0, ip) } }
        if ranked.isEmpty || !hasSameSubnet {
            WirelessLog.write("collectHarmonyIPs: primary candidates=\(ranked) lack same /24 subnet as macIPs=\(macIPs), running fallback commands", session: session)
            let fallbackCommands: [[String]] = [
                ["-t", serial, "shell", "ifconfig"],
                ["-t", serial, "shell", "ip", "-4", "addr", "show"],
            ]
            for args in fallbackCommands {
                let out = WirelessLog.runCommand(Paths.hdc, args, timeout: 3.5, session: session).output
                collected.append(contentsOf: parseIPv4Candidates(from: out))
            }
            ranked = rankCandidateIPs(collected, macIPs: macIPs)
        }
        return ranked
    }

    private static func diagnoseSwitchFailure(
        candidates: [String],
        port: Int,
        macIPs: [String],
        lastError: String,
        portWasOpen: Bool = false
    ) -> String {
        guard let first = candidates.first else {
            return lastError
        }
        if !macIPs.isEmpty && !candidates.contains(where: { ip in macIPs.contains { isSameSlash24Subnet($0, ip) } }) {
            let macText = macIPs.first ?? ""
            return L(
                "连接 \(first):\(port) 失败：手机 IP（\(first)）与 Mac（\(macText)）不在同一网段。请检查是否连了不同 Wi-Fi、开启了 VPN 或手机热点。",
                "Failed to reach \(first):\(port): device IP (\(first)) and Mac (\(macText)) are on different subnets. Check Wi-Fi, VPN, or hotspot."
            )
        }
        let lowered = lastError.lowercased()
        if portWasOpen && (lowered.contains("no route to host") || lowered.contains("unreachable") || lowered.contains("operation not permitted")) {
            return L(
                "端口 \(first):\(port) 已开启且工具箱可直连，但后台 adb/hdc 服务返回 No route to host，通常是被 macOS「本地网络」权限或代理拦截。请到「系统设置 → 隐私与安全性 → 本地网络」勾选开发工具箱与终端/IDE，或在终端执行 adb kill-server 后重试。",
                "Port \(first):\(port) is open and reachable, but the background adb/hdc server got No route to host (typically blocked by macOS Local Network privacy or a proxy). Enable Local Network access in System Settings → Privacy & Security → Local Network, or run `adb kill-server` and retry."
            )
        }
        if lowered.contains("connection refused") || lowered.contains("refused") {
            return L(
                "连接 \(first):\(port) 被拒绝：设备端无线调试端口尚未就绪或被系统关闭，请重新插拔数据线或开关开发者选项里的无线调试后重试。",
                "Connection to \(first):\(port) refused: wireless debugging port is closed or not ready. Toggle Wireless Debugging or retry."
            )
        }
        if lowered.contains("timed out") || lowered.contains("timeout") || lowered.contains("route to host") || lowered.contains("unreachable") {
            return L(
                "连接 \(first):\(port) 超时：可能路由器开启了 AP 隔离、设备处于锁屏休眠，或防火墙拦截了 \(port) 端口。",
                "Connection to \(first):\(port) timed out: check router AP isolation, wake the screen, or allow port \(port) in firewall."
            )
        }
        return lastError
    }

    static func scanMdns() -> (services: [DiscoveredWirelessService], error: String?) {
        let session = WirelessLog.makeSessionID(prefix: "mdns")
        guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
            WirelessLog.write("adb not executable at \(Paths.adb.path)", level: "ERROR", session: session)
            return ([], L("未找到 adb，请确认已安装 Android SDK Platform-Tools。", "adb not found. Please install Android SDK Platform-Tools."))
        }
        let result = WirelessLog.runCommand(Paths.adb, ["mdns", "services"], timeout: 5.0, session: session)
        if result.status != 0 {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return ([], detail.isEmpty ? L("mDNS 扫描失败。", "mDNS scan failed.") : detail)
        }
        let services = parseMdnsServices(result.output)
        WirelessLog.write("mDNS discovered \(services.count) service(s): \(services.map(\.endpoint))", session: session)
        return (services, nil)
    }

    static func connect(platform: Device.Platform, endpoint: String, label: String? = nil, session: String? = nil) -> ActionResult {
        let activeSession = session ?? WirelessLog.makeSessionID(prefix: "conn")
        if session == nil {
            WirelessLog.write("connect start: platform=\(platform.rawValue) endpoint=\(endpoint) label=\(label ?? "-")", session: activeSession)
        }
        let result = connectAttempt(
            platform: platform,
            endpoint: endpoint,
            label: label,
            allowOfflineRepair: true,
            allowServerRestart: true,
            session: activeSession
        )
        if session == nil {
            WirelessLog.write("connect end: success=\(result.success) needsAuth=\(result.needsAuthorization) message=\(result.message)", level: result.success ? "INFO" : "ERROR", session: activeSession)
        }
        return result
    }

    static func splitHostPort(_ endpoint: String) -> (host: String, port: Int)? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":") else { return nil }
        let host = String(trimmed[..<colon])
        let portString = String(trimmed[trimmed.index(after: colon)...])
        guard !host.isEmpty, let port = Int(portString), (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    static func isLocalNetworkBlockError(_ message: String) -> Bool {
        let lowered = message.lowercased()
        let hints = [
            "no route to host",
            "operation not permitted",
            "host is down",
            "network is unreachable",
        ]
        return hints.contains { lowered.contains($0) }
    }

    static func isHarmonyConnectSuccess(status: Int32, output: String) -> Bool {
        guard status == 0 else { return false }
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = text.lowercased()
        if lowered.contains("[fail]") || lowered.contains("fail") {
            return false
        }
        return text.isEmpty
            || lowered.contains("connect ok")
            || lowered.contains("already connected")
            || lowered.contains("target is connected")
    }

    private static func connectAttempt(
        platform: Device.Platform,
        endpoint: String,
        label: String?,
        allowOfflineRepair: Bool,
        allowServerRestart: Bool,
        session: String?
    ) -> ActionResult {
        switch platform {
        case .android:
            guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
                WirelessLog.write("adb not executable at \(Paths.adb.path)", level: "ERROR", session: session)
                return ActionResult(success: false, message: L("未找到 adb。", "adb not found."), endpoint: nil)
            }
            let result = WirelessLog.runCommand(Paths.adb, ["connect", endpoint], timeout: 6.0, session: session)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = text.lowercased()
            let ok = result.status == 0
                && (lowered.contains("connected to") || lowered.contains("already connected"))
                && !lowered.contains("cannot connect")
                && !lowered.contains("failed to connect")
            if ok {
                let devicesOut = WirelessLog.runCommand(Paths.adb, ["devices", "-l"], timeout: 3.0, session: session).output
                let parsedState = androidTargetState(for: endpoint, in: devicesOut)
                WirelessLog.write("androidTargetState(\(endpoint)) = \(parsedState ?? "<missing>")", session: session)
                if let state = parsedState {
                    let s = state.lowercased()
                    if s == "offline" && allowOfflineRepair {
                        WirelessLog.write("target \(endpoint) is offline; attempting disconnect + reconnect", level: "WARN", session: session)
                        _ = WirelessLog.runCommand(Paths.adb, ["disconnect", endpoint], timeout: 3.0, session: session)
                        Thread.sleep(forTimeInterval: 0.25)
                        return connectAttempt(
                            platform: .android,
                            endpoint: endpoint,
                            label: label,
                            allowOfflineRepair: false,
                            allowServerRestart: allowServerRestart,
                            session: session
                        )
                    }
                    if s == "unauthorized" {
                        return ActionResult(
                            success: true,
                            message: L("已连上 \(endpoint)，请在手机上点击「允许 USB/无线调试」授权", "Connected \(endpoint) — tap Allow on your device"),
                            endpoint: endpoint,
                            needsAuthorization: true
                        )
                    }
                    if s == "offline" {
                        return ActionResult(
                            success: false,
                            message: L("设备 \(endpoint) 当前处于 offline 僵死状态，请开关手机无线调试后重试。", "Device \(endpoint) is offline. Toggle Wireless Debugging and retry."),
                            endpoint: nil
                        )
                    }
                }
                WirelessDeviceStore.record(platform: .android, endpoint: endpoint, label: label)
                return ActionResult(success: true, message: L("已无线连接 \(endpoint)", "Connected to \(endpoint)"), endpoint: endpoint)
            }
            if allowServerRestart && isLocalNetworkBlockError(lowered),
               let (host, port) = splitHostPort(endpoint),
               probeTCPPort(host: host, port: port, timeoutMilliseconds: 400).open {
                WirelessLog.write(
                    "adb connect hit local-network error ('\(text)') while direct TCP probe to \(endpoint) succeeded; restarting adb server to inherit Local Network permission",
                    level: "WARN",
                    session: session
                )
                _ = WirelessLog.runCommand(Paths.adb, ["kill-server"], timeout: 4.0, session: session)
                _ = WirelessLog.runCommand(Paths.adb, ["start-server"], timeout: 6.0, session: session)
                return connectAttempt(
                    platform: .android,
                    endpoint: endpoint,
                    label: label,
                    allowOfflineRepair: allowOfflineRepair,
                    allowServerRestart: false,
                    session: session
                )
            }
            return ActionResult(success: false, message: text.isEmpty ? L("连接 \(endpoint) 失败", "Failed to connect to \(endpoint)") : text, endpoint: nil)

        case .harmony:
            guard FileManager.default.isExecutableFile(atPath: Paths.hdc.path) else {
                WirelessLog.write("hdc not executable at \(Paths.hdc.path)", level: "ERROR", session: session)
                return ActionResult(success: false, message: L("未找到 hdc（请确认已安装 DevEco Studio）。", "hdc not found (DevEco Studio required)."), endpoint: nil)
            }
            let result = WirelessLog.runCommand(Paths.hdc, ["tconn", endpoint], timeout: 6.0, session: session)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = isHarmonyConnectSuccess(status: result.status, output: text)
            if ok {
                let targetsOut = WirelessLog.runCommand(Paths.hdc, ["list", "targets", "-v"], timeout: 3.0, session: session).output
                let parsedState = harmonyTargetState(for: endpoint, in: targetsOut)
                WirelessLog.write("harmonyTargetState(\(endpoint)) = \(parsedState ?? "<missing>")", session: session)
                if let state = parsedState {
                    if state.caseInsensitiveCompare("Offline") == .orderedSame && allowOfflineRepair {
                        WirelessLog.write("harmony target \(endpoint) is Offline; attempting tconn -remove + reconnect", level: "WARN", session: session)
                        _ = WirelessLog.runCommand(Paths.hdc, ["tconn", endpoint, "-remove"], timeout: 3.0, session: session)
                        Thread.sleep(forTimeInterval: 0.25)
                        return connectAttempt(
                            platform: .harmony,
                            endpoint: endpoint,
                            label: label,
                            allowOfflineRepair: false,
                            allowServerRestart: allowServerRestart,
                            session: session
                        )
                    }
                    if state.caseInsensitiveCompare("Unauthorized") == .orderedSame {
                        WirelessDeviceStore.record(platform: .harmony, endpoint: endpoint, label: label)
                        return ActionResult(
                            success: true,
                            message: L("已连上 \(endpoint)，请在鸿蒙手机上点击「允许/信任」授权调试", "Connected \(endpoint) — tap Allow/Trust on your HarmonyOS device"),
                            endpoint: endpoint,
                            needsAuthorization: true
                        )
                    }
                    if state.caseInsensitiveCompare("Offline") == .orderedSame {
                        return ActionResult(
                            success: false,
                            message: L("鸿蒙设备 \(endpoint) 处于 Offline 状态，请重新开启无线调试后重试。", "HarmonyOS device \(endpoint) is Offline. Re-enable wireless debugging and retry."),
                            endpoint: nil
                        )
                    }
                }
                WirelessDeviceStore.record(platform: .harmony, endpoint: endpoint, label: label)
                return ActionResult(success: true, message: L("已无线连接 \(endpoint)", "Connected to \(endpoint)"), endpoint: endpoint)
            }
            return ActionResult(success: false, message: text.isEmpty ? L("连接 \(endpoint) 失败", "Failed to connect to \(endpoint)") : text, endpoint: nil)
        }
    }

    static func pairAndroid(endpoint: String, code: String) -> ActionResult {
        let session = WirelessLog.makeSessionID(prefix: "pair")
        WirelessLog.write("pairAndroid start: endpoint=\(endpoint)", session: session)
        guard FileManager.default.isExecutableFile(atPath: Paths.adb.path) else {
            WirelessLog.write("adb not executable at \(Paths.adb.path)", level: "ERROR", session: session)
            return ActionResult(success: false, message: L("未找到 adb。", "adb not found."), endpoint: nil)
        }
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            return ActionResult(success: false, message: L("请输入配对码。", "Please enter the pairing code."), endpoint: nil)
        }
        let result = WirelessLog.runCommand(
            Paths.adb,
            ["pair", endpoint, cleanCode],
            timeout: 10.0,
            session: session,
            redactedArguments: ["pair", endpoint, "******"]
        )
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = result.status == 0 && text.localizedCaseInsensitiveContains("successfully paired")
        WirelessLog.write("pairAndroid end: success=\(ok)", level: ok ? "INFO" : "ERROR", session: session)
        if ok {
            return ActionResult(success: true, message: L("配对成功，正在扫描可连接端口…", "Paired successfully. Scanning connect port…"), endpoint: endpoint)
        }
        return ActionResult(success: false, message: text.isEmpty ? L("配对失败，请核对端口与配对码。", "Pairing failed. Check the port and code.") : text, endpoint: nil)
    }

    static func disconnect(platform: Device.Platform, serial: String) -> ActionResult {
        let session = WirelessLog.makeSessionID(prefix: "disc")
        WirelessLog.write("disconnect start: platform=\(platform.rawValue) serial=\(serial)", session: session)
        switch platform {
        case .android:
            let result = WirelessLog.runCommand(Paths.adb, ["disconnect", serial], timeout: 5.0, session: session)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return ActionResult(
                success: result.status == 0,
                message: result.status == 0 ? L("已断开 \(serial)", "Disconnected \(serial)") : (text.isEmpty ? L("断开失败", "Disconnect failed") : text),
                endpoint: nil
            )
        case .harmony:
            let result = WirelessLog.runCommand(Paths.hdc, ["tconn", serial, "-remove"], timeout: 5.0, session: session)
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = result.status == 0 && !text.lowercased().contains("fail")
            return ActionResult(
                success: ok,
                message: ok ? L("已断开 \(serial)", "Disconnected \(serial)") : (text.isEmpty ? L("断开失败", "Disconnect failed") : text),
                endpoint: nil
            )
        }
    }

    /// 将当前 USB 连接的测试机切换为 Wi-Fi 无线调试（端口 5555）并自动连接：
    /// 多源 IP 候选 + 过滤虚拟网卡 + Mac 网段对齐 + TCP 端口探针 + 退避重试 + 瞬时断开自愈。
    static func switchUSBToWireless(
        _ device: Device,
        port: Int = 5555,
        onProgress: ((String) -> Void)? = nil
    ) -> ActionResult {
        let startedAt = Date()
        let session = WirelessLog.makeSessionID(prefix: "switch")
        WirelessLog.write(
            "switchUSBToWireless start: platform=\(device.platform.rawValue) label=\(device.label) serial=\(device.serial) port=\(port)",
            session: session
        )
        let toolURL = device.platform == .android ? Paths.adb : Paths.hdc
        guard FileManager.default.isExecutableFile(atPath: toolURL.path) else {
            WirelessLog.write("tool not executable at \(toolURL.path)", level: "ERROR", session: session)
            return ActionResult(
                success: false,
                message: device.platform == .android ? L("未找到 adb。", "adb not found.") : L("未找到 hdc。", "hdc not found."),
                endpoint: nil
            )
        }

        onProgress?(L("正在获取 \(device.label) 的局域网 IP…", "Reading Wi-Fi IP for \(device.label)…"))
        let macIPs = localMacLANIPv4s()
        WirelessLog.write("localMacLANIPv4s=\(macIPs)", session: session)
        let candidates = device.platform == .android
            ? collectAndroidIPs(serial: device.serial, macIPs: macIPs, session: session)
            : collectHarmonyIPs(serial: device.serial, macIPs: macIPs, session: session)
        WirelessLog.write("rankedCandidates=\(candidates)", session: session)

        guard !candidates.isEmpty else {
            WirelessLog.write("switchUSBToWireless failed: no candidate Wi-Fi IP found", level: "ERROR", session: session)
            return ActionResult(
                success: false,
                message: device.platform == .android
                    ? L("未获取到手机 Wi-Fi IP，请确认手机已连接 Wi-Fi（非蜂窝/飞行模式）且与 Mac 在同一局域网。", "Could not read Wi-Fi IP. Connect the phone to the same Wi-Fi as this Mac.")
                    : L("未获取到鸿蒙设备 Wi-Fi IP，请确认设备已连接 Wi-Fi 且与 Mac 在同一局域网。", "Could not read Wi-Fi IP. Connect the device to the same Wi-Fi as this Mac."),
                endpoint: nil
            )
        }

        func formatSuccessMessage(_ endpoint: String) -> String {
            let elapsed = String(format: "%.1fs", max(0.1, Date().timeIntervalSince(startedAt)))
            return L("已切换为无线 \(endpoint)（\(elapsed)），现在可以拔掉数据线。", "Switched to Wi-Fi \(endpoint) (\(elapsed)) — safe to unplug USB.")
        }

        // 快速通道：若目标端口已经监听，直接连接，避免重启 adbd/hdcd 造成短暂断连。
        for host in candidates {
            let preProbe = probeTCPPort(host: host, port: port, timeoutMilliseconds: 250)
            WirelessLog.write("fast-path probe \(host):\(port) -> open=\(preProbe.open) (\(preProbe.reason))", level: "DEBUG", session: session)
            guard preProbe.open else { continue }
            let endpoint = "\(host):\(port)"
            onProgress?(L("检测到 \(endpoint) 已就绪，正在直连…", "Port open on \(endpoint), connecting…"))
            let direct = connect(platform: device.platform, endpoint: endpoint, label: device.label, session: session)
            if direct.success {
                let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
                WirelessLog.write("switchUSBToWireless SUCCESS (fast-path): endpoint=\(endpoint) needsAuth=\(direct.needsAuthorization) elapsed=\(elapsed)", session: session)
                return ActionResult(
                    success: true,
                    message: direct.needsAuthorization ? direct.message : formatSuccessMessage(endpoint),
                    endpoint: endpoint,
                    needsAuthorization: direct.needsAuthorization
                )
            }
            WirelessLog.write("fast-path connect failed for \(endpoint): \(direct.message)", level: "WARN", session: session)
        }

        // 执行切模式命令；遇到超时或瞬时断开不立刻放弃，继续用 TCP 探针核实端口是否已开启。
        onProgress?(L("正在开启无线调试端口 \(port)…", "Enabling TCP/IP port \(port)…"))
        let modeResult: (status: Int32, output: String)
        if device.platform == .android {
            modeResult = WirelessLog.runCommand(Paths.adb, ["-s", device.serial, "tcpip", "\(port)"], timeout: 6.0, session: session)
        } else {
            modeResult = WirelessLog.runCommand(Paths.hdc, ["-t", device.serial, "tmode", "port", "\(port)"], timeout: 6.0, session: session)
        }
        let modeMsg = modeResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let modeFailed = modeResult.status != 0
            || (device.platform == .harmony && modeMsg.lowercased().contains("fail"))
        if modeFailed {
            let shouldProbe = shouldProbeAfterModeSwitchFailure(modeMsg)
            WirelessLog.write("mode switch returned failure (status=\(modeResult.status)), shouldProbe=\(shouldProbe)", level: "WARN", session: session)
            if !shouldProbe {
                let finalMsg = modeMsg.isEmpty
                    ? (device.platform == .android ? L("开启无线端口失败。", "Failed to enable TCP/IP mode.") : L("开启鸿蒙无线端口失败。", "Failed to switch HarmonyOS device to TCP mode."))
                    : modeMsg
                WirelessLog.write("switchUSBToWireless FAILED (fatal mode switch): \(finalMsg)", level: "ERROR", session: session)
                return ActionResult(success: false, message: finalMsg, endpoint: nil)
            }
        }

        // 用高频非阻塞 TCP 探针等待端口就绪（通常 0.2s~1.5s），告别死等 sleep(1.0)。
        let targetHint = candidates.first.map { "\($0):\(port)" } ?? ":\(port)"
        onProgress?(L("正在等待 \(targetHint) 端口就绪…", "Waiting for \(targetHint)…"))
        let readyHost = waitForReadyHost(candidates: candidates, port: port, timeout: 6.0, session: session)
        let connectOrder: [String]
        if let readyHost {
            connectOrder = [readyHost] + candidates.filter { $0 != readyHost }
        } else {
            connectOrder = candidates
        }
        WirelessLog.write("connectOrder=\(connectOrder) readyHost=\(readyHost ?? "<none>")", session: session)

        var lastFailure = L("连接 \(targetHint) 失败", "Failed to connect to \(targetHint)")
        let backoffDelays: [TimeInterval] = [0.35, 0.7]

        for host in connectOrder {
            let endpoint = "\(host):\(port)"
            let maxAttempts = (host == readyHost) ? 3 : 1
            for attempt in 0..<maxAttempts {
                WirelessLog.write("connect attempt \(attempt + 1)/\(maxAttempts) -> \(endpoint)", session: session)
                if attempt > 0 {
                    onProgress?(L("正在重试连接 \(endpoint)（\(attempt + 1)/\(maxAttempts)）…", "Retrying \(endpoint) (\(attempt + 1)/\(maxAttempts))…"))
                } else {
                    onProgress?(L("正在无线连接 \(endpoint)…", "Connecting \(endpoint)…"))
                }
                let result = connect(platform: device.platform, endpoint: endpoint, label: device.label, session: session)
                if result.success {
                    let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
                    WirelessLog.write("switchUSBToWireless SUCCESS: endpoint=\(endpoint) needsAuth=\(result.needsAuthorization) elapsed=\(elapsed)", session: session)
                    return ActionResult(
                        success: true,
                        message: result.needsAuthorization ? result.message : formatSuccessMessage(endpoint),
                        endpoint: endpoint,
                        needsAuthorization: result.needsAuthorization
                    )
                }
                lastFailure = result.message
                WirelessLog.write("connect attempt \(attempt + 1)/\(maxAttempts) failed for \(endpoint): \(lastFailure)", level: "WARN", session: session)
                if attempt + 1 < maxAttempts, attempt < backoffDelays.count {
                    Thread.sleep(forTimeInterval: backoffDelays[attempt])
                }
            }
        }

        let diagnosis = diagnoseSwitchFailure(
            candidates: candidates,
            port: port,
            macIPs: macIPs,
            lastError: lastFailure,
            portWasOpen: readyHost != nil
        )
        let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
        WirelessLog.write("switchUSBToWireless FAILED (\(elapsed)): diagnosis=\(diagnosis) | lastError=\(lastFailure)", level: "ERROR", session: session)
        return ActionResult(success: false, message: diagnosis, endpoint: nil)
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
        let logButton = ActionButton(L("查看日志", "Open Log"), symbol: "doc.text.magnifyingglass") { [weak self] in
            self?.openWirelessLog()
        }
        logButton.toolTip = L("打开无线调试诊断日志（\(WirelessLog.displayPath)）", "Open wireless diagnostic log (\(WirelessLog.displayPath))")
        let scan = ActionButton(L("扫描无线设备", "Scan Wireless"), symbol: "antenna.radiowaves.left.and.right", style: .prominent) { [weak self] in
            self?.scanWirelessDevices()
        }
        scanButton = scan
        return UI.hstack([statusPill, logButton, scan], spacing: 10)
    }

    private func openWirelessLog() {
        let url = WirelessLog.logFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            ToastCenter.shared.show(
                L("暂无无线调试日志", "No wireless log yet"),
                detail: L("执行一次连接或转无线后会自动写入 \(WirelessLog.displayPath)", "Log will be written to \(WirelessLog.displayPath) after the next wireless action"),
                style: .info
            )
            return
        }
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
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
                    self.onAlert(L("无线连接失败", "Wireless Connection Failed"), self.appendLogHint(result.message))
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
                    self.onAlert(L("无线配对失败", "Wireless Pairing Failed"), self.appendLogHint(result.message))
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = WirelessManager.switchUSBToWireless(device) { progress in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isBusy else { return }
                    self.statusPill.set(.running, progress)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.setBusy(false, message: nil)
                let pillState: StatusPill.State = !result.success ? .failure : (result.needsAuthorization ? .warning : .success)
                self.statusPill.set(pillState, result.message)
                if result.success {
                    self.reloadSavedList()
                    self.onDevicesMutated()
                    if result.needsAuthorization {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                            self?.onDevicesMutated()
                        }
                    }
                } else {
                    self.onAlert(L("切换无线模式失败", "Switch to Wi-Fi Failed"), self.appendLogHint(result.message))
                }
            }
        }
    }

    private func appendLogHint(_ message: String) -> String {
        "\(message)\n\n" + L("详细排查日志：\(WirelessLog.displayPath)", "Diagnostic log: \(WirelessLog.displayPath)")
    }
}
