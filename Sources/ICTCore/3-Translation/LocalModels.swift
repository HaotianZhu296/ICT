import Foundation

/// 本机运行的模型服务（通过 OpenAI 兼容接口调用）。
public enum LocalModelServer: String, Sendable {
    case ollama
    case lmStudio
    case other

    /// 地址指向本机时按端口（或名称）判断是哪种服务；不是本机地址返回 nil。
    public static func detect(baseURL: String, name: String = "") -> LocalModelServer? {
        guard ChatEndpointPreset.isLocal(baseURL: baseURL) else { return nil }
        let url = URL(string: baseURL.trimmingCharacters(in: .whitespaces))
        switch url?.port {
        case 11434: return .ollama
        case 1234: return .lmStudio
        default: break
        }
        let hint = (name + " " + (url?.host ?? "")).lowercased()
        if hint.contains("ollama") { return .ollama }
        if hint.contains("lm studio") || hint.contains("lmstudio") { return .lmStudio }
        return .other
    }

    public var displayName: String {
        switch self {
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .other: NSLocalizedString("本地模型服务", comment: "")
        }
    }
}

/// 按本机内存推荐本地模型。只是建议，不是硬性限制：内存里还要放系统和其他程序，
/// Apple 芯片的统一内存大约只有 2/3–3/4 能交给 GPU。体积是 Ollama 默认 4-bit 量化的下载大小。
public enum LocalModelAdvice {
    public enum Tier: Equatable, Sendable {
        /// 12 GB 以下（8 GB 的机器）
        case small
        /// 约 16 GB
        case medium
        /// 约 24 GB
        case large
        /// 约 32–36 GB
        case extraLarge
        /// 48 GB 及以上
        case huge
    }

    /// 适合实时翻译的 Ollama 模型（都不是 thinking 版本）。
    public static let qwen3Small = "qwen3:4b"
    public static let qwen3Fast = "qwen3:8b"
    public static let qwen3Balanced = "qwen3:14b"

    /// 内存字节数换算成 GB（四舍五入，16 GB 的机器报 17179869184 字节）。
    public static func gigabytes(_ bytes: UInt64) -> Int {
        Int((Double(bytes) / 1_073_741_824).rounded())
    }

    public static func tier(memoryBytes: UInt64) -> Tier {
        let gb = Double(memoryBytes) / 1_073_741_824
        switch gb {
        case ..<12: return .small
        case ..<20: return .medium
        case ..<28: return .large
        case ..<48: return .extraLarge
        default: return .huge
        }
    }

    /// 这台机器最推荐的 Ollama 模型（用在拉取命令的示例里）。
    public static func recommendedModel(memoryBytes: UInt64) -> String {
        switch tier(memoryBytes: memoryBytes) {
        case .small: qwen3Small
        case .medium: qwen3Fast
        case .large, .extraLarge, .huge: qwen3Balanced
        }
    }

    /// 添加 Ollama 时预填的模型，推荐的排在前面（第一个就是“测试”用的模型）。
    public static func ollamaExamples(memoryBytes: UInt64) -> [String] {
        switch tier(memoryBytes: memoryBytes) {
        case .small: [qwen3Small, qwen3Fast]
        case .medium: [qwen3Fast, qwen3Balanced]
        case .large, .extraLarge, .huge: [qwen3Balanced, qwen3Fast]
        }
    }

    /// 给用户看的建议，写明大约占用。
    public static func summary(memoryBytes: UInt64) -> String {
        let key: String
        switch tier(memoryBytes: memoryBytes) {
        case .small:
            key = "本机内存约 %d GB：建议用 qwen3:4b（约 2.5 GB）；qwen3:8b（约 5.2 GB）偏紧，要先关掉其他程序；不建议 14B 及更大的模型。"
        case .medium:
            key = "本机内存约 %d GB：推荐 qwen3:8b（约 5.2 GB）；qwen3:14b（约 9.3 GB）也能用，但最好先关掉其他大程序；不建议 20B 及更大的模型。"
        case .large:
            key = "本机内存约 %d GB：推荐 qwen3:14b（约 9.3 GB），中文好，速度和质量平衡；gpt-oss:20b（约 13 GB）可以用；30B 的 instruct 版本（约 19 GB）偏紧，要关掉其他大程序。"
        case .extraLarge:
            key = "本机内存约 %d GB：推荐 qwen3:14b（约 9.3 GB）；gpt-oss:20b（约 13 GB）和 30B 的 instruct 版本（约 19 GB）也可以用。"
        case .huge:
            key = "本机内存约 %d GB：qwen3:14b（约 9.3 GB）最快；30B 的 instruct 版本（约 19 GB）更准确。"
        }
        return String(format: NSLocalizedString(key, comment: ""), gigabytes(memoryBytes))
            + NSLocalizedString("这只是建议，不是硬性限制。不要选 thinking（思考）版本，实时翻译会变慢、输出格式也容易乱。", comment: "")
    }
}

