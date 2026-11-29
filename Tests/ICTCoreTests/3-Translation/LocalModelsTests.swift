import Foundation
import Testing
@testable import ICTCore

@Suite struct LocalModelsTests {
    let gb: UInt64 = 1_073_741_824

    // MARK: - 预设

    @Test func ollamaPresetSuggestsNonThinkingQwen3() {
        let ollama = ChatEndpointPreset.all.first { $0.name == "Ollama" }
        #expect(ollama?.exampleModels.contains("qwen3:14b") == true)
        #expect(ollama?.exampleModels.contains("qwen3:8b") == true)
        #expect(ollama?.needsKey == false)
        #expect(ollama?.localServer == .ollama)
        // 不预填 30B 或 thinking 版本。
        for model in ollama?.exampleModels ?? [] {
            #expect(!model.contains("30b") && !model.contains("thinking"))
        }
        let lmStudio = ChatEndpointPreset.all.first { $0.name == "LM Studio" }
        #expect(lmStudio?.localServer == .lmStudio)
        #expect(ChatEndpointPreset.all.first { $0.name == "OpenAI" }?.localServer == nil)
    }

    @Test func detectServer() {
        #expect(LocalModelServer.detect(baseURL: "http://localhost:11434/v1") == .ollama)
        #expect(LocalModelServer.detect(baseURL: "http://127.0.0.1:1234/v1") == .lmStudio)
        #expect(LocalModelServer.detect(baseURL: "http://localhost:8080/v1") == .other)
        #expect(LocalModelServer.detect(baseURL: "http://localhost:8080/v1", name: "My Ollama") == .ollama)
        #expect(LocalModelServer.detect(baseURL: "https://api.openai.com/v1") == nil)
        #expect(LocalModelServer.detect(baseURL: "https://example.com:11434/v1") == nil)
    }

    // MARK: - 按内存推荐

    @Test func tiers() {
        #expect(LocalModelAdvice.tier(memoryBytes: 8 * gb) == .small)
        #expect(LocalModelAdvice.tier(memoryBytes: 16 * gb) == .medium)
        #expect(LocalModelAdvice.tier(memoryBytes: 18 * gb) == .medium)
        #expect(LocalModelAdvice.tier(memoryBytes: 24 * gb) == .large)
        #expect(LocalModelAdvice.tier(memoryBytes: 36 * gb) == .extraLarge)
        #expect(LocalModelAdvice.tier(memoryBytes: 64 * gb) == .huge)
        #expect(LocalModelAdvice.gigabytes(16 * gb) == 16)
    }

    @Test func recommendationsFollowMemory() {
        #expect(LocalModelAdvice.recommendedModel(memoryBytes: 8 * gb) == "qwen3:4b")
        #expect(LocalModelAdvice.recommendedModel(memoryBytes: 16 * gb) == "qwen3:8b")
        #expect(LocalModelAdvice.recommendedModel(memoryBytes: 24 * gb) == "qwen3:14b")
        #expect(LocalModelAdvice.recommendedModel(memoryBytes: 128 * gb) == "qwen3:14b")
        #expect(LocalModelAdvice.ollamaExamples(memoryBytes: 16 * gb) == ["qwen3:8b", "qwen3:14b"])
        #expect(LocalModelAdvice.ollamaExamples(memoryBytes: 24 * gb) == ["qwen3:14b", "qwen3:8b"])
    }

    @Test func summaryText() {
        let s16 = LocalModelAdvice.summary(memoryBytes: 16 * gb)
        #expect(s16.contains("约 16 GB"))
        #expect(s16.contains("推荐 qwen3:8b"))
        #expect(s16.contains("关掉其他大程序"))
        #expect(s16.contains("不建议 20B"))
        #expect(s16.contains("不是硬性限制"))
        let s24 = LocalModelAdvice.summary(memoryBytes: 24 * gb)
        #expect(s24.contains("推荐 qwen3:14b"))
        #expect(s24.contains("gpt-oss:20b"))
        #expect(s24.contains("30B 的 instruct 版本"))
        #expect(s24.contains("偏紧"))
        #expect(LocalModelAdvice.summary(memoryBytes: 8 * gb).contains("qwen3:4b"))
        #expect(LocalModelAdvice.summary(memoryBytes: 64 * gb).contains("约 64 GB"))
    }

    // MARK: - 友好错误

