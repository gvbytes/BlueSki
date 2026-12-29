import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// User-configurable thinking budget strategy across all BlueSki AI brains.
/// Default `.adaptive` uses a zero-hardcoding Metacognitive Engine:
/// 1) Optional on-device Apple Intelligence neural complexity gate (~100 ms, $0, strict 220 ms timeout).
/// 2) Speculative 0-Think-First execution with 1-token model self-escalation (`think_deep <reason>`).
/// 3) Runtime friction auto-escalation (stalled progress / LoopBreaker cycles / repeated failures) + automatic cooldown back to 0-Think.
enum ThinkingMode: String, CaseIterable, Identifiable, Sendable {
    case adaptive = "Auto (Metacognitive)"
    case never = "Always 0-Think"
    case deep = "Always Deep"

    var id: String { rawValue }

    static let defaultsKey = "adaptiveThinkingMode"
    private static let overrideLock = NSLock()
    private static var _processOverride: ThinkingMode? = nil
    static var processOverride: ThinkingMode? {
        get { overrideLock.withLock { _processOverride } }
        set { overrideLock.withLock { _processOverride = newValue } }
    }

    static var selected: ThinkingMode {
        get {
            if let override = processOverride { return override }
            return ThinkingMode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .adaptive
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// Resolved per-turn thinking level passed down to every provider wire payload & CLI harness.
enum ThinkingLevel: String, Equatable, Sendable {
    /// Zero thinking tokens (or the lowest effort floor supported by a subscription CLI) for max speed.
    case off
    /// Full deep reasoning unlocked on demand when cognitive complexity or runtime friction requires it.
    case deep
}

/// Explains why the metacognitive engine selected the current thinking level (shown live in HUD/diagnostics).
enum ThinkingTrigger: String, Equatable, Sendable {
    case speculativeFast = "speculative 0-think"
    case neuralGate = "on-device neural gate"
    case selfEscalated = "model self-escalated"
    case frictionEscalated = "runtime friction"
    case userForcedFast = "user Always 0-Think"
    case userForcedDeep = "user Always Deep"
}

/// Result of resolving an initial or updated thinking decision.
struct ThinkingDecision: Equatable, Sendable {
    let level: ThinkingLevel
    let trigger: ThinkingTrigger
    let reason: String
}

/// Zero-hardcoding per-session Metacognitive Thinking state machine (System 1 <-> System 2).
/// Starts fast (`0-THINK`) unless the on-device neural gate predicts high cognitive load;
/// automatically wakes up `DEEP` on model self-escalation (`think_deep`) or runtime friction
/// (zero visual progress streak, LoopBreaker cycles, consecutive failures), and automatically
/// cools back down to `0-THINK` once clean visual progress resumes.
struct MetacognitiveThinkingState: Equatable, Sendable {
    let mode: ThinkingMode
    private(set) var level: ThinkingLevel
    private(set) var trigger: ThinkingTrigger
    private(set) var reason: String
    private(set) var noProgressStreak: Int = 0
    private(set) var failureStreak: Int = 0
    private(set) var cleanProgressStreak: Int = 0
    private(set) var escalationCount: Int = 0

    /// Number of consecutive stalled/failed ticks before System 2 (`DEEP`) wakes up automatically.
    static let frictionThreshold = 2
    /// Number of consecutive clean progress ticks before friction/self-escalated `DEEP` cools back to `0-THINK`.
    static let cooldownProgressThreshold = 2

    init(mode: ThinkingMode = ThinkingMode.selected, initial: ThinkingDecision? = nil) {
        self.mode = mode
        if let initial {
            self.level = initial.level
            self.trigger = initial.trigger
            self.reason = initial.reason
        } else {
            switch mode {
            case .never:
                self.level = .off
                self.trigger = .userForcedFast
                self.reason = "Always 0-Think"
            case .deep:
                self.level = .deep
                self.trigger = .userForcedDeep
                self.reason = "Always Deep"
            case .adaptive:
                self.level = .off
                self.trigger = .speculativeFast
                self.reason = "speculative 0-think"
            }
        }
    }

    /// Triggered when the 0-think model itself emits `think_deep <reason>` on token 1.
    /// Returns `true` if the level transitioned from `.off` to `.deep`.
    @discardableResult
    mutating func recordModelSelfEscalation(reason: String) -> Bool {
        guard mode == .adaptive else { return false }
        let wasOff = (level == .off)
        level = .deep
        trigger = .selfEscalated
        let clean = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = clean.isEmpty ? "model requested deep reasoning" : String(clean.prefix(80))
        cleanProgressStreak = 0
        if wasOff { escalationCount += 1 }
        return wasOff
    }

    /// Triggered immediately when `LoopBreaker` detects a repeating cycle or blocked failed action.
    @discardableResult
    mutating func recordLoopFriction(detail: String) -> Bool {
        guard mode == .adaptive else { return false }
        let wasOff = (level == .off)
        level = .deep
        trigger = .frictionEscalated
        let clean = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = clean.isEmpty ? "loop cycle detected" : String(clean.prefix(80))
        cleanProgressStreak = 0
        if wasOff { escalationCount += 1 }
        return wasOff
    }

    /// Record real execution telemetry after each tick:
    /// - `progressed`: whether the screen/state visibly advanced.
    /// - `failed`: whether an action dispatch or parse error occurred.
    /// Escalates `.off -> .deep` on sustained friction, and cools `.deep -> .off` once progress stabilizes.
    mutating func recordTickTelemetry(progressed: Bool, failed: Bool) {
        guard mode == .adaptive else { return }

        if progressed && !failed {
            noProgressStreak = 0
            failureStreak = 0
            cleanProgressStreak += 1
            // Cool down back to 0-THINK automatically once the hard hurdle is past
            // (keep DEEP locked only if the initial on-device neural gate classified the entire goal as deep).
            if level == .deep && trigger != .neuralGate && cleanProgressStreak >= Self.cooldownProgressThreshold {
                level = .off
                trigger = .speculativeFast
                reason = "cooled back to 0-think after progress"
                cleanProgressStreak = 0
            }
            return
        }

        cleanProgressStreak = 0
        if failed { failureStreak += 1 }
        if !progressed { noProgressStreak += 1 }

        if level == .off && (noProgressStreak >= Self.frictionThreshold || failureStreak >= Self.frictionThreshold) {
            level = .deep
            trigger = .frictionEscalated
            reason = failureStreak >= Self.frictionThreshold
                ? "consecutive action failures (\(failureStreak))"
                : "no visible progress (\(noProgressStreak) ticks)"
            escalationCount += 1
        }
    }
}

/// Zero-hardcoding Metacognitive Adaptive Thinking Policy across all 7 BlueSki AI backends.
/// Contains ZERO hardcoded keyword dictionaries, ZERO hardcoded app lists, and ZERO hardcoded domains.
enum ThinkingPolicy {
    /// Hard latency ceiling for the on-device Apple Intelligence complexity gate so fast commands never stall.
    static let neuralGateTimeoutMs: UInt64 = 220

    /// Synchronous baseline decision (always zero-hardcoding: speculative `.off` in `.adaptive` mode,
    /// unless overridden by `.never` or `.deep`).
    static func initialBaseline(mode: ThinkingMode = ThinkingMode.selected) -> ThinkingDecision {
        switch mode {
        case .never:
            return ThinkingDecision(level: .off, trigger: .userForcedFast, reason: "Always 0-Think")
        case .deep:
            return ThinkingDecision(level: .deep, trigger: .userForcedDeep, reason: "Always Deep")
        case .adaptive:
            return ThinkingDecision(level: .off, trigger: .speculativeFast, reason: "speculative 0-think")
        }
    }

    /// Resolve initial thinking level asynchronously using the on-device neural complexity estimator
    /// (Apple Foundation Models on macOS 26+, bounded to 220 ms, $0, fully local).
    /// If unavailable or slower than the 220 ms latency budget, falls through immediately to speculative `0-THINK`
    /// where `think_deep` self-escalation and runtime friction escalation take over seamlessly.
    static func resolveInitial(
        request: String,
        mode: ThinkingMode = ThinkingMode.selected,
        timeoutMs: UInt64 = neuralGateTimeoutMs,
        neuralEstimator: (@Sendable (String) async -> ThinkingLevel?)? = nil
    ) async -> ThinkingDecision {
        let base = initialBaseline(mode: mode)
        guard mode == .adaptive else { return base }
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }

        let estimator: @Sendable (String) async -> ThinkingLevel? = neuralEstimator ?? { prompt in
            await Self.estimateWithOnDeviceModel(request: prompt)
        }

        let predicted: ThinkingLevel? = await withTaskGroup(of: ThinkingLevel?.self) { group in
            group.addTask {
                await estimator(trimmed)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutMs * 1_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        if predicted == .deep {
            return ThinkingDecision(level: .deep, trigger: .neuralGate, reason: "on-device neural complexity gate")
        }
        return base
    }

    /// On-device neural cognitive-load gate via Apple FoundationModels (`SystemLanguageModel.default`).
    /// Zero hardcoded word lists — the local neural model judges cognitive complexity directly from meaning.
    private static func estimateWithOnDeviceModel(request: String) async -> ThinkingLevel? {
        if ProcessInfo.processInfo.environment["BLUESKI_HEADLESS_TEST"] == "1"
            || ProcessInfo.processInfo.environment["CI"] != nil {
            return nil
        }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard model.isAvailable else { return nil }
            let instructions = """
            Classify the cognitive complexity of a desktop user request as `fast` or `deep`.
            Choose `fast` for direct UI control, opening/navigating/clicking/typing, media, routine browsing, gameplay moves, or quick lookups that do not need multi-step analytical deliberation.
            Choose `deep` ONLY when the request requires sustained analytical reasoning, engineering, debugging, software/systems investigation, reverse engineering, formal math/logic, or multi-part synthesis.
            """
            do {
                let session = LanguageModelSession(model: model, instructions: instructions)
                let schema = GenerationSchema(
                    type: String.self,
                    properties: [
                        .init(
                            name: "effort",
                            description: "fast for immediate zero-thinking execution, deep for heavy analytical reasoning",
                            type: String.self,
                            guides: [.anyOf(["fast", "deep"])]
                        )
                    ]
                )
                let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 12)
                let result = try await session.respond(
                    to: String(request.prefix(400)),
                    schema: schema,
                    options: options
                ).content
                let label = (try? result.value(String.self, forProperty: "effort"))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if label == "deep" { return .deep }
                if label == "fast" { return .off }
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Per-Backend Effort & Model Translation

    /// Map Antigravity effort-suffixed model slugs (`-low`, `-medium`, `-high`, `-xhigh`) dynamically
    /// between minimum-thinking (`-low`) and deep-thinking (`-high`) while preserving bare model slugs.
    static func antigravityModel(base: String, level: ThinkingLevel) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let lower = trimmed.lowercased()
        let suffixes = ["-xhigh", "-high", "-medium", "-low", "-none", "-max"]
        guard let matched = suffixes.first(where: { lower.hasSuffix($0) }) else {
            return trimmed
        }
        let stem = String(trimmed.dropLast(matched.count))
        guard !stem.isEmpty else { return trimmed }
        switch level {
        case .off:
            return stem + "-low"
        case .deep:
            return stem + "-high"
        }
    }

    /// CLI `--effort=` value for `agy` stream-json subprocess (`none` supports true 0-thinking on `agy`).
    static func agyEffortFlag(level: ThinkingLevel) -> String {
        level == .deep ? "high" : "none"
    }

    /// ACP `thought_level` config option value for `agy acp` (`low` is ACP's lowest supported option).
    static func agyACPThoughtLevel(level: ThinkingLevel) -> String {
        level == .deep ? "high" : "low"
    }

    /// ACP `mode` config option value for `agy acp`:
    /// use `"default"` on `.off` so Antigravity skips slow "Plan carefully" deliberation
    /// (BlueSki still cancels any tool permission prompt in `respondUnsupportedACPRequest`).
    static func agyACPMode(level: ThinkingLevel) -> String {
        level == .deep ? "plan" : "default"
    }

    /// CLI `--effort` value for `claude` (`low` is Claude Code's lowest supported effort level).
    static func claudeEffortFlag(level: ThinkingLevel) -> String {
        level == .deep ? "high" : "low"
    }

    /// Codex `turn/start` effort parameter: uses the server's advertised fastest effort (`none` -> `minimal` -> `low`)
    /// on `.off`, and `"high"` on `.deep`.
    static func codexEffort(fastestEffort: String, level: ThinkingLevel) -> String {
        if level == .deep { return "high" }
        let clean = fastestEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return clean.isEmpty ? "low" : clean
    }

    /// OpenAI Responses / WebSocket `reasoning.effort` value (`none` disables thinking tokens completely).
    static func openAIEffort(level: ThinkingLevel) -> String {
        level == .deep ? "high" : "none"
    }

    /// Concise prompt-level directive injected when `level == .off`.
    /// Instructs the brain to act immediately on token 1 with zero deliberation, while giving it
    /// a metacognitive `think_deep <reason>` self-escalation hatch when `allowSelfEscalation` is true.
    static func promptDirective(level: ThinkingLevel, allowSelfEscalation: Bool = false) -> String {
        switch level {
        case .off:
            if allowSelfEscalation {
                return "\nNO-THINK SPEED MODE: Act immediately on token 1 with zero deliberation or narration. ONLY if this step genuinely requires deep multi-step reasoning that cannot be solved accurately without thinking, emit `think_deep <short reason>` alone on line 1 to unlock Deep Thinking immediately."
            }
            return "\nNO-THINK SPEED MODE: Do not deliberate, analyze at length, or narrate steps. Emit the exact next action or tool call immediately on the very first token."
        case .deep:
            return ""
        }
    }

    /// Short HUD badge shown live in `LiveExecutionHUD` so the user sees when thinking is OFF vs unlocked.
    static func hudBadge(level: ThinkingLevel, trigger: ThinkingTrigger? = nil) -> String {
        guard level == .deep else { return "0-THINK" }
        switch trigger {
        case .neuralGate: return "DEEP · NEURAL"
        case .selfEscalated: return "DEEP · AUTO"
        case .frictionEscalated: return "DEEP · RETRY"
        default: return "DEEP"
        }
    }

    /// Resolve a stronger same-provider recovery model for 1-turn stuck-model escalation
    /// (returns `nil` if already running a flagship/local/on-device model).
    static func escalationModel(for backend: Backend, currentModel: String) -> String? {
        let m = currentModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !m.isEmpty else { return nil }
        switch backend {
        case .antigravity:
            if m.contains("helium") || m.contains("hydrogen-low") {
                return "gemini-4-neon-medium"
            }
            if m.contains("carbon-low") {
                return "gemini-4-carbon-high"
            }
            return nil
        case .openAI:
            if m.contains("mini") || m.contains("nano") {
                return "gpt-4.1"
            }
            return nil
        case .gemini:
            if m.contains("flash") && !m.contains("live") {
                return "gemini-2.5-pro"
            }
            return nil
        case .claudeCode:
            if m.contains("haiku") {
                return "sonnet"
            }
            return nil
        case .openRouter:
            if m.contains("flash") || m.contains("mini") {
                return "anthropic/claude-sonnet-4"
            }
            return nil
        default:
            return nil
        }
    }

    /// Honest per-backend status description shown in Settings -> Brain.
    static func capabilitySummary(for backend: Backend, mode: ThinkingMode) -> String {
        if mode == .deep {
            return "Always Deep: high reasoning enabled on every turn for \(backend.rawValue)."
        }
        let suffix = mode == .adaptive
            ? " Metacognitive auto-escalation (on-device neural gate + model think_deep + friction detector) with zero hardcoded keywords."
            : " Forced fast on every turn."
        switch backend {
        case .gemini:
            return "True 0-Think (thinkingBudget=0).\(suffix)"
        case .openAI:
            return "True 0-Think (reasoning.effort=none).\(suffix)"
        case .openRouter:
            return "True 0-Think (reasoning excluded).\(suffix)"
        case .local:
            return "True 0-Think (think:false for Qwen3/R1).\(suffix)"
        case .antigravity:
            return "Fast floor (ACP low/default mode; CLI --effort=none).\(suffix)"
        case .codexCLI:
            return "Fast floor (lowest server effort + no-deliberation).\(suffix)"
        case .claudeCode:
            return "Fast floor (--effort low + no-deliberation).\(suffix)"
        case .apple:
            return "On-device instant model (always zero-thinking)."
        }
    }
}

/// 1-turn stuck-model escalation tracker for long-session stability:
/// after 2 consecutive stalled/failed ticks, arms exactly ONE recovery turn on a stronger model
/// within the same provider family, then drops immediately back to the fast default model.
struct ModelEscalationTracker: Equatable, Sendable {
    static let stuckThreshold = 2
    let maxEscalationsPerGoal: Int
    private(set) var consecutiveStuck = 0
    private(set) var escalatedTurnsUsed = 0
    private(set) var escalateNextTurn = false

    init(maxEscalationsPerGoal: Int = 3) {
        self.maxEscalationsPerGoal = max(1, maxEscalationsPerGoal)
    }

    @discardableResult
    mutating func recordStuck(escalationModel: String?) -> Bool {
        consecutiveStuck += 1
        if let esc = escalationModel, !esc.isEmpty,
           consecutiveStuck >= Self.stuckThreshold,
           escalatedTurnsUsed < maxEscalationsPerGoal {
            escalateNextTurn = true
            return true
        }
        return false
    }

    mutating func recordProgress() {
        consecutiveStuck = 0
        escalateNextTurn = false
    }

    mutating func selectTurnModel(baseModel: String, escalationModel: String?) -> (model: String, escalated: Bool) {
        if escalateNextTurn,
           let esc = escalationModel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !esc.isEmpty,
           esc.caseInsensitiveCompare(baseModel.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
            escalateNextTurn = false
            consecutiveStuck = 0
            escalatedTurnsUsed += 1
            return (esc, true)
        }
        return (baseModel, false)
    }
}
