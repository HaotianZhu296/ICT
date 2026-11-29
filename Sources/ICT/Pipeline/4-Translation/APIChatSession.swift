import Foundation
import ICTCore

/// 一问一答式的大模型会话：翻译、AI 助手、笔记共用。Claude Code 命令行和 HTTP 接口都实现它。
protocol ChatSession: Translator {
    /// 会话是新开的（第一次，或轮数用完换了新会话）时发 `newSessionMessage`，否则发 `ongoingMessage`。
    func request(newSessionMessage: String, ongoingMessage: String,
                 onPartial: @escaping @Sendable (String) -> Void) async throws -> String
    /// 提前准备好，第一次提问不用等。
    func warmUp()
}

extension ClaudeTranslator: ChatSession {}

/// 通过 HTTP 调用 OpenAI 兼容接口或 Anthropic Messages API 的会话（用户自己的 API 密钥，或 Ollama 等本地服务）。
/// 对话历史保存在本机内存里，每次请求都要带上历史。翻译只保留最近 `historyTurns` 轮作为上下文，
/// 控制每次请求的 token 数；AI 助手需要完整的字幕记录，保留全部历史，超过 `maxTurns` 轮才开新会话。
final class APIChatSession: ChatSession, @unchecked Sendable {
    struct Config {
        var format: ChatAPIFormat
        var baseURL: String
        var apiKey: String?
        var model: String
        var systemPrompt: String
        var displayName: String
        var maxTurns = 40
        /// 只保留最近这么多轮对话；nil 表示保留全部。
        var historyTurns: Int?
        var timeout: TimeInterval = 30
    }

    let name: String
    private let config: Config
    private let lock = NSLock()
    // 以下只在 lock 内访问。
    private var history: [ChatMessage] = []
    private var current: Task<String, Error>?

    init(config: Config) {
        self.config = config
        name = config.displayName
    }

    func warmUp() {}

    func translate(_ text: String, context: ContextPairs, onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        try await request(newSessionMessage: Prompts.translationMessage(text: text, context: context),
                          ongoingMessage: text, onPartial: onPartial)
    }

    func request(newSessionMessage: String, ongoingMessage: String,
                 onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        let messages: [ChatMessage] = lock.withLock {
            if let keep = config.historyTurns {
                history.removeFirst(ChatAPI.historyMessagesToDrop(count: history.count, keepTurns: keep))
            } else if history.count >= config.maxTurns * 2 {
                history = []
            }
            let text = history.isEmpty ? newSessionMessage : ongoingMessage
            return history + [ChatMessage(role: .user, content: text)]
        }
        let task = Task { try await self.stream(messages, onPartial: onPartial) }
        lock.withLock { current = task }
        let reply = try await task.value
        lock.withLock {
            history = messages + [ChatMessage(role: .assistant, content: reply)]
            current = nil
        }
        return reply
    }

    func shutdown() {
        lock.withLock {
            current?.cancel()
            current = nil
            history = []
        }
    }

