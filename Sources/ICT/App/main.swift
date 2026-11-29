import AVFoundation
import AppKit
import ICTCore
import os
import SwiftUI

// 命令行自检模式（不启动界面）：
//   ICT --transcribe-file <音频文件> [--locale en-US] [--guard zh-CN]（过滤中文说话声）[--realtime]（按真实速度播放）
//   ICT --transcribe-system <秒数> [--locale en-US] [--with-mic]：识别电脑正在播放的声音（要通过 App 包启动，权限才记在 ICT 上）
//   ICT --translate "句子1" "句子2" ... [--engine claude|google|apple|api]
//     --engine api 时：--format openai|anthropic --base-url URL --model 模型名，密钥从环境变量 ICT_API_KEY 读取 [--model haiku] [--target zh-Hans] [--correct]（按发音纠正识别错误）
//     [--lines-file 文件]（一行一句）[--correct-only [--no-google]]（只纠正原文，再用 Google 翻译，同 Google 用户的自动纠正口音）
let arguments = CommandLine.arguments

func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

/// 自检用的识别来源：音频文件，或电脑正在播放的声音（录若干秒）。
enum TranscribeSource {
    case file(String)
    case system(seconds: Int)
}

func runTranscribe(_ source: TranscribeSource) async {
    let locale = option("--locale") ?? "en-US"
    let engine = TranscriptionEngine()
    let start = Date()
    let segmenter = SegmenterBox()
    @Sendable func stamp() -> String { String(format: "%6.2fs", Date().timeIntervalSince(start)) }
    do {
        try await engine.start(localeID: locale, guardLocaleID: option("--guard"),
                               onStatus: { message, _ in print("[status] \(message)") }, onEvent: { event in
            switch event {
            case .volatile(let text):
                print("\(stamp()) ~ \(text)")
            case .final(let result):
                let conf = result.confidences.isEmpty ? 0 : result.confidences.reduce(0, +) / Double(result.confidences.count)
                print("\(stamp()) = \(result.text)  [conf \(String(format: "%.2f", conf))]")
                let unsure = zip(result.words, result.confidences).filter { $0.1 < 0.5 }
                if !unsure.isEmpty { print("        unsure: " + unsure.map { "\($0.0) \(String(format: "%.2f", $0.1))" }.joined(separator: ", ")) }
                for s in await segmenter.add(result.text) { print("\(stamp()) >>> SEGMENT: \(s)") }
                if result.endsClause { for s in await segmenter.flush() { print("\(stamp()) >>> SEGMENT (breath): \(s)") } }
            case .filtered(let text):
                print("\(stamp()) x FILTERED: \(text)")
            }
        })
        switch source {
        case .system(let seconds):
            // --with-mic：先打开麦克风再录系统声音，和“两者”模式一样（蓝牙耳机会切到通话模式）。
            let mic = MicrophoneCapture()
            if arguments.contains("--with-mic") { try mic.start { _ in } }
            defer { mic.stop() }
            let capture = SystemAudioCapture()
            // 采样率变了（例如蓝牙耳机进出通话模式）时打印新格式。
            let lastRate = UncheckedSendable(OSAllocatedUnfairLock(initialState: 0.0))
            try capture.start { buffer in
                let rate = buffer.format.sampleRate
                if lastRate.value.withLock({ old in defer { old = rate }; return old != rate }) {
                    print("\(stamp()) [system] \(buffer.format)")
                }
                engine.append(buffer)
            }
            for _ in 0..<seconds {
                try await Task.sleep(for: .seconds(1))
                print("\(stamp()) [level \(String(format: "%.3f", engine.inputStatus.level))]")
            }
            capture.stop()
        case .file(let path):
            try await feedFile(path, to: engine)
        }
        await engine.stop()
        for s in await segmenter.flush() { print("\(stamp()) >>> SEGMENT (flush): \(s)") }
        print("[done] \(stamp())")
    } catch {
        print("[error] \(error.localizedDescription)")
        exit(1)
    }
}

/// 把音频文件送进识别器：`--realtime` 时按真实速度播放，否则一次喂完。
func feedFile(_ path: String, to engine: TranscriptionEngine) async throws {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = file.processingFormat
    print("[file] \(file.length) frames @ \(format.sampleRate) Hz, \(format.channelCount) ch")
    if arguments.contains("--realtime") {
        let capture = FileCapture(url: URL(fileURLWithPath: path))
        try capture.start { engine.append($0) }
        try await Task.sleep(for: .seconds(Double(file.length) / format.sampleRate + 3))
        capture.stop()
    } else {
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { break }
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            engine.append(buffer)
        }
    }
}

