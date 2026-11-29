import Foundation
import Testing
@testable import ICTCore

@Suite struct ChatAPITests {
    func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    @Test func endpointURLs() {
        #expect(ChatAPI.endpoint(format: .openAI, baseURL: "https://api.deepseek.com/v1/", path: "chat/completions")?.absoluteString
                == "https://api.deepseek.com/v1/chat/completions")
        #expect(ChatAPI.endpoint(format: .anthropic, baseURL: "https://api.anthropic.com", path: "messages")?.absoluteString
                == "https://api.anthropic.com/v1/messages")
        #expect(ChatAPI.endpoint(format: .anthropic, baseURL: "https://api.anthropic.com/v1", path: "models")?.absoluteString
                == "https://api.anthropic.com/v1/models")
    }

    @Test func headers() {
        #expect(ChatAPI.headers(format: .openAI, apiKey: "sk-1")["Authorization"] == "Bearer sk-1")
        #expect(ChatAPI.headers(format: .openAI, apiKey: "")["Authorization"] == nil)  // 本地服务不需要密钥
        let a = ChatAPI.headers(format: .anthropic, apiKey: "k")
        #expect(a["x-api-key"] == "k")
        #expect(a["anthropic-version"] == "2023-06-01")
    }

    @Test func openAIBodyPutsSystemFirst() {
        let body = json(ChatAPI.requestBody(format: .openAI, model: "deepseek-chat", system: "S",
                                            messages: [.init(role: .user, content: "hi")]))
        let messages = body["messages"] as? [[String: String]]
        #expect(messages?.first?["role"] == "system")
        #expect(messages?.last?["content"] == "hi")
        #expect(body["stream"] as? Bool == true)
    }

    @Test func anthropicBodyUsesTopLevelSystemAndLowLatencySettings() {
        let haiku = json(ChatAPI.requestBody(format: .anthropic, model: "claude-haiku-5-5", system: "S",
                                             messages: [.init(role: .user, content: "hi")]))
        #expect(haiku["system"] as? String == "S")
        #expect((haiku["messages"] as? [[String: String]])?.count == 1)
        #expect((haiku["thinking"] as? [String: String])?["type"] == "disabled")
        #expect((haiku["cache_control"] as? [String: String])?["type"] == "ephemeral")
        let sonnet = json(ChatAPI.requestBody(format: .anthropic, model: "claude-sonnet-5-5", system: "S", messages: []))
        #expect((sonnet["thinking"] as? [String: String])?["type"] == "between_tools")
        let opus = json(ChatAPI.requestBody(format: .anthropic, model: "claude-opus-5-5", system: "S", messages: []))
        #expect(opus["thinking"] == nil)
        #expect((opus["output_config"] as? [String: String])?["effort"] == "low")
        let other = json(ChatAPI.requestBody(format: .anthropic, model: "claude-haiku-4-5", system: "S", messages: []))
        #expect(other["thinking"] == nil && other["output_config"] == nil)
    }

    @Test func parseOpenAIStream() {
        #expect(ChatAPI.parse(line: #"data: {"choices":[{"delta":{"content":"你好"}}]}"#, format: .openAI) == .text("你好"))
        #expect(ChatAPI.parse(line: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#, format: .openAI) == nil)
        #expect(ChatAPI.parse(line: "data: [DONE]", format: .openAI) == .done)
        #expect(ChatAPI.parse(line: ": keep-alive", format: .openAI) == nil)
        #expect(ChatAPI.parse(line: #"data: {"error":{"message":"Invalid API key"}}"#, format: .openAI) == .error("Invalid API key"))
    }

    @Test func parseAnthropicStream() {
        #expect(ChatAPI.parse(line: #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}"#,
                              format: .anthropic) == .text("Hello"))
        #expect(ChatAPI.parse(line: #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"x"}}"#,
                              format: .anthropic) == nil)
        #expect(ChatAPI.parse(line: "event: message_stop", format: .anthropic) == nil)
        #expect(ChatAPI.parse(line: #"data: {"type":"message_stop"}"#, format: .anthropic) == .done)
        #expect(ChatAPI.parse(line: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#,
                              format: .anthropic) == .error("Overloaded"))
    }

    @Test func errorBodiesAndModelLists() {
        #expect(ChatAPI.errorMessage(fromBody: Data(#"{"error":{"message":"bad key"}}"#.utf8), status: 401) == "bad key")
        #expect(ChatAPI.errorMessage(fromBody: Data(), status: 502) == "HTTP 502")
        #expect(ChatAPI.modelIDs(from: Data(#"{"data":[{"id":"b"},{"id":"a"}]}"#.utf8)) == ["a", "b"])
    }

    @Test func thinkFalseOnlyForLocalOllama() {
        // 只有本机的 Ollama 才关思考，云端 API 和 LM Studio 的请求体里不出现 think。
        #expect(ChatAPI.disablesThinking(format: .openAI, baseURL: "http://localhost:11434/v1"))
        #expect(ChatAPI.disablesThinking(format: .openAI, baseURL: "http://127.0.0.1:9000/v1", name: "Ollama"))
        #expect(!ChatAPI.disablesThinking(format: .openAI, baseURL: "http://localhost:1234/v1"))
        #expect(!ChatAPI.disablesThinking(format: .openAI, baseURL: "https://api.openai.com/v1"))
        #expect(!ChatAPI.disablesThinking(format: .openAI, baseURL: "https://api.deepseek.com/v1", name: "Ollama"))
        #expect(!ChatAPI.disablesThinking(format: .anthropic, baseURL: "http://localhost:11434"))

        let local = json(ChatAPI.requestBody(format: .openAI, model: "qwen3:14b", system: "S",
                                             messages: [.init(role: .user, content: "hi")], disableThinking: true))
        #expect(local["think"] as? Bool == false)
        // Ollama 的 /v1 只认 reasoning_effort（think 会被忽略）。
        #expect(local["reasoning_effort"] as? String == "none")
        let cloud = json(ChatAPI.requestBody(format: .openAI, model: "deepseek-chat", system: "S",
                                             messages: [.init(role: .user, content: "hi")]))
        #expect(cloud["think"] == nil && cloud["reasoning_effort"] == nil)
        // Anthropic 格式即使误传也不加。
        let anthropic = json(ChatAPI.requestBody(format: .anthropic, model: "claude-haiku-5-5", system: "S",
                                                 messages: [], disableThinking: true))
        #expect(anthropic["think"] == nil && anthropic["reasoning_effort"] == nil)
    }

    @Test func historyTrimsInBlocks() {
        // 保留 12 轮：攒到 18 轮（36 条）之前不删，超过时一次删回 12 轮，这样连续几句的请求开头相同，提示缓存能命中。
        #expect(ChatAPI.historyMessagesToDrop(count: 0, keepTurns: 12) == 0)
        #expect(ChatAPI.historyMessagesToDrop(count: 26, keepTurns: 12) == 0)
        #expect(ChatAPI.historyMessagesToDrop(count: 36, keepTurns: 12) == 0)
        #expect(ChatAPI.historyMessagesToDrop(count: 38, keepTurns: 12) == 14)
        // 上下文从不少于 keepTurns 轮。
        for count in stride(from: 0, through: 100, by: 2) {
            let drop = ChatAPI.historyMessagesToDrop(count: count, keepTurns: 12)
            #expect(drop == 0 || count - drop == 24)
        }
        #expect(ChatAPI.historyMessagesToDrop(count: 6, keepTurns: 1) == 4)
    }

    @Test func stripThinking() {
        #expect(ChatAPI.stripThinking("<think>\nLet me translate.\n</think>\n\n大家好。") == "大家好。")
        #expect(ChatAPI.stripThinking("<think>\nstill thinking") == "")
        #expect(ChatAPI.stripThinking("<think></think>你好") == "你好")
        #expect(ChatAPI.stripThinking("  你好  ") == "你好")
        #expect(ChatAPI.stripThinking("前<think>x</think>后") == "前后")
    }

    @Test func localEndpoints() {
        #expect(ChatEndpointPreset.isLocal(baseURL: "http://localhost:11434/v1"))
        #expect(ChatEndpointPreset.isLocal(baseURL: "http://127.0.0.1:1234/v1"))
        #expect(!ChatEndpointPreset.isLocal(baseURL: "https://api.deepseek.com/v1"))
    }
}
