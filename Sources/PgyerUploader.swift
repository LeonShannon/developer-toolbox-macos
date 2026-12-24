import AppKit
import Security
import UniformTypeIdentifiers

// MARK: - Keychain 凭据存储

enum PgyerKeychain {
    private static let service = "developer-toolbox-macos.pgyer"
    private static let account = "api_key"

    static func loadAPIKey() -> String? {
        if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot") {
            return nil
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    static func saveAPIKey(_ rawKey: String) throws {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw PgyerError.missingAPIKey
        }
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw PgyerError.keychainFailure(addStatus)
            }
            return
        }
        throw PgyerError.keychainFailure(updateStatus)
    }

    static func deleteAPIKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func masked(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6 else { return "••••" }
        return "••••\(trimmed.suffix(4))"
    }
}

// MARK: - 错误与结果模型

enum PgyerError: LocalizedError {
    case missingAPIKey
    case unsupportedFileType(String)
    case fileNotFound(String)
    case keychainFailure(OSStatus)
    case networkError(String)
    case invalidResponse(String)
    case apiError(code: Int, message: String)
    case cancelled
    case pollTimeout

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return L("尚未配置蒲公英 API Key，请先配置后再上传。", "Pgyer API Key is not configured yet.")
        case .unsupportedFileType(let ext):
            return L("不支持的文件格式 .\(ext)，仅支持 .apk、.hap 或 .ipa。", "Unsupported file extension .\(ext). Only .apk, .hap, and .ipa are supported.")
        case .fileNotFound(let path):
            return L("找不到安装包文件：\(path)", "Package file not found: \(path)")
        case .keychainFailure(let status):
            return L("写入 macOS 钥匙串失败（状态码 \(status)）。", "Failed to save API Key to macOS Keychain (status \(status)).")
        case .networkError(let detail):
            return L("网络请求失败：\(detail)", "Network request failed: \(detail)")
        case .invalidResponse(let detail):
            return L("服务端响应异常：\(detail)", "Unexpected server response: \(detail)")
        case .apiError(let code, let message):
            return L("蒲公英接口报错（code=\(code)）：\(message)", "Pgyer API error (code=\(code)): \(message)")
        case .cancelled:
            return L("上传已取消。", "Upload cancelled.")
        case .pollTimeout:
            return L("已上传到 COS，但等待蒲公英解析超时，请稍后到蒲公英后台查看。", "Uploaded to COS, but timed out waiting for Pgyer to finish processing.")
        }
    }
}

struct PgyerUploadResult {
    let baseURL: String
    let buildKey: String
    let shortcutUrl: String
    let appPageURL: URL
    let buildName: String?
    let buildVersion: String?
    let buildBuildVersion: String?
    let qrCodeURL: String?
}

// MARK: - 蒲公英上传客户端（完整复刻 PgyerUpload.app 三步 COS 上传与域名容灾逻辑）

final class PgyerClient {
    static let candidateHosts = ["www.pgyer.com", "www.xcxwo.com", "www.pgyerapp.com"]
    static let supportedExtensions: Set<String> = ["apk", "hap", "ipa"]

    static func packageSpec(for url: URL) -> (buildType: String, mimeType: String)? {
        switch url.pathExtension.lowercased() {
        case "ipa":
            return ("ios", "application/iphone-package-archive")
        case "apk":
            return ("android", "application/vnd.android.package-archive")
        case "hap":
            return ("harmonyos", "application/vnd.huawei.hap-package")
        default:
            return nil
        }
    }

    static func selectAvailableBaseURL(cancelContext: ProcessRunner.NativeTaskContext? = nil) -> String {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for host in candidateHosts {
            if cancelContext?.isCancelled == true { break }
            guard let url = URL(string: "https://\(host)/doc") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "HEAD"
            req.timeoutInterval = 5
            let sem = DispatchSemaphore(value: 0)
            var reachable = false
            let task = session.dataTask(with: req) { _, response, error in
                if error == nil, let http = response as? HTTPURLResponse, (200..<500).contains(http.statusCode) {
                    reachable = true
                }
                sem.signal()
            }
            let cancelID = cancelContext?.addCancelHandler { task.cancel() }
            task.resume()
            sem.wait()
            cancelContext?.removeCancelHandler(cancelID)
            if reachable {
                return "https://\(host)"
            }
        }
        return "https://\(candidateHosts[0])"
    }