actor SegmenterBox {
    var segmenter = Segmenter()
    func add(_ text: String) -> [String] { segmenter.addFinal(text) }
    func flush() -> [String] { segmenter.flushAll() }
}

func runTranslate(_ texts: [String]) async {
    let source = LanguageOption.source(option("--source") ?? "en-US")
    let target = LanguageOption.target(option("--target") ?? "zh-Hans")
    // --lines-file：从文件读句子（一行一句），句子多时不用全写在命令行上。
    var texts = texts
    if let path = option("--lines-file"), let content = try? String(contentsOfFile: path, encoding: .utf8) {
        texts = content.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    if arguments.contains("--correct-only") {
        await runCorrectOnly(texts, source: source, target: target)
        return
    }
    let translator: Translator
    if option("--engine") == "google" {
        translator = GoogleTranslator(source: source, target: target)
    } else if option("--engine") == "apple" {
        guard #available(macOS 26, *) else {
            print("[error] Apple 本地翻译需要 macOS 26")
            exit(1)
        }
        translator = AppleTranslator(source: source, target: target)
    } else if option("--engine") == "api" {
        guard let base = option("--base-url"), let model = option("--model") else {
            print("[error] --engine api 需要 --base-url 和 --model")
            exit(1)
        }
        translator = APIChatSession(config: .init(
            format: option("--format") == "anthropic" ? .anthropic : .openAI, baseURL: base,
            apiKey: ProcessInfo.processInfo.environment["ICT_API_KEY"], model: model,
            systemPrompt: Prompts.translatorSystemPrompt(source: source, target: target,
                                                         correctMishearings: arguments.contains("--correct")),
            displayName: model, historyTurns: 12))
    } else {
        guard let exe = ClaudeCLI.locate(customPath: "") else {
            print("[error] \(TranslatorError.claudeNotFound.localizedDescription)")
            exit(1)
        }
        print("[claude] \(exe.path)")
        let claude = ClaudeTranslator(config: .init(
            executable: exe, model: option("--model") ?? "haiku",
            systemPrompt: Prompts.translatorSystemPrompt(source: source, target: target,
                                                         correctMishearings: arguments.contains("--correct"))))
        claude.warmUp()
        translator = claude
    }
    var history: ContextPairs = []
    for text in texts {
        let t0 = Date()
        let firstToken = FirstTokenClock()
        do {
            let raw = try await translator.translate(text, context: history) { _ in firstToken.mark() }
            let first = firstToken.elapsed(since: t0).map { String(format: "%.2fs", $0) } ?? "-"
            let cjk = ["zh", "ja", "ko"].contains { target.translationCode.hasPrefix($0) }
            let (result, corrected) = TranslationOutput.split(raw, original: text, targetIsCJK: cjk)
            print(String(format: "[%.2fs, 首字 %@] %@\n    → %@", Date().timeIntervalSince(t0), first, text, result))
            if let corrected { print("    ✎ \(corrected)") }
            history.append((corrected ?? text, result))
        } catch {
            print("[error] \(error.localizedDescription)")
            translator.shutdown()
            exit(1)
        }
    }
    translator.shutdown()
}

/// --correct-only（配合 --engine api）：和 Google 用户的“自动纠正口音”一样，大模型只纠正原文（`requestCorrection`），
/// 纠正了的句子再用 Google 重翻。每句打印纠正耗时和 Google 耗时。
func runCorrectOnly(_ texts: [String], source: LanguageOption, target: LanguageOption) async {
    guard let base = option("--base-url"), let model = option("--model") else {
        print("[error] --correct-only 需要 --engine api --base-url 和 --model")
        exit(1)
    }
    let corrector = APIChatSession(config: .init(
        format: option("--format") == "anthropic" ? .anthropic : .openAI, baseURL: base,
        apiKey: ProcessInfo.processInfo.environment["ICT_API_KEY"], model: model,
        systemPrompt: Prompts.correctorSystemPrompt(source: source),
        displayName: option("--name") ?? model, historyTurns: 12, timeout: 25))
    let google = GoogleTranslator(source: source, target: target)
    var sources: [String] = []
    for text in texts {
        let t0 = Date()
        var corrected: String?
        do {
            let reply = try await corrector.request(
                newSessionMessage: Prompts.correctionMessage(text: text, context: Array(sources.suffix(6))),
                ongoingMessage: text, onPartial: { _ in })
            corrected = CorrectionOutput.parse(reply, original: text)
            print(String(format: "[纠正 %.2fs] %@\n    raw: %@", Date().timeIntervalSince(t0), text,
                         reply.replacingOccurrences(of: "\n", with: "⏎")))
        } catch {
            print(String(format: "[纠正失败 %.2fs] %@: %@", Date().timeIntervalSince(t0), text, error.localizedDescription))
        }
        if let corrected { print("    ✎ \(corrected)") }
        if !arguments.contains("--no-google") {
            let t1 = Date()
            let translation = (try? await google.translate(corrected ?? text, context: [], onPartial: { _ in })) ?? "(失败)"
            print(String(format: "    [Google %.2fs] → %@", Date().timeIntervalSince(t1), translation))
        }
        sources.append(corrected ?? text)
    }
    corrector.shutdown()
}

