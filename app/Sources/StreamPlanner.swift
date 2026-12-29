import CoreGraphics
import Foundation

/// Incremental, quote- and escape-aware JSON step extractor that yields each validated `Decision`
/// inside `"steps": [ { ... }, { ... } ]` the millisecond its closing `}` arrives over an SSE stream.
struct StreamingStepExtractor {
    let allowedActions: Set<String>
    private var buffer = ""
    private var scanIndex: String.Index
    private var foundStepsArray = false
    private var finishedStepsArray = false
    private var needsSeparator = false
    private(set) var rejected = false
    private var inString = false
    private var escaped = false
    private var objectDepth = 0
    private var currentObjStart: String.Index? = nil
    private(set) var emittedCount = 0
    private(set) var maxSteps = 4

    init(allowedActions: [String], maxSteps: Int = 4) {
        self.allowedActions = Set(allowedActions)
        self.maxSteps = max(1, min(8, maxSteps))
        self.scanIndex = buffer.startIndex
    }

    var fullText: String { buffer }

    /// Feed a new text delta from an SSE stream and immediately return any newly completed, validated `Decision` objects.
    mutating func feed(_ delta: String) throws -> [Decision] {
        guard !rejected else { throw AgentError.invalid }
        guard !delta.isEmpty else { return [] }
        let prevOffset = buffer.distance(from: buffer.startIndex, to: scanIndex)
        let prevObjOffset = currentObjStart.map { buffer.distance(from: buffer.startIndex, to: $0) }
        buffer.append(delta)
        scanIndex = buffer.index(buffer.startIndex, offsetBy: prevOffset)
        if let o = prevObjOffset {
            currentObjStart = buffer.index(buffer.startIndex, offsetBy: o)
        }

        if finishedStepsArray || emittedCount >= maxSteps { return [] }

        if !foundStepsArray {
            guard let range = findStepsArrayStart(in: buffer) else { return [] }
            foundStepsArray = true
            scanIndex = range.upperBound
            inString = false
            escaped = false
            objectDepth = 0
            currentObjStart = nil
        }

        var newlyReady: [Decision] = []
        while scanIndex < buffer.endIndex && !finishedStepsArray && emittedCount < maxSteps {
            let ch = buffer[scanIndex]
            // Never advance to later actions if a prerequisite was malformed or disallowed.
            if objectDepth == 0 && !ch.isWhitespace {
                if needsSeparator && ch == "," {
                    needsSeparator = false
                    scanIndex = buffer.index(after:scanIndex)
                    continue
                }
                guard (!needsSeparator && ch == "{") || (ch == "]" && (needsSeparator || emittedCount == 0)) else {
                    rejected = true
                    throw AgentError.invalid
                }
            }
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if objectDepth == 0 {
                        currentObjStart = scanIndex
                    }
                    objectDepth += 1
                } else if ch == "}" {
                    if objectDepth > 0 {
                        objectDepth -= 1
                        if objectDepth == 0, let start = currentObjStart {
                            let slice = String(buffer[start...scanIndex])
                            currentObjStart = nil
                            guard let step = parseStepObject(slice) else {
                                rejected = true
                                throw AgentError.invalid
                            }
                            needsSeparator = true
                            emittedCount += 1
                            newlyReady.append(step)
                        }
                    }
                } else if ch == "]" && objectDepth == 0 {
                    finishedStepsArray = true
                }
            }
            scanIndex = buffer.index(after: scanIndex)
        }
        return newlyReady
    }

    /// Extract optional top-level `"note"` from the accumulated text once available.
    func extractNote() -> String {
        guard let obj = ModelConfig.extractJSONObject(from: buffer),
              let note = obj["note"] as? String else { return "" }
        return String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }

    /// Fallback finalize when a provider returns a single-action JSON `{"action":...,"argument":...}` or `{"done":...}` without `"steps"`.
    func finishFallback(actions: [String]) throws -> [Decision] {
        guard !rejected else {throw AgentError.invalid}
        if emittedCount > 0 { return [] }
        if let obj = ModelConfig.extractJSONObject(from: buffer) {
            if let doneText = obj["done"] as? String {
                return [Decision(action: "done", argument: doneText.trimmingCharacters(in: .whitespacesAndNewlines))]
            }
            if let answerText = obj["answer"] as? String {
                return [Decision(action: "answer", argument: answerText.trimmingCharacters(in: .whitespacesAndNewlines))]
            }
        }
        let batch = try ModelConfig.parseBatch(text: buffer, actions: actions)
        return batch.steps
    }

    private func findStepsArrayStart(in text: String) -> Range<String.Index>? {
        var idx = text.startIndex
        var inStr = false
        var esc = false
        var keyStart: String.Index? = nil
        var matchedKey = false
        while idx < text.endIndex {
            let ch = text[idx]
            if inStr {
                if esc {
                    esc = false
                } else if ch == "\\" {
                    esc = true
                } else if ch == "\"" {
                    inStr = false
                    if let ks = keyStart {
                        let key = String(text[ks..<idx])
                        matchedKey = (key == "steps")
                        keyStart = nil
                    }
                }
            } else {
                if ch == "\"" {
                    inStr = true
                    keyStart = text.index(after: idx)
                    matchedKey = false
                } else if matchedKey {
                    if ch == "[" {
                        return idx..<text.index(after: idx)
                    } else if !ch.isWhitespace && ch != ":" {
                        matchedKey = false
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private func parseStepObject(_ jsonText: String) -> Decision? {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawAction = (obj["action"] as? String) ?? (obj["tool"] as? String) else {
            return nil
        }
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowedActions.contains(action) else { return nil }
        let rawArg = (obj["argument"] as? String) ?? (obj["arg"] as? String) ?? ""
        let arg = (action == "type" || action == "paste")
            ? rawArg
            : rawArg.trimmingCharacters(in: .whitespacesAndNewlines)
        if arg.isEmpty && !FastActionDSL.zeroArgActions.contains(action) {
            return nil
        }
        guard arg.count <= 8000 else { return nil }
        return Decision(action: action, argument: arg)
    }
}

/// True SSE streaming client for OpenAI Responses, OpenRouter, Gemini, and Local OpenAI-compatible servers.
/// Yields each step as soon as its JSON object completes while the model is still streaming subsequent steps.
enum StreamPlanner {
    static func supportsStreaming(_ backend: Backend) -> Bool {
        switch backend {
        case .openAI, .openRouter, .gemini, .local:
            return true
        default:
            return false
        }
    }

    /// Extract the incremental text delta from a single SSE `data:` JSON line for a given backend.
    static func extractSSEDelta(backend: Backend, jsonLine: String) -> (delta: String?, done: Bool, failed: String?) {
        let trimmed = jsonLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[DONE]" { return (nil, true, nil) }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false, nil)
        }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            return (nil, true, msg)
        }
        switch backend {
        case .openAI:
            let evType = obj["type"] as? String ?? ""
            if evType == "response.output_text.delta", let d = obj["delta"] as? String {
                return (d, false, nil)
            }
            if evType == "response.completed" {
                return (nil, true, nil)
            }
            if evType == "response.failed" || evType == "error" {
                let msg = ((obj["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                    ?? (obj["message"] as? String)
                    ?? "Streaming response failed."
                return (nil, true, msg)
            }
            return (nil, false, nil)
        case .gemini:
            let cand = (obj["candidates"] as? [[String: Any]])?.first
            let parts = (cand?["content"] as? [String: Any])?["parts"] as? [[String: Any]]
            let joined = parts?.compactMap { $0["text"] as? String }.joined()
            return (joined?.isEmpty == false ? joined : nil, false, nil)
        default:
            // OpenRouter, Ollama, LM Studio, vLLM (Chat Completions SSE)
            let choice = (obj["choices"] as? [[String: Any]])?.first
            let delta = (choice?["delta"] as? [String: Any])?["content"] as? String
            let finish = choice?["finish_reason"] as? String
            let done = (finish != nil && !(finish ?? "").isEmpty && finish != "null")
            return (delta, done, nil)
        }
    }

    /// Build a streaming URLRequest from a prepared request (adds `stream: true` or `?alt=sse`).
    static func enableSSE(on baseReq: URLRequest, backend: Backend) throws -> URLRequest {
        var req = baseReq
        if backend == .gemini {
            if let u = req.url?.absoluteString.replacingOccurrences(of: ":generateContent", with: ":streamGenerateContent?alt=sse"),
               let newURL = URL(string: u) {
                req.url = newURL
            }
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            return req
        }
        if let bodyData = req.httpBody,
           var body = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            body["stream"] = true
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        return req
    }

    /// Build a streaming URLRequest for `config` (adds `stream: true` or `?alt=sse`).
    static func streamingRequest(
        config: ModelConfig,
        system: String,
        context: String,
        actions: [String],
        image: CGImage?,
        thinkingLevel: ThinkingLevel = .off,
        maxOutputTokens: Int? = nil
    ) throws -> URLRequest {
        let req = try config.payload(
            system: system,
            context: context,
            actions: actions,
            image: image,
            thinkingLevel: thinkingLevel,
            maxOutputTokens: maxOutputTokens
        )
        return try enableSSE(on: req, backend: config.backend)
    }

    /// Stream ultra-short line commands (`move`, `click`, `type`, `scroll`, `sleep`, `confirm`, `ink`, `done`, `noop`)
    /// over persistent WebSocket (OpenAI), HTTP/2 SSE (OpenRouter/Gemini/Local), or warm Antigravity ACP.
    /// Each command item is passed to `onItem` the instant its newline arrives; return `false` to halt early.
    @MainActor
    static func streamFastLoop(
        config: ModelConfig,
        system: String,
        messages: [ModelConfig.LoopMessage],
        promptCacheKey: String,
        allowedActions: [String] = FastActionDSL.allLoopActions,
        thinkingLevel: ThinkingLevel = .off,
        silentAction: Bool = false,
        nativeJSON: Bool = false,
        onThought: (@Sendable (String) -> Void)? = nil,
        onItem: @escaping @MainActor (FastStreamItem) async throws -> Bool
    ) async throws -> (rawText: String, emitted: Int) {
        let allowedSet = Set(allowedActions)
        var extractor = StreamingLineActionExtractor(allowedActions: allowedActions, earlyCutDone: silentAction)
        var jsonExtractor = StreamingStepExtractor(allowedActions: allowedActions, maxSteps: 8)
        let useAntigravityJSON = (config.backend == .antigravity && nativeJSON)
        let maxTokens = OutputBudget.maxOutputTokens(silentAction: silentAction, thinkingLevel: thinkingLevel, lineDSL: true)
        var emittedCount = 0
        var haltedEarly = false
        var rawAccumulated = ""

        @MainActor func emitItem(_ item: FastStreamItem) async throws -> Bool {
            if item != .noop { emittedCount += 1 }
            let keepGoing = try await onItem(item)
            if !keepGoing {
                haltedEarly = true
                return false
            }
            return true
        }

        @MainActor func processDelta(_ delta: String) async throws -> Bool {
            rawAccumulated.append(delta)
            if useAntigravityJSON {
                if !jsonExtractor.rejected {
                    if let steps = try? jsonExtractor.feed(delta) {
                        for step in steps {
                            if let item = FastActionDSL.fromJSONStep(action: step.action, argument: step.argument, allowedActions: allowedSet) {
                                let keep = try await emitItem(item)
                                if !keep { return false }
                            }
                        }
                    }
                }
                return true
            }
            let ready = extractor.feed(delta)
            for item in ready {
                let keep = try await emitItem(item)
                if !keep { return false }
            }
            return true
        }

        if config.backend == .openAI {
            let latestText = messages.last?.text ?? ""
            let latestImg = messages.last?.image
            let stream = OpenAIResponsesSocket.shared.streamTurn(
                apiKey: config.secret,
                model: config.effectiveModel,
                instructions: system,
                promptText: latestText,
                image: latestImg,
                promptCacheKey: promptCacheKey,
                preferNoReasoning: thinkingLevel != .deep,
                thinkingLevel: thinkingLevel,
                maxOutputTokens: maxTokens
            )
            for try await delta in stream {
                try Task.checkCancellation()
                let keepGoing = try await processDelta(delta)
                if !keepGoing { break }
            }
        } else if config.backend == .antigravity {
            let transcript = HarnessRuntime.shared.isACPSessionWarm
                ? (messages.last?.text ?? "")
                : messages.suffix(4).map { "\($0.role.uppercased()): \($0.text)" }.joined(separator: "\n")
            let latestImg = messages.last?.image
            let (stream, cancelStream) = try HarnessRuntime.shared.startAntigravityStream(
                model: config.effectiveModel,
                system: system,
                context: transcript,
                actions: allowedActions,
                image: latestImg,
                lineDSL: !useAntigravityJSON,
                nativeJSON: useAntigravityJSON,
                thinkingLevel: thinkingLevel,
                onThought: onThought
            )
            do {
                for try await delta in stream {
                    try Task.checkCancellation()
                    let keepGoing = try await processDelta(delta)
                    if !keepGoing {
                        cancelStream()
                        break
                    }
                }
            } catch {
                cancelStream()
                throw error
            }
        } else {
            var disableReasoning = false
            for attempt in 0..<2 {
                let rawReq = try config.conversationPayload(
                    system: system,
                    messages: messages,
                    actions: allowedActions,
                    fastLoop: true,
                    promptCacheKey: promptCacheKey,
                    structuredJSON: false,
                    disableReasoningParam: disableReasoning,
                    thinkingLevel: thinkingLevel,
                    maxOutputTokens: maxTokens
                )
                let req = try enableSSE(on: rawReq, backend: config.backend)
                let (bytes, response) = try await ModelConfig.http.bytes(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if !(200...299).contains(code) {
                    var errData = Data()
                    for try await b in bytes {
                        errData.append(b)
                        if errData.count >= 512 { break }
                    }
                    let bodyText = String(data: errData, encoding: .utf8) ?? ""
                    let lower = bodyText.lowercased()
                    if attempt == 0 && !disableReasoning && (code == 400 || code == 422) &&
                        (lower.contains("think") || lower.contains("reasoning") || lower.contains("effort")) {
                        disableReasoning = true
                        continue
                    }
                    let preview = SecretRedactor.redact(bodyText, extraSecrets: [config.secret])
                    switch code {
                    case 401, 403: throw ModelFailure(description: "Check the API key and model access.")
                    case 429: throw ModelFailure(description: "Rate or usage limit reached. Check the provider account.")
                    default: throw ModelFailure(description: "Model request failed (HTTP \(code)). \(preview.isEmpty ? "Check model and streaming support." : preview)")
                    }
                }

                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    guard line.hasPrefix("data:") else { continue }
                    let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    guard !payload.isEmpty else { continue }
                    let (delta, done, failed) = extractSSEDelta(backend: config.backend, jsonLine: payload)
                    if let failed {
                        throw ModelFailure(description: SecretRedactor.redact(failed, extraSecrets: [config.secret]))
                    }
                    if let delta, !delta.isEmpty {
                        let keepGoing = try await processDelta(delta)
                        if !keepGoing { break }
                    }
                    if haltedEarly || done { break }
                }
                break
            }
        }

        if !haltedEarly {
            if useAntigravityJSON {
                if emittedCount == 0 {
                    if let fallbackSteps = try? jsonExtractor.finishFallback(actions: allowedActions), !fallbackSteps.isEmpty {
                        for step in fallbackSteps {
                            if let item = FastActionDSL.fromJSONStep(action: step.action, argument: step.argument, allowedActions: allowedSet) {
                                let keep = try await emitItem(item)
                                if !keep { break }
                            }
                        }
                    } else {
                        // Graceful fallback if the model emitted raw line-DSL commands instead of JSON.
                        var lineFallback = StreamingLineActionExtractor(allowedActions: allowedActions, earlyCutDone: silentAction)
                        for item in lineFallback.feed(rawAccumulated) + lineFallback.finish() {
                            let keep = try await emitItem(item)
                            if !keep { break }
                        }
                    }
                }
            } else {
                for item in extractor.finish() {
                    let keep = try await emitItem(item)
                    if !keep { break }
                }
            }
        }
        return (useAntigravityJSON ? rawAccumulated : extractor.fullText, emittedCount)
    }

    /// Stream steps from the provider and invoke `onStep(step, index)` immediately as each step completes.
    /// If `onStep` returns `false`, streaming halts immediately (e.g., after a context-changing `open`/`visit`/`drag` or user stop).
    @MainActor
    static func streamPlan(
        config: ModelConfig,
        system: String,
        context: String,
        actions: [String],
        image: CGImage?,
        thinkingLevel: ThinkingLevel = .off,
        maxOutputTokens: Int? = nil,
        onStep: @escaping @MainActor (Decision, Int) async throws -> Bool
    ) async throws -> (note: String, emitted: Int) {
        let req = try streamingRequest(config: config, system: system, context: context, actions: actions, image: image, thinkingLevel: thinkingLevel, maxOutputTokens: maxOutputTokens)
        let (bytes, response) = try await ModelConfig.http.bytes(for: req)
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        guard (200...299).contains(code) else {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count >= 512 { break }
            }
            let preview = SecretRedactor.redact(String(data: errData, encoding: .utf8) ?? "", extraSecrets: [config.secret])
            switch code {
            case 401, 403: throw ModelFailure(description: "Check the API key and model access.")
            case 429: throw ModelFailure(description: "Rate or usage limit reached. Check the provider account.")
            default: throw ModelFailure(description: "Model request failed (HTTP \(code)). \(preview.isEmpty ? "Check model, image and JSON support." : preview)")
            }
        }

        let contentType = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        // If a local/custom server ignored `stream: true` and returned standard JSON, parse cleanly.
        if contentType.contains("application/json") && !contentType.contains("event-stream") {
            var data = Data()
            for try await b in bytes {
                try Task.checkCancellation()
                data.append(b)
                if data.count > 2_000_000 { break }
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AgentError.invalid
            }
            let batch = try config.parseBatch(obj, actions: actions)
            var count = 0
            for (idx, step) in batch.steps.enumerated() {
                count += 1
                let keepGoing = try await onStep(step, idx)
                if !keepGoing { break }
            }
            return (batch.note, count)
        }

        var extractor = StreamingStepExtractor(allowedActions: actions, maxSteps: 4)
        var stepIndex = 0
        var haltedEarly = false

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty else { continue }
            let (delta, done, failed) = extractSSEDelta(backend: config.backend, jsonLine: payload)
            if let failed {
                throw ModelFailure(description: SecretRedactor.redact(failed, extraSecrets: [config.secret]))
            }
            if let delta, !delta.isEmpty {
                let ready = try extractor.feed(delta)
                for step in ready {
                    let keepGoing = try await onStep(step, stepIndex)
                    stepIndex += 1
                    if !keepGoing {
                        haltedEarly = true
                        break
                    }
                }
            }
            if haltedEarly || done {
                break
            }
        }

        if !haltedEarly && stepIndex == 0 {
            let fallbackSteps = try extractor.finishFallback(actions: actions)
            for step in fallbackSteps {
                let keepGoing = try await onStep(step, stepIndex)
                stepIndex += 1
                if !keepGoing { break }
            }
        }

        return (extractor.extractNote(), stepIndex)
    }

    /// Stream steps live from Antigravity ACP (`agy acp`) text chunks with inline vision and immediate early cancel.
    @MainActor
    static func streamAntigravity(
        model: String,
        system: String,
        context: String,
        actions: [String],
        image: CGImage?,
        thinkingLevel: ThinkingLevel = .off,
        onStep: @escaping @MainActor (Decision, Int) async throws -> Bool
    ) async throws -> (note: String, emitted: Int) {
        let (stream, cancelStream) = try HarnessRuntime.shared.startAntigravityStream(
            model: model,
            system: system,
            context: context,
            actions: actions,
            image: image,
            thinkingLevel: thinkingLevel
        )
        var extractor = StreamingStepExtractor(allowedActions: actions, maxSteps: 4)
        var stepIndex = 0
        var haltedEarly = false

        do {
            for try await delta in stream {
                try Task.checkCancellation()
                let ready = try extractor.feed(delta)
                for step in ready {
                    let keepGoing = try await onStep(step, stepIndex)
                    stepIndex += 1
                    if !keepGoing {
                        haltedEarly = true
                        break
                    }
                }
                if haltedEarly {
                    cancelStream()
                    break
                }
            }
        } catch {
            cancelStream()
            throw error
        }

        if !haltedEarly && stepIndex == 0 {
            let fallbackSteps = try extractor.finishFallback(actions: actions)
            for step in fallbackSteps {
                let keepGoing = try await onStep(step, stepIndex)
                stepIndex += 1
                if !keepGoing { break }
            }
        }

        return (extractor.extractNote(), stepIndex)
    }

    /// Stream steps live from Claude Code (`stream-json` + `--include-partial-messages`), with clean fallback when only `result` is emitted.
    @MainActor
    static func streamClaude(
        model: String,
        system: String,
        context: String,
        actions: [String],
        image: CGImage?,
        thinkingLevel: ThinkingLevel = .off,
        onStep: @escaping @MainActor (Decision, Int) async throws -> Bool
    ) async throws -> (note: String, emitted: Int) {
        let (stream, cancelStream) = try HarnessRuntime.shared.startClaudeStream(
            model: model,
            system: system,
            context: context,
            actions: actions,
            image: image,
            thinkingLevel: thinkingLevel
        )
        var extractor = StreamingStepExtractor(allowedActions: actions, maxSteps: 4)
        var stepIndex = 0
        var haltedEarly = false

        do {
            for try await delta in stream {
                try Task.checkCancellation()
                let ready = try extractor.feed(delta)
                for step in ready {
                    let keepGoing = try await onStep(step, stepIndex)
                    stepIndex += 1
                    if !keepGoing {
                        haltedEarly = true
                        break
                    }
                }
                if haltedEarly {
                    cancelStream()
                    break
                }
            }
        } catch {
            cancelStream()
            throw error
        }

        if !haltedEarly && stepIndex == 0 {
            let fallbackSteps = try extractor.finishFallback(actions: actions)
            for step in fallbackSteps {
                let keepGoing = try await onStep(step, stepIndex)
                stepIndex += 1
                if !keepGoing { break }
            }
        }

        return (extractor.extractNote(), stepIndex)
    }
}
