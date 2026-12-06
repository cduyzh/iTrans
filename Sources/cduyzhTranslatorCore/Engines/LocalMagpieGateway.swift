import Foundation
import CoreFoundation

enum LocalMagpieGatewayError: LocalizedError, Equatable {
    case invalidEndpoint
    case unavailable
    case timeout
    case notMagpie
    case modelRequired
    case invalidReasoningEffort
    case httpStatus(Int)
    case invalidResponse
    case responseTooLarge
    case truncatedResponse

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Magpie 网关地址必须是本机 http/https 地址（localhost、127.0.0.1 或 ::1）。"
        case .unavailable:
            return "无法连接本机 Magpie 网关，请先启动 Magpie 并检查网关地址。"
        case .timeout:
            return "Magpie 网关请求超时，已取消本次请求；请检查上游模型响应或稍后重试。"
        case .notMagpie:
            return "该本机地址未返回有效的 Magpie 服务标识，请检查网关地址。"
        case .modelRequired:
            return "请先从下拉列表选择 Magpie 模型，再使用网关直连翻译。"
        case .invalidReasoningEffort:
            return "思考程度无效，请重新选择模型支持的思考程度。"
        case .httpStatus(let status):
            return "Magpie 网关返回状态码 \(status)，请在 Magpie 中检查模型和上游连接。"
        case .invalidResponse:
            return "Magpie 网关未返回有效译文或模型列表。"
        case .responseTooLarge:
            return "Magpie 网关返回的数据过大，请分段翻译。"
        case .truncatedResponse:
            return "译文超出模型输出长度，已停止显示不完整结果；请分段翻译。"
        }
    }
}

struct LocalMagpieTranslation: Sendable {
    let content: String
    let promptTokens: Int
    let completionTokens: Int
    let reasoningTokens: Int
    let totalTokens: Int
    let latencyMs: Int
}

/// Uses Magpie's documented local integration, without reading or copying any account credentials.
/// https://usemagpie.ai/docs/integrate
struct LocalMagpieGateway {
    static let defaultEndpoint = "http://127.0.0.1:3425"
    static let maximumResponseBytes = 8 * 1_024 * 1_024
    // Reuse the local HTTP connection pool instead of creating a session for each translation.
    private static let directSession = URLSession(configuration: directSessionConfiguration())

    let endpoint: URL
    private let session: URLSession
    private let redirectBlocker = MagpieRedirectBlocker()

    init(endpoint: String = LocalMagpieGateway.discoveredEndpoint(), session: URLSession? = nil) throws {
        self.endpoint = try Self.normalizedEndpoint(endpoint)
        self.session = session ?? Self.directSession
    }

    /// Read only the documented port setting. Magpie owns the file and its other values.
    static func discoveredEndpoint(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let configHome = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config").path
        let file = URL(fileURLWithPath: configHome).appendingPathComponent("magpie/settings.json")
        guard let data = try? Data(contentsOf: file), data.count <= 1_024 * 1_024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = object["port"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue),
              (1...65_535).contains(number.intValue) else { return defaultEndpoint }
        return "http://127.0.0.1:\(number.intValue)"
    }

