import Foundation

/// Configurable fast zero-thinking Motor Cortex (Eyes & Hands) paired with BlueSki's deep Reasoning Cortex
/// (Antigravity / Codex / Claude Code). Keeps visual clicking at ~300–500 ms with zero thinking tokens
/// while preserving frontier intelligence for complex reasoning, coding, and synthesis.
enum MotorCortexMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case geminiFlash = "Gemini Flash"
    case openAIMini = "GPT-4.1 Mini"
    case localVLM = "Local VLM"
    case off = "Single Brain"

    var id: String { rawValue }

    static let modeKey = "dualCortexMode"
    static let localPortKey = "dualCortexLocalPort"
    static let localModelKey = "dualCortexLocalModel"
    static let defaultLocalPort = "11434"
    static let defaultLocalModel = "qwen2.5vl:7b"

    static var selected: MotorCortexMode {
        get {
            MotorCortexMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: modeKey)
        }
    }

    static var localPort: String {
        get {
            let p = (UserDefaults.standard.string(forKey: localPortKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return p.isEmpty ? defaultLocalPort : p
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: localPortKey)
        }
    }

    static var localModel: String {
        get {
            let m = (UserDefaults.standard.string(forKey: localModelKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return m.isEmpty ? defaultLocalModel : m
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: localModelKey)
        }
    }
}

/// Task complexity classification for Dual-Cortex dispatch (zero hardcoded apps or websites).
enum CortexLane: Equatable, Sendable {
    /// Fast visual-motor GUI task (clicking, focusing, form entry, toggling, scrolling, short navigation).
    case motorGUI
    /// Deep reasoning, coding, writing, summarization, analysis, or multi-source synthesis.
    case deepReasoning
}

struct DualCortexDecision {
    let lane: CortexLane
    let activeConfig: ModelConfig
    let usingMotorOverride: Bool
    let summary: String
}

/// Routes visual GUI actions to a zero-thinking Motor Cortex (~300–500 ms) when available while keeping
/// Antigravity / Codex / Claude Code as the Deep Reasoning Cortex — with instant escalation handoff.
enum DualCortexRouter {
    private static let reasoningMarkers: [String] = [
        "summarize", "summarise", "explain", "compare", "analyze", "analyse", "review",
        "debug", "refactor", "implement", "write a", "draft a", "compose", "generate",
        "plan ", "research", "translate", "audit", "evaluate", "why ", "how does",
        "how do i", "what is", "what are", "what's ", "tell me about", "list all",
        "find all", "every ", "all my ", "commits", "pull request", "meetings",
        "report", "essay", "script", "function", "algorithm", "code "
    ]

    /// Classify whether a request is a fast visual-motor GUI action or requires deep frontier reasoning.
    static func classify(request: String) -> CortexLane {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .motorGUI }
        let low = trimmed.lowercased()
        if trimmed.contains("?") { return .deepReasoning }
        if Planner.isPureQuestion(low) || Command.isGenerativeWrite(low) { return .deepReasoning }
        if reasoningMarkers.contains(where: { low.contains($0) }) { return .deepReasoning }
        let words = low.split(whereSeparator: \.isWhitespace)
        if words.count > 18 { return .deepReasoning }
        return .motorGUI
    }

    /// Resolve a ready zero-thinking fast vision `ModelConfig` for the Motor Cortex, or `nil` if none configured.
    /// Reuses existing macOS Keychain API keys cleanly (zero duplicate secrets).
    static func resolveMotorConfig(
        primary: ModelConfig,
        mode: MotorCortexMode = MotorCortexMode.selected,
        keyLookup: (Backend) -> String? = { KeychainStore.load(account: $0.rawValue) },
        localPort: String = MotorCortexMode.localPort,
        localModel: String = MotorCortexMode.localModel
    ) -> ModelConfig? {
        guard mode != .off else { return nil }
        // Only split when the primary brain is a slower thinking subscription CLI (Antigravity / Codex / Claude Code).
        guard primary.backend.isSubscriptionCLI else { return nil }

        func geminiMotor() -> ModelConfig? {
            guard let key = keyLookup(.gemini)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
            // Non-thinking Gemini 2.5 Flash SSE (thinkingBudget=0 via StreamPlanner!) — ~350 ms TTFT.
            return ModelConfig(
                backend: .gemini,
                model: "gemini-2.5-flash",
                secret: key,
                port: primary.port,
                fastTier: true,
                geminiLive: false,
                customPreferences: primary.customPreferences,
                speechLocale: primary.speechLocale
            )
        }

        func openAIMotor() -> ModelConfig? {
            guard let key = keyLookup(.openAI)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
            return ModelConfig(
                backend: .openAI,
                model: "gpt-4.1-mini",
                secret: key,
                port: primary.port,
                fastTier: true,
                geminiLive: false,
                customPreferences: primary.customPreferences,
                speechLocale: primary.speechLocale
            )
        }

        func openRouterMotor() -> ModelConfig? {
            guard let key = keyLookup(.openRouter)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
            return ModelConfig(
                backend: .openRouter,
                model: "google/gemini-2.5-flash",
                secret: key,
                port: primary.port,
                fastTier: true,
                geminiLive: false,
                customPreferences: primary.customPreferences,
                speechLocale: primary.speechLocale
            )
        }

        func localVLMMotor() -> ModelConfig? {
            guard let p = UInt16(localPort), p > 0, !localModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return ModelConfig(
                backend: .local,
                model: localModel.trimmingCharacters(in: .whitespacesAndNewlines),
                secret: "",
                port: String(p),
                fastTier: true,
                geminiLive: false,
                customPreferences: primary.customPreferences,
                speechLocale: primary.speechLocale
            )
        }

        switch mode {
        case .off:
            return nil
        case .geminiFlash:
            return geminiMotor()
        case .openAIMini:
            return openAIMotor()
        case .localVLM:
            return localVLMMotor()
        case .auto:
            // Auto prefers fastest zero-thinking cloud key already in Keychain (zero extra config).
            return geminiMotor() ?? openAIMotor() ?? openRouterMotor()
        }
    }

    /// Pick which cortex executes this request right now.
    static func route(
        request: String,
        primary: ModelConfig,
        mode: MotorCortexMode = MotorCortexMode.selected,
        keyLookup: (Backend) -> String? = { KeychainStore.load(account: $0.rawValue) },
        localPort: String = MotorCortexMode.localPort,
        localModel: String = MotorCortexMode.localModel
    ) -> DualCortexDecision {
        let lane = classify(request: request)
        if lane == .motorGUI,
           let motor = resolveMotorConfig(
               primary: primary,
               mode: mode,
               keyLookup: keyLookup,
               localPort: localPort,
               localModel: localModel
           ) {
            return DualCortexDecision(
                lane: .motorGUI,
                activeConfig: motor,
                usingMotorOverride: true,
                summary: "Motor Cortex (\(motor.backend.rawValue) · \(motor.effectiveModel))"
            )
        }
        return DualCortexDecision(
            lane: lane,
            activeConfig: primary,
            usingMotorOverride: false,
            summary: "Reasoning Cortex (\(primary.backend.rawValue))"
        )
    }

    static func statusSummary(
        primary: ModelConfig,
        mode: MotorCortexMode = MotorCortexMode.selected,
        keyLookup: (Backend) -> String? = { KeychainStore.load(account: $0.rawValue) },
        localPort: String = MotorCortexMode.localPort,
        localModel: String = MotorCortexMode.localModel
    ) -> (ready: Bool, detail: String) {
        if mode == .off {
            return (true, "Single-brain mode · Plan-Once Semantic Engine & OSActionGraph still active.")
        }
        if !primary.backend.isSubscriptionCLI {
            return (true, "\(primary.backend.rawValue) already runs direct zero-thinking streaming + Plan-Once.")
        }
        if let motor = resolveMotorConfig(primary: primary, mode: mode, keyLookup: keyLookup, localPort: localPort, localModel: localModel) {
            return (true, "Active: \(motor.backend.rawValue) (\(motor.effectiveModel)) handles fast GUI clicks; \(primary.backend.rawValue) handles deep reasoning.")
        }
        switch mode {
        case .auto:
            return (true, "Plan-Once Semantic Engine + OSActionGraph active ($0). Save a Gemini/OpenAI key or pick Local VLM for <400 ms visual clicks.")
        case .geminiFlash:
            return (false, "Save a Gemini API key under Direct APIs once to enable 0-think Gemini Flash hands.")
        case .openAIMini:
            return (false, "Save an OpenAI API key under Direct APIs once to enable GPT-4.1 Mini hands.")
        case .localVLM:
            return (false, "Enter your local MLX / Ollama VLM port & model (e.g. :11434 · qwen2.5vl:7b).")
        case .off:
            return (true, "Single-brain mode.")
        }
    }
}