    /// 复刻 PgyerUpload.app APIKeyWindowController：调用 /apiv2/app/listMy 验证 API Key 有效性。
    static func verifyAPIKey(_ rawKey: String, completion: @escaping (Result<String, Error>) -> Void) {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            completion(.failure(PgyerError.missingAPIKey))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let baseURL = selectAvailableBaseURL()
            guard let url = URL(string: "\(baseURL)/apiv2/app/listMy") else {
                DispatchQueue.main.async { completion(.failure(PgyerError.invalidResponse(baseURL))) }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = formEncodedBody([("_api_key", key), ("page", "1")])

            let sem = DispatchSemaphore(value: 0)
            var outcome: Result<String, Error> = .failure(PgyerError.networkError("No response"))
            let task = URLSession.shared.dataTask(with: req) { data, _, error in
                defer { sem.signal() }
                if let error {
                    outcome = .failure(PgyerError.networkError(error.localizedDescription))
                    return
                }
                guard let data,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    outcome = .failure(PgyerError.invalidResponse("Invalid JSON"))
                    return
                }
                let code = intValue(json["code"]) ?? -1
                if code == 0 {
                    outcome = .success(baseURL)
                } else {
                    let msg = (json["message"] as? String) ?? L("API Key 无效，请检查后重试。", "Invalid API Key.")
                    outcome = .failure(PgyerError.apiError(code: code, message: msg))
                }
            }
            task.resume()
            sem.wait()
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    static func upload(
        fileURL: URL,
        apiKey rawKey: String,
        updateDescription: String?,
        context: ProcessRunner.NativeTaskContext
    ) -> Result<PgyerUploadResult, Error> {
        let apiKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return .failure(PgyerError.missingAPIKey) }
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else {
            return .failure(PgyerError.fileNotFound(fileURL.path))
        }
        guard let spec = packageSpec(for: fileURL) else {
            return .failure(PgyerError.unsupportedFileType(fileURL.pathExtension))
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let sizeText = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
        context.emit("准备上传安装包：\(fileURL.lastPathComponent)（\(sizeText)，类型：\(spec.buildType)）\n")

        // Step 0: 域名可用性检测（www.pgyer.com -> www.xcxwo.com -> www.pgyerapp.com）
        context.emit("[1/4] 正在检测可用的蒲公英接口域名…\n")
        let baseURL = selectAvailableBaseURL(cancelContext: context)
        if context.isCancelled { return .failure(PgyerError.cancelled) }
        context.emit("已选择接口域名：\(baseURL)\n")

        // Step 1: 获取 COS 上传凭证 /apiv2/app/getCOSToken
        context.emit("[2/4] 正在获取 COS 上传凭证…\n")
        let tokenResult = requestCOSToken(
            baseURL: baseURL,
            apiKey: apiKey,
            buildType: spec.buildType,
            updateDescription: updateDescription,
            context: context
        )
        let token: COSToken
        switch tokenResult {
        case .success(let value):
            token = value
        case .failure(let error):
            return .failure(error)
        }
        if context.isCancelled { return .failure(PgyerError.cancelled) }
        context.emit("已获取上传地址与 buildKey：\(token.buildKey)\n")

        // Step 2: 流式构造 multipart/form-data 并直传 COS
        context.emit("[3/4] 正在上传文件到 COS…\n")
        let uploadResult = uploadFileToCOS(
            fileURL: fileURL,
            mimeType: spec.mimeType,
            token: token,
            context: context
        )
        if case .failure(let error) = uploadResult {
            return .failure(error)
        }
        if context.isCancelled { return .failure(PgyerError.cancelled) }
        context.emit("文件上传完成，等待蒲公英解析安装包…\n")

        // Step 3: 轮询 /apiv2/app/buildInfo（最多 60 次，间隔 2 秒）
        context.emit("[4/4] 正在轮询蒲公英构建解析状态…\n")
        return pollBuildInfo(baseURL: baseURL, apiKey: apiKey, buildKey: token.buildKey, context: context)
    }

    private struct COSToken {
        let endpoint: String
        let buildKey: String
        let params: [(String, String)]
    }

    private static func requestCOSToken(
        baseURL: String,
        apiKey: String,
        buildType: String,
        updateDescription: String?,
        context: ProcessRunner.NativeTaskContext
    ) -> Result<COSToken, Error> {
        guard let url = URL(string: "\(baseURL)/apiv2/app/getCOSToken") else {
            return .failure(PgyerError.invalidResponse(baseURL))
        }
        var pairs: [(String, String)] = [
            ("_api_key", apiKey),
            ("buildType", buildType),
        ]
        if let desc = updateDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            pairs.append(("buildUpdateDescription", desc))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncodedBody(pairs)

        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<COSToken, Error> = .failure(PgyerError.networkError("No response"))
        let task = URLSession.shared.dataTask(with: req) { data, _, error in
            defer { sem.signal() }
            if context.isCancelled {
                outcome = .failure(PgyerError.cancelled)
                return
            }
            if let error {
                outcome = .failure(PgyerError.networkError(error.localizedDescription))
                return
            }
            guard let data,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                outcome = .failure(PgyerError.invalidResponse("getCOSToken returned invalid JSON"))
                return
            }
            let code = intValue(json["code"]) ?? -1
            guard code == 0 else {
                let message = (json["message"] as? String) ?? L("获取上传凭证失败，请检查 API Key。", "Failed to get upload token; please check your API Key.")
                outcome = .failure(PgyerError.apiError(code: code, message: message))
                return
            }
            guard let dataDict = json["data"] as? [String: Any],
                  let endpoint = dataDict["endpoint"] as? String, !endpoint.isEmpty,
                  let buildKey = dataDict["key"] as? String, !buildKey.isEmpty,
                  let rawParams = dataDict["params"] as? [String: Any] else {
                outcome = .failure(PgyerError.invalidResponse("Missing endpoint/key/params in getCOSToken response"))
                return
            }
            let params: [(String, String)] = rawParams.keys.sorted().compactMap { key in
                guard let val = rawParams[key] else { return nil }
                return (key, "\(val)")
            }
            outcome = .success(COSToken(endpoint: endpoint, buildKey: buildKey, params: params))
        }
        let cancelID = context.addCancelHandler { task.cancel() }
        task.resume()
        sem.wait()
        context.removeCancelHandler(cancelID)
        return outcome
    }

    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
        private let onProgress: (Int64, Int64) -> Void
        private var lastPercent = -1
        private var lastEmitTime = Date.distantPast