final class FirstTokenClock: @unchecked Sendable {
    private let lock = NSLock()
    private var at: Date?
    func mark() { lock.withLock { if at == nil { at = Date() } } }
    func elapsed(since t0: Date) -> TimeInterval? { lock.withLock { at.map { $0.timeIntervalSince(t0) } } }
}

// 用真实的字幕窗口（含滚动区域、缩放手柄）离屏截图：--render-window out.png [--hover]（显示快捷按钮）[--hover-tool 设置]（鼠标停在某个按钮上）[--idle]（未开始）[--light|--dark]（外观）
// 固定高度模式先 `defaults write ICT overlayHeight -float 200` 再运行。
if let out = option("--render-window") {
    MainActor.assumeIsolated {
        let controller = SubtitleController(settings: AppSettings.shared)
        controller.loadPreview(running: !arguments.contains("--idle"))
        let overlay = OverlayWindowController(
            controller: controller, settings: AppSettings.shared,
            actions: OverlayActions(toggleRunning: {}, togglePause: {}, togglePin: {}, minimize: {}, showHistory: {}, showSettings: {}, quit: {}, toggleAssistant: {}, settingsChanged: {}, manageModels: {}))
        overlay.state.isHovering = arguments.contains("--hover")
        overlay.state.hoveredTool = option("--hover-tool").map(L)
        if arguments.contains("--light") { overlay.panel.appearance = NSAppearance(named: .aqua) }
        if arguments.contains("--dark") { overlay.panel.appearance = NSAppearance(named: .darkAqua) }
        overlay.panel.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        overlay.show()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        guard let view = overlay.panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        print("saved \(out) \(view.bounds.size)")
    }
    exit(0)
}