    private func stream(_ messages: [ChatMessage], onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        let path = config.format == .anthropic ? "messages" : "chat/completions"
        guard let url = ChatAPI.endpoint(format: config.format, baseURL: config.baseURL, path: path) else {
            throw TranslatorError.apiFailed(L("接口地址无效：%@", config.baseURL), persistent: true)
        }
        var request = URLRequest(url: url, timeoutInterval: config.timeout)
        request.httpMethod = "POST"
        for (key, value) in ChatAPI.headers(format: config.format, apiKey: config.apiKey) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = ChatAPI.requestBody(
            format: config.format, model: config.model, system: config.systemPrompt, messages: messages,
            disableThinking: ChatAPI.disablesThinking(format: config.format, baseURL: config.baseURL, name: config.displayName))

        let bytes: URLSession.AsyncBytes, response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: request)
        } catch let error as URLError {
            throw Self.localError(baseURL: config.baseURL, name: config.displayName, model: config.model,
                                  urlErrorCode: error.code.rawValue) ?? error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes.prefix(4096) { body.append(byte) }
            if let local = Self.localError(baseURL: config.baseURL, name: config.displayName, model: config.model,
                                           status: status, body: body) {
                throw local
            }
            // 密钥错误、没有权限、模型不存在：重试没有意义，改用备用引擎。
            throw TranslatorError.apiFailed(ChatAPI.errorMessage(fromBody: body, status: status),
                                            persistent: [400, 401, 403, 404].contains(status))
        }
        // 本地模型可能把思考内容放进正文（<think>…</think>），只留正文。
        let isLocal = ChatEndpointPreset.isLocal(baseURL: config.baseURL)
        func visible(_ raw: String) -> String {
            isLocal ? ChatAPI.stripThinking(raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var text = ""
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                switch ChatAPI.parse(line: line, format: config.format) {
                case .text(let delta):
                    text += delta
                    onPartial(isLocal ? ChatAPI.stripThinking(text) : text)
                case .done:
                    return visible(text)
                case .error(let message):
                    throw TranslatorError.apiFailed(message, persistent: false)
                case nil:
                    continue
                }
            }
        } catch let error as URLError {
            throw Self.localError(baseURL: config.baseURL, name: config.displayName, model: config.model,
                                  urlErrorCode: error.code.rawValue) ?? error
        }
        return visible(text)
    }

    /// 本机服务（Ollama、LM Studio）连不上、超时、没有这个模型时，换成告诉用户怎么做的说明；其他错误返回 nil。
    static func localError(baseURL: String, name: String = "", model: String?, urlErrorCode: Int? = nil,
                           status: Int? = nil, body: Data? = nil) -> TranslatorError? {
        let text = body.map { String(decoding: $0.prefix(4096), as: UTF8.self) }
        let problem = LocalModelErrors.classify(urlErrorCode: urlErrorCode, status: status, body: text)
        guard let problem,
              let message = LocalModelErrors.friendlyMessage(baseURL: baseURL, name: name, model: model,
                                                             urlErrorCode: urlErrorCode, status: status, body: text,
                                                             memoryBytes: ProcessInfo.processInfo.physicalMemory)
        else { return nil }
        // 服务没开、模型没下载：每句重试都会失败，改用备用翻译；超时多半是模型正在加载，下一句再试。
        return .localModelUnavailable(message, persistent: problem != .timedOut)
    }

    /// 读取服务提供的模型列表（“获取模型列表”按钮用）。
    static func fetchModels(format: ChatAPIFormat, baseURL: String, apiKey: String?, name: String = "") async throws -> [String] {
        guard let url = ChatAPI.endpoint(format: format, baseURL: baseURL, path: "models") else {
            throw TranslatorError.apiFailed(L("接口地址无效：%@", baseURL), persistent: true)
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        for (key, value) in ChatAPI.headers(format: format, apiKey: apiKey) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError {
            throw localError(baseURL: baseURL, name: name, model: nil, urlErrorCode: error.code.rawValue) ?? error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw TranslatorError.apiFailed(ChatAPI.errorMessage(fromBody: data, status: status), persistent: true)
        }
        let models = ChatAPI.modelIDs(from: data)
        // 本机服务开着但一个模型也没有：告诉用户去下载或加载。
        if models.isEmpty, let server = LocalModelServer.detect(baseURL: baseURL, name: name) {
            let message = LocalModelErrors.message(
                .noModels, server: server, address: LocalModelErrors.address(of: baseURL), model: nil,
                suggestedModel: LocalModelAdvice.recommendedModel(memoryBytes: ProcessInfo.processInfo.physicalMemory))
            throw TranslatorError.localModelUnavailable(message, persistent: true)
        }
        return models
    }
}

/// API 密钥保存在系统钥匙串里，不写入设置文件，也不出现在日志里。
enum KeychainStore {
    private static let service = "com.ict.api-key"

    static func key(for id: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setKey(_ key: String, for id: UUID) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var item = base
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// 按模型选择创建会话：Claude Code 命令行，或某个模型服务。Apple 本地翻译不是大模型，返回 nil。
enum ChatSessionFactory {
    enum Failure: LocalizedError {
        case claudeNotFound
        case endpointMissing
        case notLanguageModel

        var errorDescription: String? {
            switch self {
            case .claudeNotFound: TranslatorError.claudeNotFound.localizedDescription
            case .endpointMissing: L("找不到所选的模型服务，请在“模型服务”中重新选择。")
            case .notLanguageModel: L("这个功能需要大模型：请选择 Claude Code，或在“模型服务”中添加一个模型。")
            }
        }
    }

    @MainActor
    /// - historyTurns: HTTP 接口只保留最近这么多轮作为上下文（翻译用）；nil 表示保留全部（AI 助手用）。
    static func make(_ choice: ModelChoice, settings: AppSettings, systemPrompt: String,
                     maxTurns: Int, historyTurns: Int? = nil, timeout: TimeInterval) throws -> ChatSession {
        switch choice {
        case .apple, .google:
            throw Failure.notLanguageModel
        case .claudeCode(let model):
            guard let exe = ClaudeCLI.locate(customPath: settings.claudePath) else { throw Failure.claudeNotFound }
            return ClaudeTranslator(config: .init(executable: exe, model: model, systemPrompt: systemPrompt,
                                                  maxTurnsPerSession: maxTurns, timeout: timeout))
        case .endpoint(let id, let model):
            guard let endpoint = settings.endpoint(id) else { throw Failure.endpointMissing }
            return APIChatSession(config: .init(
                format: endpoint.format, baseURL: endpoint.baseURL, apiKey: KeychainStore.key(for: id),
                model: model, systemPrompt: systemPrompt, displayName: settings.displayName(choice),
                maxTurns: maxTurns, historyTurns: historyTurns, timeout: timeout))
        }
    }
}