        init(onProgress: @escaping (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            guard totalBytesExpectedToSend > 0 else { return }
            let percent = Int((Double(totalBytesSent) / Double(totalBytesExpectedToSend)) * 100.0)
            let now = Date()
            if percent >= 100 || percent - lastPercent >= 5 || now.timeIntervalSince(lastEmitTime) >= 1.5 {
                lastPercent = percent
                lastEmitTime = now
                onProgress(totalBytesSent, totalBytesExpectedToSend)
            }
        }
    }

    private static func uploadFileToCOS(
        fileURL: URL,
        mimeType: String,
        token: COSToken,
        context: ProcessRunner.NativeTaskContext
    ) -> Result<Void, Error> {
        guard let uploadURL = URL(string: token.endpoint) else {
            return .failure(PgyerError.invalidResponse(token.endpoint))
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let tempBodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pgyer-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: tempBodyURL) }

        do {
            try buildMultipartBodyFile(
                to: tempBodyURL,
                boundary: boundary,
                params: token.params,
                fileURL: fileURL,
                mimeType: mimeType,
                context: context
            )
        } catch {
            return .failure(error)
        }
        if context.isCancelled { return .failure(PgyerError.cancelled) }

        var req = URLRequest(url: uploadURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 1800
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let bodySize = (try? FileManager.default.attributesOfItem(atPath: tempBodyURL.path)[.size] as? NSNumber)?.int64Value {
            req.setValue(String(bodySize), forHTTPHeaderField: "Content-Length")
        }

        let progressDelegate = UploadProgressDelegate { sent, total in
            let pct = min(100, Int((Double(sent) / Double(total)) * 100.0))
            let sentText = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
            let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            context.emit("上传进度：\(pct)%（\(sentText) / \(totalText)）\n")
        }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 300
        sessionConfig.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: sessionConfig, delegate: progressDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<Void, Error> = .failure(PgyerError.networkError("No response"))
        let task = session.uploadTask(with: req, fromFile: tempBodyURL) { data, response, error in
            defer { sem.signal() }
            if context.isCancelled {
                outcome = .failure(PgyerError.cancelled)
                return
            }
            if let error {
                outcome = .failure(PgyerError.networkError(error.localizedDescription))
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(statusCode) {
                let bodyText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let detail = bodyText.isEmpty ? "HTTP \(statusCode)" : "HTTP \(statusCode): \(bodyText.prefix(300))"
                outcome = .failure(PgyerError.networkError(detail))
                return
            }
            if let data, !data.isEmpty,
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let code = intValue(json["code"]), code != 0 {
                let msg = (json["message"] as? String) ?? "COS upload rejected"
                outcome = .failure(PgyerError.apiError(code: code, message: msg))
                return
            }
            outcome = .success(())
        }
        let cancelID = context.addCancelHandler { task.cancel() }
        task.resume()
        sem.wait()
        context.removeCancelHandler(cancelID)
        return outcome
    }

    private static func buildMultipartBodyFile(
        to destination: URL,
        boundary: String,
        params: [(String, String)],
        fileURL: URL,
        mimeType: String,
        context: ProcessRunner.NativeTaskContext
    ) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }

        func writeString(_ str: String) throws {
            try writer.write(contentsOf: Data(str.utf8))
        }

        for (key, value) in params {
            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n")
            try writeString("\(value)\r\n")
        }

        let filename = fileURL.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        try writeString("--\(boundary)\r\n")
        try writeString("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        try writeString("Content-Type: \(mimeType)\r\n\r\n")

        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        while true {
            if context.isCancelled { throw PgyerError.cancelled }
            let chunk = try reader.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
        }

        try writeString("\r\n--\(boundary)--\r\n")
    }