/// 把一个 SwiftUI 界面放进离屏窗口截图（设置、历史记录窗口用）。
@MainActor func renderOffscreen(_ view: some View, size: NSSize?, to out: String) {
    let window = NSWindow(contentViewController: NSHostingController(rootView: view))
    if let size { window.setContentSize(size) }
    window.appearance = NSAppearance(named: arguments.contains("--dark") ? .darkAqua : .aqua)
    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    guard let content = window.contentView,
          let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
    content.cacheDisplay(in: content.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    print("saved \(out) \(content.bounds.size)")
}

// 设置窗口离屏截图：--render-settings out.png [--section audio|subtitles|…]（滚到这一组）[--dark]
if let out = option("--render-settings") {
    MainActor.assumeIsolated {
        let state = SettingsViewState()
        // 先显示，再像点侧边栏一样切到要看的那一组（验证滚动）。
        if let section = option("--section").flatMap(SettingsSection.init(rawValue:)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { state.section = section }
        }
        let view = SettingsView(settings: AppSettings.shared, state: state,
                                onTranslationSettingsChanged: {}, onAppearanceChanged: {}, onManageModels: {},
                                onResetOverlay: {}, onDone: {})
        renderOffscreen(view, size: nil, to: out)
    }
    exit(0)
}

// 一键总结自检：总结记录文件夹里最新的一份记录并打印（总结文件会存在记录旁边）：--summarize-latest
if arguments.contains("--summarize-latest") {
    Task { @MainActor in
        let model = ArchiveModel(settings: AppSettings.shared)
        model.reload()
        print("[file] \(model.selection?.lastPathComponent ?? "none")")
        model.summarize()
        while model.summarizing { try? await Task.sleep(for: .milliseconds(200)) }
        print(model.error ?? model.summary ?? "")
        exit(0)
    }
    dispatchMain()
}

// 历史记录窗口离屏截图（读真实的记录文件夹）：--render-archive out.png [--dark]
if let out = option("--render-archive") {
    MainActor.assumeIsolated {
        let model = ArchiveModel(settings: AppSettings.shared)
        model.reload()
        renderOffscreen(ArchiveView(model: model), size: NSSize(width: 860, height: 560), to: out)
    }
    exit(0)
}

// 字幕窗口压力测试（离屏）：快速追加字幕、不停更新“正在说”，报告主线程最长卡顿、窗口高度有没有变，
// 以及最后是否还停在最新一句。加 --streaming：句子先“翻译中”再逐字出译文（检查贴底跟随）。
// 用户拖出来的高度先 `defaults write ICT overlayHeight -float 130`。
if arguments.contains("--stress-overlay") {
    MainActor.assumeIsolated {
        let controller = SubtitleController(settings: AppSettings.shared)
        let overlay = OverlayWindowController(
            controller: controller, settings: AppSettings.shared,
            actions: OverlayActions(toggleRunning: {}, togglePause: {}, togglePin: {}, minimize: {}, showHistory: {}, showSettings: {}, quit: {}, toggleAssistant: {}, settingsChanged: {}, manageModels: {}))
        overlay.panel.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        overlay.show()
        var maxGap = 0.0, last = Date(), n = 0, ticks = 0
        var minHeight = CGFloat.infinity, maxHeight: CGFloat = 0
        let started = Date()
        let streaming = arguments.contains("--streaming")
        let timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            let now = Date()
            maxGap = max(maxGap, now.timeIntervalSince(last))
            last = now
            ticks += 1
            MainActor.assumeIsolated {
                minHeight = min(minHeight, overlay.panel.frame.height)
                maxHeight = max(maxHeight, overlay.panel.frame.height)
                if ticks % 3 == 0 {
                    controller.debugUpdateLive(String(repeating: "word ", count: ticks % 25 + 1))
                }
                if streaming {
                    // 像真实翻译一样：句子先进入“翻译中”，译文每 40 毫秒多出两个字。
                    if ticks % 2 == 0 { controller.debugAdvanceStreaming(by: 2) }
                    if ticks % 60 == 0, n < 400 {
                        n += 1
                        controller.debugAppendStreaming(
                            source: "Line \(n): so the longest common subsequence " + String(repeating: "and more ", count: n % 9),
                            translation: "第 \(n) 句 " + String(repeating: "最长公共子序列", count: n % 6 + 2))
                    }
                } else if ticks % 4 == 0, n < 400 {
                    n += 1
                    controller.debugAppend(
                        source: "Line \(n): so the longest common subsequence " + String(repeating: "and more ", count: n % 9),
                        translation: "第 \(n) 句 " + String(repeating: "最长公共子序列", count: n % 6 + 1),
                        live: "")
                }
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(20))
        let elapsed = Date().timeIntervalSince(started)
        timer.invalidate()
        // 停止追加后等滚动动画结束，再看是否停在最新一句。
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        var distance = "-"
        if #available(macOS 15, *) { distance = String(format: "%.0f", overlay.state.follow.distanceFromBottom) }
        print(String(format: "lines %d, ticks %d in %.1fs, max main-thread gap %.3fs, window height %.0f–%.0f pt, following latest: %@, distance from bottom: %@ pt",
                     n, ticks, elapsed, maxGap, minHeight, maxHeight, overlay.state.atBottom ? "yes" : "NO", distance))
    }
    exit(0)
}

// 主线程监视自检：故意卡住主线程 8 秒，应在 ~/Library/Logs/ICT/ 生成 hang-*.txt。
if arguments.contains("--test-watchdog") {
    MainThreadWatchdog.shared.start()
    Thread.sleep(forTimeInterval: 1.5)
    DispatchQueue.main.async {
        Thread.sleep(forTimeInterval: 8)
        print("main thread resumed")
        exit(0)
    }
    dispatchMain()
}

// AI 助手端到端自检（真的调用 Claude）：--assistant-test <字幕记录.md> [--ask "问题"]
// 先只给前一半字幕问一次，再给全部字幕问一次（验证“新会话带全部字幕 / 之后只带新增字幕”）。
if let path = option("--assistant-test") {
    MainActor.assumeIsolated {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        // 记录格式：**[13:41:05]** 原文
        let entries: [SubtitleLine] = text.split(separator: "\n").compactMap { raw in
            guard raw.hasPrefix("**["), let close = raw.firstIndex(of: "]"),
                  let body = raw.range(of: "** ", range: close..<raw.endIndex) else { return nil }
            let parts = raw[raw.index(raw.startIndex, offsetBy: 3)..<close].split(separator: ":").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            let seconds = Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
            var line = SubtitleLine(time: today.addingTimeInterval(seconds), sourceLabel: nil, source: String(raw[body.upperBound...]))
            line.state = .done
            return line
        }
        let assistant = AssistantSession(settings: AppSettings.shared)
        assistant.newConversation()
        // newConversation 只带“开始”之后的字幕；自检时把开始时间放到最早一句之前。
        var visible = Array(entries.prefix(entries.count / 2))
        assistant.transcript = { (visible, "") }
        assistant.debugBackdate(to: today)
        @MainActor func ask(_ q: String) {
            let t0 = Date()
            assistant.ask(q)
            while assistant.isAnswering { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            print(String(format: "[%.1fs] Q: %@\nA: %@\n", Date().timeIntervalSince(t0), q, assistant.messages.last?.text ?? ""))
        }
        if let question = option("--ask") {
            // 自定义问题（例如让它把总结存成文件），带上全部字幕。
            visible = entries
            ask(question)
            for file in assistant.messages.last?.files ?? [] {
                print("[file] \(file.url?.path ?? "-") \(file.error ?? "")")
            }
            assistant.shutdown()
            exit(0)
        }
        print("[lines] first half \(visible.count) / all \(entries.count)")
        ask("在讲哪个算法？一句话。")
        visible = entries
        ask("最后几分钟讲到哪一步了？一句话。")
        assistant.shutdown()
    }
    exit(0)
}

// AI 助手面板离屏截图：--render-assistant out.png
if let out = option("--render-assistant") {
    MainActor.assumeIsolated {
        let assistant = AssistantSession(settings: AppSettings.shared)
        assistant.debugLoad([
            ("在讲哪个算法？", "在讲用动态规划（**bottom-up**）求**最长公共子序列**（LCS）：用二维表 `c[i][j]` 填 X=53142、Y=23145，先把第 0 行和第 0 列初始化为 0。"),
            ("最后几分钟讲到哪一步了？", "开始填非基础格子了：两个末尾字符不相等时取 `max(c[i-1][j], c[i][j-1])`。"),
        ])
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 380, height: 420), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: AssistantView(assistant: assistant, settings: AppSettings.shared, onClose: {}))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        guard let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        print("saved \(out) \(view.bounds.size)")
    }
    exit(0)
}