    @Test func classifyConnectionErrors() {
        #expect(LocalModelErrors.classify(urlErrorCode: URLError.cannotConnectToHost.rawValue) == .notRunning)
        #expect(LocalModelErrors.classify(urlErrorCode: URLError.cannotFindHost.rawValue) == .notRunning)
        #expect(LocalModelErrors.classify(urlErrorCode: URLError.timedOut.rawValue) == .timedOut)
        #expect(LocalModelErrors.classify(urlErrorCode: URLError.cancelled.rawValue) == nil)
    }

    @Test func classifyHTTPErrors() {
        // Ollama 没拉取的模型
        #expect(LocalModelErrors.classify(status: 404,
                                          body: #"{"error":{"message":"model \"qwen3:14b\" not found, try pulling it first","type":"api_error"}}"#)
                == .modelMissing)
        // LM Studio 没加载模型
        #expect(LocalModelErrors.classify(status: 400, body: #"{"error":"No models loaded. Please load a model."}"#) == .modelMissing)
        // 路径错了（少了 /v1）不是模型不存在
        #expect(LocalModelErrors.classify(status: 404, body: "404 page not found") == nil)
        #expect(LocalModelErrors.classify(status: 500, body: "model not found") == nil)
        #expect(LocalModelErrors.classify(status: 401, body: "unauthorized") == nil)
    }

    @Test func friendlyMessages() {
        let notRunning = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:11434/v1", model: "qwen3:14b",
            urlErrorCode: URLError.cannotConnectToHost.rawValue, memoryBytes: 24 * gb)
        #expect(notRunning?.contains("连不上 Ollama（localhost:11434）") == true)
        #expect(notRunning?.contains("https://ollama.com") == true)
        #expect(notRunning?.contains("ollama pull qwen3:14b") == true)
        #expect(notRunning?.contains("获取列表") == true)

        // 获取列表时还没有模型名：用按内存推荐的模型举例。
        let fetch = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:11434/v1", model: nil,
            urlErrorCode: URLError.cannotConnectToHost.rawValue, memoryBytes: 16 * gb)
        #expect(fetch?.contains("ollama pull qwen3:8b") == true)

        let lmStudio = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:1234/v1", model: "qwen3-14b",
            urlErrorCode: URLError.cannotConnectToHost.rawValue, memoryBytes: 24 * gb)
        #expect(lmStudio?.contains("LM Studio（localhost:1234）") == true)
        #expect(lmStudio?.contains("启动本地服务器") == true)

        let missing = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:11434/v1", model: "qwen3:14b", status: 404,
            body: #"{"error":{"message":"model \"qwen3:14b\" not found, try pulling it first"}}"#, memoryBytes: 24 * gb)
        #expect(missing?.contains("Ollama 里还没有模型 qwen3:14b") == true)
        #expect(missing?.contains("ollama pull qwen3:14b") == true)

        let lmMissing = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:1234/v1", model: "qwen3-14b", status: 404,
            body: #"{"error":"model 'qwen3-14b' not found"}"#, memoryBytes: 24 * gb)
        #expect(lmMissing?.contains("LM Studio 里没有加载模型 qwen3-14b") == true)

        let timeout = LocalModelErrors.friendlyMessage(
            baseURL: "http://localhost:11434/v1", model: "qwen3:14b",
            urlErrorCode: URLError.timedOut.rawValue, memoryBytes: 24 * gb)
        #expect(timeout?.contains("响应超时") == true)

        // 云端 API 的错误照原样显示。
        #expect(LocalModelErrors.friendlyMessage(
            baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat",
            urlErrorCode: URLError.cannotConnectToHost.rawValue, memoryBytes: 24 * gb) == nil)
    }

    @Test func noModelsMessage() {
        let ollama = LocalModelErrors.message(.noModels, server: .ollama, address: "localhost:11434",
                                              model: nil, suggestedModel: "qwen3:14b")
        #expect(ollama.contains("ollama pull qwen3:14b"))
        let lm = LocalModelErrors.message(.noModels, server: .lmStudio, address: "localhost:1234",
                                          model: nil, suggestedModel: "qwen3:14b")
        #expect(lm.contains("加载一个模型"))
    }

    @Test func addressOfBaseURL() {
        #expect(LocalModelErrors.address(of: "http://localhost:11434/v1") == "localhost:11434")
        #expect(LocalModelErrors.address(of: "http://studio.local/v1") == "studio.local")
    }
}