    static func directSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // Only this loopback session bypasses system proxies. Magpie keeps control of upstream routing.
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return configuration
    }

    func validateService(timeout: TimeInterval = 2) async throws {
        try await Self.withDeadline(timeout: timeout) {
            try await validateServiceWithinDeadline(timeout: Self.normalizedTimeout(timeout))
        }
    }

    private func validateServiceWithinDeadline(timeout: TimeInterval) async throws {
        let data = try await send(path: "api/hello", timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["name"] as? String)?.lowercased() == "magpie" else {
            throw LocalMagpieGatewayError.notMagpie
        }
    }

    func loadModels(timeout: TimeInterval = 10) async throws -> [LocalCodexCLIModelChoice] {
        try await Self.withDeadline(timeout: timeout) {
            try await loadModelsWithinDeadline(timeout: Self.normalizedTimeout(timeout))
        }
    }

    private func loadModelsWithinDeadline(timeout: TimeInterval) async throws -> [LocalCodexCLIModelChoice] {
        try await validateService(timeout: min(timeout, 2))
        let data = try await send(path: "v1/models", timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["data"] as? [[String: Any]] else {
            throw LocalMagpieGatewayError.invalidResponse
        }
        var seen = Set<String>()
        var choices: [LocalCodexCLIModelChoice] = []
        for model in models {
            guard model["hidden"] as? Bool != true,
                  let rawID = model["id"] as? String else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let name = (model["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let structured = (model["supported_reasoning_levels"] as? [[String: Any]])?
                .compactMap { $0["effort"] as? String } ?? []
            let rawEfforts = structured.isEmpty ? (model["reasoning_levels"] as? [String] ?? []) : structured
            var seenEfforts = Set<String>()
            let efforts = rawEfforts.filter { Self.isSafeToken($0) && seenEfforts.insert($0).inserted }
            choices.append(LocalCodexCLIModelChoice(
                modelID: id,
                displayName: name.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                reasoningEfforts: efforts,
                defaultReasoningEffort: ""
            ))
        }
        guard !choices.isEmpty else { throw LocalMagpieGatewayError.invalidResponse }
        return choices
    }

    func translate(
        model: String,
        reasoningEffort: String,
        systemPrompt: String,
        sourceText: String,
        timeout: TimeInterval
    ) async throws -> LocalMagpieTranslation {
        try await Self.withDeadline(timeout: timeout) {
            try await translateWithinDeadline(
                model: model,
                reasoningEffort: reasoningEffort,
                systemPrompt: systemPrompt,
                sourceText: sourceText,
                timeout: Self.normalizedTimeout(timeout)
            )
        }
    }

    private func translateWithinDeadline(
        model: String,
        reasoningEffort: String,
        systemPrompt: String,
        sourceText: String,
        timeout: TimeInterval
    ) async throws -> LocalMagpieTranslation {
        try Task.checkCancellation()
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LocalMagpieGatewayError.modelRequired }
        guard reasoningEffort.isEmpty || reasoningEffort == "default" || Self.isSafeToken(reasoningEffort) else {
            throw LocalMagpieGatewayError.invalidReasoningEffort
        }
        let start = ContinuousClock.now
        try await validateService(timeout: min(timeout, 2))
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": systemPrompt], ["role": "user", "content": sourceText]],
            "stream": false
        ]
        if !reasoningEffort.isEmpty && reasoningEffort != "default" { body["reasoning_effort"] = reasoningEffort }
        let data = try await send(path: "v1/chat/completions", body: JSONSerialization.data(withJSONObject: body), timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], let choice = choices.first,
              let message = choice["message"] as? [String: Any] else {
            throw LocalMagpieGatewayError.invalidResponse
        }
        guard choice["finish_reason"] as? String != "length" else { throw LocalMagpieGatewayError.truncatedResponse }
        // Never surface a provider's reasoning_content as a translation.
        let text: String
        if let content = message["content"] as? String { text = content }
        else if let parts = message["content"] as? [[String: Any]] {
            text = parts.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }.joined()
        } else { throw LocalMagpieGatewayError.invalidResponse }
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw LocalMagpieGatewayError.invalidResponse }
        let usage = object["usage"] as? [String: Any] ?? [:]
        let prompt = max(0, usage["prompt_tokens"] as? Int ?? 0)
        let completion = max(0, usage["completion_tokens"] as? Int ?? 0)
        let details = usage["completion_tokens_details"] as? [String: Any] ?? [:]
        let elapsed = start.duration(to: .now).components
        return LocalMagpieTranslation(
            content: content,
            promptTokens: prompt,
            completionTokens: completion,
            reasoningTokens: max(0, details["reasoning_tokens"] as? Int ?? 0),
            totalTokens: max(0, usage["total_tokens"] as? Int ?? (prompt + completion)),
            latencyMs: Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        )
    }

    private func send(path: String, body: Data? = nil, timeout: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        let url = endpoint.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.timeoutInterval = Self.normalizedTimeout(timeout)
        // This is Magpie's documented local caller label, not an upstream API key.
        request.setValue("Bearer magpie-itrans", forHTTPHeaderField: "Authorization")
        request.setValue("iTrans/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirectBlocker)
            return try await withTaskCancellationHandler {
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse, response.url == url else {
                    throw LocalMagpieGatewayError.invalidResponse
                }
                guard (200...299).contains(http.statusCode) else {
                    // Never include a response body; an upstream may echo private request information.
                    throw LocalMagpieGatewayError.httpStatus(http.statusCode)
                }
                guard response.expectedContentLength <= Self.maximumResponseBytes else {
                    throw LocalMagpieGatewayError.responseTooLarge
                }
                var data = Data()
                data.reserveCapacity(min(Self.maximumResponseBytes, max(0, Int(response.expectedContentLength))))
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < Self.maximumResponseBytes else { throw LocalMagpieGatewayError.responseTooLarge }
                    data.append(byte)
                }
                try Task.checkCancellation()
                return data
            } onCancel: {
                // AsyncBytes can be suspended inside next() after a tiny body chunk. Cancelling
                // its URLSession task unblocks that wait immediately instead of waiting for more bytes.
                bytes.task.cancel()
            }
        } catch {
            try Task.checkCancellation()
            if let error = error as? LocalMagpieGatewayError { throw error }
            if (error as? URLError)?.code == .cancelled { throw error }
            if (error as? URLError)?.code == .timedOut { throw LocalMagpieGatewayError.timeout }
            throw LocalMagpieGatewayError.unavailable
        }
    }

    private static func normalizedTimeout(_ timeout: TimeInterval) -> TimeInterval {
        // Bound extreme inputs before converting seconds to a Duration for the deadline task.
        timeout.isFinite ? min(86_400, max(0.1, timeout)) : 30
    }

    /// The HTTP request timeout is an idle timeout: a peer sending occasional bytes can keep it
    /// alive indefinitely. This deadline includes service validation, POST and the complete body.
    private static func withDeadline<T: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(normalizedTimeout(timeout)))
                throw LocalMagpieGatewayError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return result
        }
    }

    private static func normalizedEndpoint(_ value: String) throws -> URL {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let rawHost = components.host,
              ["localhost", "127.0.0.1", "::1"].contains(rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "/", "/v1", "/v1/"].contains(components.path),
              components.port == nil || (1...65_535).contains(components.port!) else {
            throw LocalMagpieGatewayError.invalidEndpoint
        }
        components.scheme = scheme
        components.path = ""
        guard let url = components.url else { throw LocalMagpieGatewayError.invalidEndpoint }
        return url
    }

    private static func isSafeToken(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z][A-Za-z0-9_-]{0,31}$", options: .regularExpression) != nil
    }
}

private final class MagpieRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