// 整条链路 + 字幕导出自检：--export-test <音频文件> <输出.srt>
// 按真实速度“播放”音频文件，走识别、分句、翻译，结束后把 SRT 写到输出文件。
if let path = option("--export-test"), let i = arguments.firstIndex(of: "--export-test"), i + 2 < arguments.count {
    let out = arguments[i + 2]
    setenv("ICT_TEST_AUDIO_FILE", path, 1)
    let duration = (try? AVAudioFile(forReading: URL(fileURLWithPath: path))).map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
    Task { @MainActor in
        let controller = SubtitleController(settings: AppSettings.shared)
        await controller.start()
        try? await Task.sleep(for: .seconds(duration + 4))
        await controller.stop()
        // 等翻译做完（最多 30 秒）。
        for _ in 0..<300 where controller.backlog > 0 || controller.lines.contains(where: { $0.state == .translating || $0.state == .waiting }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let srt = controller.subtitleFileContents(format: .srt)
        try? srt.write(toFile: out, atomically: true, encoding: .utf8)
        print(srt)
        controller.shutdown()
        exit(0)
    }
    dispatchMain()
}

// 自检模式不能阻塞主线程（Translation 框架需要主线程的 run loop），所以用 dispatchMain。
if let path = option("--transcribe-file") {
    Task.detached { await runTranscribe(.file(path)); exit(0) }
    dispatchMain()
} else if let seconds = option("--transcribe-system").flatMap(Int.init) {
    Task.detached { await runTranscribe(.system(seconds: seconds)); exit(0) }
    dispatchMain()
} else if let i = arguments.firstIndex(of: "--translate") {
    let texts = arguments[(i + 1)...].prefix { !$0.hasPrefix("--") }
    Task.detached { await runTranslate(Array(texts)); exit(0) }
    dispatchMain()
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