/// 本地模型服务出错时，把连接错误和 HTTP 错误说成用户能照着做的话。
public enum LocalModelErrors {
    public enum Problem: Equatable, Sendable {
        /// 服务没开（连接被拒绝、找不到主机）。
        case notRunning
        /// 连上了但迟迟没有回应（多半是正在加载模型，或模型太大）。
        case timedOut
        /// 服务开着，但没有这个模型（没下载、没加载）。
        case modelMissing
        /// 服务开着，但一个模型也没有。
        case noModels
    }

    /// 根据 URLError 代码或 HTTP 状态和正文判断是哪种问题；认不出来返回 nil（照原样显示服务的错误）。
    public static func classify(urlErrorCode: Int? = nil, status: Int? = nil, body: String? = nil) -> Problem? {
        if let code = urlErrorCode {
            switch code {
            case URLError.cannotConnectToHost.rawValue, URLError.cannotFindHost.rawValue,
                 URLError.networkConnectionLost.rawValue, URLError.dnsLookupFailed.rawValue,
                 URLError.notConnectedToInternet.rawValue:
                return .notRunning
            case URLError.timedOut.rawValue:
                return .timedOut
            default:
                return nil
            }
        }
        guard let status, status == 400 || status == 404 else { return nil }
        let text = (body ?? "").lowercased()
        // “404 page not found” 是地址路径错了（例如少了 /v1），不是模型不存在。
        guard text.contains("model") else { return nil }
        let missing = ["not found", "try pulling", "does not exist", "no models loaded", "not loaded", "model_not_found"]
        return missing.contains(where: text.contains) ? .modelMissing : nil
    }

    /// 给用户看的说明。`model` 是正在用的模型；`suggestedModel` 用在“还没有模型”时的拉取命令里。
    public static func message(_ problem: Problem, server: LocalModelServer, address: String,
                               model: String?, suggestedModel: String) -> String {
        let model = (model?.isEmpty == false ? model : nil)
        func format(_ key: String, _ args: CVarArg...) -> String {
            String(format: NSLocalizedString(key, comment: ""), arguments: args)
        }
        switch (problem, server) {
        case (.notRunning, .ollama):
            return format("连不上 Ollama（%@）。请先安装并打开 Ollama（https://ollama.com），在终端运行 ollama pull %@ 下载模型，然后点“获取列表”或“测试”。",
                          address, model ?? suggestedModel)
        case (.notRunning, .lmStudio):
            return format("连不上 LM Studio（%@）。请打开 LM Studio，在“开发者”页面启动本地服务器并加载一个模型，然后点“获取列表”或“测试”。", address)
        case (.notRunning, .other):
            return format("连不上本地模型服务（%@）。请确认服务已经启动，地址和端口填写正确。", address)
        case (.timedOut, _):
            return format("%@ 响应超时。第一次使用时加载模型要等一会儿，请稍后再试；一直超时的话，可能是模型太大、内存不够，可以换小一点的模型。",
                          server.displayName)
        case (.modelMissing, .ollama):
            let name = model ?? suggestedModel
            return format("Ollama 里还没有模型 %@。请在终端运行 ollama pull %@，下载完成后再试；也可以点“获取列表”选择已下载的模型。", name, name)
        case (.modelMissing, .lmStudio):
            return model.map { format("LM Studio 里没有加载模型 %@。请在 LM Studio 里下载并加载这个模型，或点“获取列表”选择已加载的模型。", $0) }
                ?? NSLocalizedString("LM Studio 里没有加载模型。请在 LM Studio 里下载并加载一个模型，再点“获取列表”。", comment: "")
        case (.modelMissing, .other):
            return format("本地服务里找不到模型 %@。请先下载或加载这个模型，或点“获取列表”选择已有的模型。", model ?? "")
        case (.noModels, .ollama):
            return format("Ollama 已经启动，但还没有下载模型。请在终端运行 ollama pull %@，再点“获取列表”。", suggestedModel)
        case (.noModels, .lmStudio):
            return NSLocalizedString("LM Studio 的本地服务器已经启动，但没有可用的模型。请在 LM Studio 里下载并加载一个模型，再点“获取列表”。", comment: "")
        case (.noModels, .other):
            return NSLocalizedString("服务没有返回模型列表，请手动填写模型名。", comment: "")
        }
    }

    /// 地址里的“主机:端口”，例如 localhost:11434。
    public static func address(of baseURL: String) -> String {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespaces)), let host = url.host else { return baseURL }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// 本地服务出错时的友好说明；不是本机地址或认不出的错误返回 nil。
    public static func friendlyMessage(baseURL: String, name: String = "", model: String?,
                                       urlErrorCode: Int? = nil, status: Int? = nil, body: String? = nil,
                                       memoryBytes: UInt64) -> String? {
        guard let server = LocalModelServer.detect(baseURL: baseURL, name: name),
              let problem = classify(urlErrorCode: urlErrorCode, status: status, body: body)
        else { return nil }
        return message(problem, server: server, address: address(of: baseURL), model: model,
                       suggestedModel: LocalModelAdvice.recommendedModel(memoryBytes: memoryBytes))
    }
}