    private static func pollBuildInfo(
        baseURL: String,
        apiKey: String,
        buildKey: String,
        context: ProcessRunner.NativeTaskContext
    ) -> Result<PgyerUploadResult, Error> {
        var components = URLComponents(string: "\(baseURL)/apiv2/app/buildInfo")
        components?.queryItems = [
            URLQueryItem(name: "_api_key", value: apiKey),
            URLQueryItem(name: "buildKey", value: buildKey),
        ]
        guard let url = components?.url else {
            return .failure(PgyerError.invalidResponse("Invalid buildInfo URL"))
        }

        let maxAttempts = 60
        for attempt in 1...maxAttempts {
            if context.isCancelled { return .failure(PgyerError.cancelled) }
            if attempt > 1 {
                for _ in 0..<10 {
                    if context.isCancelled { return .failure(PgyerError.cancelled) }
                    usleep(200_000)
                }
            }

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 20

            let sem = DispatchSemaphore(value: 0)
            var stepJSON: [String: Any]?
            var stepError: Error?
            let task = URLSession.shared.dataTask(with: req) { data, _, error in
                defer { sem.signal() }
                if context.isCancelled {
                    stepError = PgyerError.cancelled
                    return
                }
                if let error {
                    stepError = PgyerError.networkError(error.localizedDescription)
                    return
                }
                guard let data,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    stepError = PgyerError.invalidResponse("buildInfo returned invalid JSON")
                    return
                }
                stepJSON = json
            }
            let cancelID = context.addCancelHandler { task.cancel() }
            task.resume()
            sem.wait()
            context.removeCancelHandler(cancelID)

            if let stepError { return .failure(stepError) }
            guard let json = stepJSON else { continue }
            let code = intValue(json["code"]) ?? -1
            if code == 0 {
                let dataDict = json["data"] as? [String: Any] ?? [:]
                let shortcut = (dataDict["buildShortcutUrl"] as? String) ?? ""
                let pageString = shortcut.isEmpty ? baseURL : "\(baseURL)/\(shortcut)"
                guard let appPageURL = URL(string: pageString) else {
                    return .failure(PgyerError.invalidResponse(pageString))
                }
                return .success(PgyerUploadResult(
                    baseURL: baseURL,
                    buildKey: buildKey,
                    shortcutUrl: shortcut,
                    appPageURL: appPageURL,
                    buildName: dataDict["buildName"] as? String,
                    buildVersion: dataDict["buildVersion"] as? String,
                    buildBuildVersion: dataDict["buildBuildVersion"] as? String,
                    qrCodeURL: dataDict["buildQRCodeURL"] as? String
                ))
            }
            // 1246: 应用正在发布中 / 1247: 应用正在发布中
            if code == 1246 || code == 1247 {
                if attempt == 1 || attempt % 3 == 0 {
                    context.emit("蒲公英正在解析安装包（第 \(attempt) 次查询）…\n")
                }
                continue
            }
            let message = (json["message"] as? String) ?? L("获取应用解析结果失败，请稍后重试。", "Failed to get app information.")
            return .failure(PgyerError.apiError(code: code, message: message))
        }
        return .failure(PgyerError.pollTimeout)
    }

    private static func formEncodedBody(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?;")
        let joined = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(joined.utf8)
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let value = any as? Int { return value }
        if let value = any as? NSNumber { return value.intValue }
        if let value = any as? String { return Int(value) }
        return nil
    }

    struct LatestAppInfo {
        let appPageURL: URL
        let buildName: String?
        let buildVersion: String?
        let buildBuildVersion: String?
        let buildIdentifier: String?
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let str = any as? String { return str }
        if let num = any as? NSNumber { return num.stringValue }
        return nil
    }

    private static func isAndroidBuildItem(_ item: [String: Any]) -> Bool {
        guard let rawType = stringValue(item["buildType"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return rawType == "2" || rawType == "android"
    }

    private static func makeLatestAppInfo(from item: [String: Any], baseURL: String) -> LatestAppInfo? {
        let shortcut = (item["buildShortcutUrl"] as? String)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let buildKey = (item["buildKey"] as? String)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let slug = (shortcut?.isEmpty == false ? shortcut : nil) ?? (buildKey?.isEmpty == false ? buildKey : nil)
        guard let slug, !slug.isEmpty else { return nil }
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let pageURL = URL(string: "\(trimmedBase)/\(slug)") else { return nil }
        return LatestAppInfo(
            appPageURL: pageURL,
            buildName: item["buildName"] as? String,
            buildVersion: item["buildVersion"] as? String,
            buildBuildVersion: stringValue(item["buildBuildVersion"]),
            buildIdentifier: item["buildIdentifier"] as? String
        )
    }

    static func selectMatchingAndroidApp(
        from items: [[String: Any]],
        bundleIdentifier: String?,
        baseURL: String
    ) -> LatestAppInfo? {
        let targetID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let targetID, !targetID.isEmpty {
            if let exact = items.first(where: { item in
                isAndroidBuildItem(item)
                    && (item["buildIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetID
            }), let info = makeLatestAppInfo(from: exact, baseURL: baseURL) {
                return info
            }
            if let untyped = items.first(where: { item in
                item["buildType"] == nil
                    && (item["buildIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetID
            }), let info = makeLatestAppInfo(from: untyped, baseURL: baseURL) {
                return info
            }
            return nil
        }
        if let firstAndroid = items.first(where: { isAndroidBuildItem($0) }),
           let info = makeLatestAppInfo(from: firstAndroid, baseURL: baseURL) {
            return info
        }
        return items.first.flatMap { makeLatestAppInfo(from: $0, baseURL: baseURL) }
    }

    /// 查询蒲公英账号下匹配当前 Android 包名的最新安装包页面链接。
    static func fetchLatestAppPage(
        apiKey rawKey: String,
        bundleIdentifier: String?,
        completion: @escaping (Result<LatestAppInfo, Error>) -> Void
    ) {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            completion(.failure(PgyerError.missingAPIKey))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let baseURL = selectAvailableBaseURL()
            guard let url = URL(string: "\(baseURL)/apiv2/app/listMy") else {
                DispatchQueue.main.async { completion(.failure(PgyerError.invalidResponse(baseURL))) }
                return
            }
            var fallbackFirstAndroid: LatestAppInfo?
            for page in 1...5 {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 15
                req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = formEncodedBody([("_api_key", key), ("page", String(page))])

                let sem = DispatchSemaphore(value: 0)
                var pageJSON: [String: Any]?
                var pageError: Error?
                let task = URLSession.shared.dataTask(with: req) { data, _, error in
                    defer { sem.signal() }
                    if let error {
                        pageError = PgyerError.networkError(error.localizedDescription)
                        return
                    }
                    guard let data,
                          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                        pageError = PgyerError.invalidResponse("listMy returned invalid JSON")
                        return
                    }
                    pageJSON = json
                }
                task.resume()
                sem.wait()

                if let pageError {
                    DispatchQueue.main.async { completion(.failure(pageError)) }
                    return
                }
                guard let json = pageJSON else { break }
                let code = intValue(json["code"]) ?? -1
                guard code == 0 else {
                    let msg = (json["message"] as? String) ?? L("获取蒲公英应用列表失败。", "Failed to fetch Pgyer app list.")
                    DispatchQueue.main.async { completion(.failure(PgyerError.apiError(code: code, message: msg))) }
                    return
                }
                let dataDict = json["data"] as? [String: Any]
                let items = dataDict?["list"] as? [[String: Any]] ?? []
                if items.isEmpty { break }
                if fallbackFirstAndroid == nil {
                    fallbackFirstAndroid = selectMatchingAndroidApp(from: items, bundleIdentifier: nil, baseURL: baseURL)
                }
                if let matched = selectMatchingAndroidApp(from: items, bundleIdentifier: bundleIdentifier, baseURL: baseURL) {
                    DispatchQueue.main.async { completion(.success(matched)) }
                    return
                }
                if let pageCount = intValue(dataDict?["pageCount"]), page >= pageCount {
                    break
                }
            }
            if let bundleIdentifier, !bundleIdentifier.isEmpty {
                let detail = L(
                    "未在蒲公英账号下找到包名为 \(bundleIdentifier) 的 Android 应用。",
                    "No Android app with package \(bundleIdentifier) was found in your Pgyer account."
                )
                DispatchQueue.main.async { completion(.failure(PgyerError.apiError(code: 404, message: detail))) }
            } else if let fallback = fallbackFirstAndroid {
                DispatchQueue.main.async { completion(.success(fallback)) }
            } else {
                let detail = L("蒲公英账号下暂无已上传的应用。", "No uploaded apps were found in your Pgyer account.")
                DispatchQueue.main.async { completion(.failure(PgyerError.apiError(code: 404, message: detail))) }
            }
        }
    }

    static func runUnitSelfTest() -> Bool {
        let sampleItems: [[String: Any]] = [
            [
                "buildType": "1",
                "buildIdentifier": "com.example.demo",
                "buildShortcutUrl": "demo-ios",
                "buildName": "Demo iOS",
            ],
            [
                "buildType": "1",
                "buildIdentifier": "com.example.iosonly",
                "buildShortcutUrl": "only-ios",
                "buildName": "iOS Only",
            ],
            [
                "buildType": "2",
                "buildIdentifier": "com.example.other",
                "buildShortcutUrl": "other-apk",
                "buildName": "Other Android",
            ],
            [
                "buildType": "2",
                "buildIdentifier": "com.example.demo",
                "buildShortcutUrl": "demo-apk",
                "buildName": "Demo Android",
                "buildVersion": "2.1.0",
                "buildBuildVersion": "42",
            ],
        ]
        guard let apk = packageSpec(for: URL(fileURLWithPath: "/tmp/app-debug.apk")),
              apk.buildType == "android",
              apk.mimeType == "application/vnd.android.package-archive",
              let hap = packageSpec(for: URL(fileURLWithPath: "/tmp/entry-signed.HAP")),
              hap.buildType == "harmonyos",
              hap.mimeType == "application/vnd.huawei.hap-package",
              let ipa = packageSpec(for: URL(fileURLWithPath: "/tmp/App.ipa")),
              ipa.buildType == "ios",
              packageSpec(for: URL(fileURLWithPath: "/tmp/readme.txt")) == nil,
              PgyerKeychain.masked("1234567890abcdef") == "••••cdef",
              PgyerKeychain.masked("abc") == "••••",
              let matched = selectMatchingAndroidApp(from: sampleItems, bundleIdentifier: "com.example.demo", baseURL: "https://example.invalid"),
              matched.appPageURL.absoluteString == "https://example.invalid/demo-apk",
              matched.buildVersion == "2.1.0",
              matched.buildBuildVersion == "42",
              selectMatchingAndroidApp(from: sampleItems, bundleIdentifier: "com.example.iosonly", baseURL: "https://example.invalid") == nil else {
            return false
        }
        return true
    }
}

// MARK: - 拖拽上传区域

private final class PgyerDropZoneView: NSView {
    var onFileDropped: ((URL) -> Void)?
    private var isDragHighlighted = false {
        didSet { needsDisplay = true }
    }
    override var wantsUpdateLayer: Bool { true }

    init(content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = UI.innerCornerRadius
        layer.cornerCurve = .continuous
        layer.borderWidth = isDragHighlighted ? 1.5 : 1
        layer.borderColor = (isDragHighlighted
            ? UI.workbenchAccent
            : NSColor.separatorColor.withAlphaComponent(0.35)).cgColor
        layer.backgroundColor = (isDragHighlighted
            ? UI.workbenchAccent.withAlphaComponent(0.08)
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.06)).cgColor
    }

    private func validFileURL(from info: NSDraggingInfo) -> URL? {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL] else { return nil }
        return urls.first { PgyerClient.supportedExtensions.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard validFileURL(from: sender) != nil else { return [] }
        isDragHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragHighlighted = false
        guard let url = validFileURL(from: sender) else { return false }
        onFileDropped?(url)
        return true
    }
}

// MARK: - 蒲公英上传视图控制器

final class PgyerUploadController {
    private weak var runner: ProcessRunner?
    private let windowProvider: () -> NSWindow?
    private let alertHandler: (String, String) -> Void
    private let latestArtifactProvider: () -> URL?

    private var selectedFileURL: URL?
    private var lastResultURL: URL?
    private var isFetchingLatestApp = false
    private weak var latestPageButton: ActionButton?

    private let fileLabel = UI.label(L("拖入 .apk / .hap / .ipa，或点击右侧选择安装包", "Drop .apk / .hap / .ipa here or choose a file"), size: 12.5, color: .secondaryLabelColor)
    private let descField = NSTextField()
    private let keyStatusLabel = UI.label("", size: 12, color: .secondaryLabelColor)
    private let resultRow = UI.hstack([], spacing: 8)
    private let resultLinkLabel = UI.label("", size: 12, weight: .medium, color: UI.workbenchAccent)

    init(
        runner: ProcessRunner,
        windowProvider: @escaping () -> NSWindow?,
        latestArtifactProvider: @escaping () -> URL?,
        alertHandler: @escaping (String, String) -> Void
    ) {
        self.runner = runner
        self.windowProvider = windowProvider
        self.latestArtifactProvider = latestArtifactProvider
        self.alertHandler = alertHandler
    }

    func makeCard() -> Card {
        let card = Card(spacing: 12)
        card.addFullWidth(UI.cardHeader(
            symbol: "icloud.and.arrow.up.fill",
            title: L("上传到蒲公英", "Upload to Pgyer"),
            detail: L("支持 .apk / .hap / .ipa，自动选择可用域名并直传 COS；API Key 加密保存在 macOS 钥匙串。", "Supports .apk / .hap / .ipa with automatic host failover and direct COS upload; API Key is stored in macOS Keychain.")
        ))

        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let chooseBtn = ActionButton(L("选择安装包…", "Choose File…"), symbol: "folder") { [weak self] in
            self?.pickPackageFile()
        }
        let latestBtn = ActionButton(L("使用最近构建", "Use Latest Build"), symbol: "clock.arrow.circlepath") { [weak self] in
            self?.fillLatestBuildArtifact()
        }
        let fileRow = UI.hstack([
            IconBadge(symbol: "doc.zipper", tint: UI.workbenchAccent, size: 24),
            fileLabel,
            UI.spacer(),
            latestBtn,
            chooseBtn,
        ], spacing: 8)
        let dropZone = PgyerDropZoneView(content: fileRow)
        dropZone.onFileDropped = { [weak self] url in
            self?.setSelectedFile(url)
        }
        card.addFullWidth(dropZone)

        let descLabel = UI.note(L("更新说明", "Notes"))
        descLabel.setContentHuggingPriority(.required, for: .horizontal)
        descField.placeholderString = L("可选，展示在蒲公英安装页的更新日志", "Optional release notes shown on the Pgyer install page")
        descField.setAccessibilityLabel(L("更新说明", "Release Notes"))
        descField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        card.addFullWidth(UI.hstack([descLabel, descField], spacing: 8))

        let keyLabel = UI.note("API Key")
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        let configKeyBtn = ActionButton(L("配置 API Key…", "Configure API Key…"), symbol: "key.fill") { [weak self] in
            self?.promptForAPIKey()
        }
        refreshKeyStatus()
        card.addFullWidth(UI.hstack([keyLabel, keyStatusLabel, UI.spacer(), configKeyBtn], spacing: 8))
        keyLabel.widthAnchor.constraint(equalTo: descLabel.widthAnchor).isActive = true

        // 上传成功后的快捷结果条
        resultLinkLabel.lineBreakMode = .byTruncatingMiddle
        resultLinkLabel.isSelectable = true
        let copyLinkBtn = ActionButton(L("复制链接", "Copy Link"), symbol: "doc.on.doc") { [weak self] in
            guard let url = self?.lastResultURL else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(url.absoluteString, forType: .string)
            ToastCenter.shared.show(L("已复制蒲公英链接", "Pgyer link copied"), detail: url.absoluteString, style: .success)
        }
        let openLinkBtn = ActionButton(L("打开页面", "Open Page"), symbol: "safari") { [weak self] in
            guard let url = self?.lastResultURL else { return }
            NSWorkspace.shared.open(url)
        }
        if resultRow.arrangedSubviews.isEmpty {
            resultRow.addArrangedSubview(IconBadge(symbol: "checkmark.circle.fill", tint: .systemGreen, size: 22))
            resultRow.addArrangedSubview(resultLinkLabel)
            resultRow.addArrangedSubview(UI.spacer())
            resultRow.addArrangedSubview(copyLinkBtn)
            resultRow.addArrangedSubview(openLinkBtn)
        }
        resultRow.isHidden = (lastResultURL == nil)
        card.addFullWidth(resultRow)

        card.addFullWidth(UI.separator())

        let latestTitle: String
        if let projectName = androidProjectDisplayName(), !projectName.isEmpty {
            latestTitle = L("\(projectName) 最新包", "\(projectName) Latest")
        } else {
            latestTitle = L("最新安装包", "Latest Build")
        }
        let latestAppBtn = ActionButton(latestTitle, symbol: "arrow.up.right.square") { [weak self] in
            self?.openLatestPgyerAppPage()
        }
        latestAppBtn.toolTip = L(
            "在浏览器中打开当前 Android 项目在蒲公英的最新安装包页面",
            "Open the latest Pgyer page for the current Android project in your browser"
        )
        latestAppBtn.isEnabled = !isFetchingLatestApp
        latestPageButton = latestAppBtn

        let uploadBtn = ActionButton(L("上传到蒲公英", "Upload to Pgyer"), symbol: "icloud.and.arrow.up.fill", style: .prominent) { [weak self] in
            self?.startUploadFromUI()
        }
        card.addFullWidth(UI.hstack([UI.spacer(), latestAppBtn, uploadBtn], spacing: 8))
        return card
    }

    func setSelectedFile(_ url: URL) {
        selectedFileURL = url
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        fileLabel.stringValue = "\(url.lastPathComponent)（\(sizeText)）"
        fileLabel.textColor = .labelColor
        fileLabel.toolTip = url.path
    }

    /// 供构建完成后的快捷按钮直接调用：选中该安装包并开始上传。
    func uploadPackage(at url: URL) {
        setSelectedFile(url)
        startUploadFromUI()
    }

    private func androidProjectDisplayName() -> String? {
        if let profileName = ProjectStore.selectedProfile(for: .android)?.name,
           !profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return profileName
        }
        if let path = ToolboxConfig.value("AndroidProject"), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).lastPathComponent
        }
        return nil
    }

    private func openLatestPgyerAppPage() {
        if let configured = ToolboxConfig.value("PgyerAndroidAppURL"),
           let url = URL(string: configured),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            NSWorkspace.shared.open(url)
            return
        }
        guard let apiKey = PgyerKeychain.loadAPIKey() else {
            promptForAPIKey { [weak self] in
                self?.openLatestPgyerAppPage()
            }
            return
        }
        guard !isFetchingLatestApp else { return }
        isFetchingLatestApp = true
        latestPageButton?.isEnabled = false

        let profilePkg = ProjectStore.selectedProfile(for: .android)?.packageName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleID = (profilePkg?.isEmpty == false ? profilePkg : nil) ?? ToolboxConfig.package(android: true)
        ToastCenter.shared.show(L("正在查询蒲公英最新安装包…", "Fetching latest Pgyer build…"), style: .info)

        PgyerClient.fetchLatestAppPage(apiKey: apiKey, bundleIdentifier: bundleID) { [weak self] result in
            guard let self else { return }
            self.isFetchingLatestApp = false
            self.latestPageButton?.isEnabled = true
            switch result {
            case .success(let info):
                self.lastResultURL = info.appPageURL
                self.resultLinkLabel.stringValue = info.appPageURL.absoluteString
                self.resultRow.isHidden = false
                NSWorkspace.shared.open(info.appPageURL)
                let versionText: String = {
                    guard let ver = info.buildVersion, !ver.isEmpty else { return info.appPageURL.absoluteString }
                    let buildNo = info.buildBuildVersion.map { " (build \($0))" } ?? ""
                    let name = info.buildName.map { "\($0) " } ?? ""
                    return "\(name)v\(ver)\(buildNo) · \(info.appPageURL.absoluteString)"
                }()
                ToastCenter.shared.show(
                    L("已打开蒲公英最新包页面", "Opened latest Pgyer build"),
                    detail: versionText,
                    style: .success
                )
            case .failure(let error):
                self.alertHandler(L("获取蒲公英最新包失败", "Failed to locate latest Pgyer build"), error.localizedDescription)
            }
        }
    }

    private func pickPackageFile() {
        guard let window = windowProvider() else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowedContentTypes = [
            UTType(filenameExtension: "apk"),
            UTType(filenameExtension: "hap"),
            UTType(filenameExtension: "ipa"),
        ].compactMap { $0 }
        picker.prompt = L("选择", "Choose")
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.setSelectedFile(url)
        }
    }

    private func fillLatestBuildArtifact() {
        if let latest = latestArtifactProvider(),
           PgyerClient.supportedExtensions.contains(latest.pathExtension.lowercased()),
           FileManager.default.isReadableFile(atPath: latest.path) {
            setSelectedFile(latest)
            ToastCenter.shared.show(L("已填入最近构建产物", "Loaded latest build artifact"), detail: latest.lastPathComponent, style: .info)
            return
        }
        ToastCenter.shared.show(
            L("暂无可用的最近构建产物", "No recent build artifact found"),
            detail: L("请先打包或手动选择 .apk / .hap / .ipa", "Build first or choose a .apk / .hap / .ipa file manually"),
            style: .warning
        )
    }

    func refreshKeyStatus() {
        if let key = PgyerKeychain.loadAPIKey() {
            keyStatusLabel.stringValue = L("已保存在钥匙串（\(PgyerKeychain.masked(key))）", "Saved in Keychain (\(PgyerKeychain.masked(key)))")
            keyStatusLabel.textColor = .systemGreen
        } else {
            keyStatusLabel.stringValue = L("未配置（上传前请先填写蒲公英 API Key）", "Not configured (enter your Pgyer API Key before uploading)")
            keyStatusLabel.textColor = .secondaryLabelColor
        }
    }

    func promptForAPIKey(onSaved: (() -> Void)? = nil) {
        let alert = NSAlert()
        alert.messageText = L("配置蒲公英 API Key", "Configure Pgyer API Key")
        alert.informativeText = L(
            "可在蒲公英「账号设置 → API 信息」获取 API Key。保存前会自动校验有效性，并加密存储在 macOS 钥匙串中。",
            "Find your API Key in Pgyer Account Settings → API. It will be validated before saving to macOS Keychain."
        )
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.placeholderString = L("粘贴 32 位蒲公英 API Key", "Paste your Pgyer API Key")
        alert.accessoryView = input
        alert.addButton(withTitle: L("验证并保存", "Verify & Save"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        if PgyerKeychain.loadAPIKey() != nil {
            alert.addButton(withTitle: L("清除已保存 Key", "Clear Saved Key"))
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertThirdButtonReturn {
                PgyerKeychain.deleteAPIKey()
                self.refreshKeyStatus()
                ToastCenter.shared.show(L("已清除蒲公英 API Key", "Pgyer API Key cleared"), style: .info)
                return
            }
            guard response == .alertFirstButtonReturn else { return }
            let key = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                self.alertHandler(L("API Key 不能为空", "API Key cannot be empty"), L("请粘贴有效的蒲公英 API Key。", "Please enter a valid Pgyer API Key."))
                return
            }
            ToastCenter.shared.show(L("正在验证 API Key…", "Verifying API Key…"), style: .info)
            PgyerClient.verifyAPIKey(key) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let baseURL):
                    do {
                        try PgyerKeychain.saveAPIKey(key)
                        self.refreshKeyStatus()
                        ToastCenter.shared.show(
                            L("蒲公英 API Key 已验证并保存", "Pgyer API Key verified & saved"),
                            detail: baseURL,
                            style: .success
                        )
                        onSaved?()
                    } catch {
                        self.alertHandler(L("保存 API Key 失败", "Failed to save API Key"), error.localizedDescription)
                    }
                case .failure(let error):
                    self.alertHandler(L("API Key 验证失败", "API Key verification failed"), error.localizedDescription)
                }
            }
        }

        if let window = windowProvider() {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
            DispatchQueue.main.async { window.makeFirstResponder(input) }
        } else {
            handleResponse(alert.runModal())
        }
    }

    private func startUploadFromUI() {
        guard let fileURL = selectedFileURL else {
            alertHandler(L("请先选择安装包", "Select a package first"), L("请拖入或选择 .apk、.hap 或 .ipa 安装包。", "Drop or select a .apk, .hap, or .ipa file."))
            return
        }
        guard let apiKey = PgyerKeychain.loadAPIKey() else {
            promptForAPIKey { [weak self] in
                self?.startUploadFromUI()
            }
            return
        }
        guard let runner else { return }
        guard !runner.isRunning else {
            alertHandler(L("仍有任务在运行", "Another task is running"), L("请等待当前任务结束或先停止它。", "Wait for the current task to finish or stop it first."))
            return
        }
        let desc = descField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        resultRow.isHidden = true
        lastResultURL = nil

        runner.runNativeTask(
            name: L("上传到蒲公英", "Upload to Pgyer"),
            commandLine: "pgyer-upload \(fileURL.lastPathComponent)",
            needsConfirmation: false
        ) { [weak self] ctx in
            let result = PgyerClient.upload(
                fileURL: fileURL,
                apiKey: apiKey,
                updateDescription: desc.isEmpty ? nil : desc,
                context: ctx
            )
            switch result {
            case .success(let info):
                var lines: [String] = [
                    "==================================================",
                    "上传成功！",
                    "应用页面：\(info.appPageURL.absoluteString)",
                ]
                if let name = info.buildName, !name.isEmpty {
                    lines.append("应用名称：\(name)")
                }
                if let ver = info.buildVersion, !ver.isEmpty {
                    let buildNo = info.buildBuildVersion.map { " (build \($0))" } ?? ""
                    lines.append("版本信息：\(ver)\(buildNo)")
                }
                if let qr = info.qrCodeURL, !qr.isEmpty {
                    lines.append("二维码地址：\(qr)")
                }
                lines.append("==================================================\n")
                ctx.emit(lines.joined(separator: "\n"))
                DispatchQueue.main.async {
                    self?.lastResultURL = info.appPageURL
                    self?.resultLinkLabel.stringValue = info.appPageURL.absoluteString
                    self?.resultRow.isHidden = false
                    ToastCenter.shared.show(
                        L("蒲公英上传成功", "Uploaded to Pgyer"),
                        detail: info.appPageURL.absoluteString,
                        style: .success
                    )
                }
                return 0
            case .failure(let error):
                if case PgyerError.cancelled = error {
                    ctx.emit("上传已取消。\n")
                    return 130
                }
                ctx.emit("❌ \(error.localizedDescription)\n", isError: true)
                return 1
            }
        }
    }
}
