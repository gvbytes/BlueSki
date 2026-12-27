import Foundation

// Hands-free OpenMicWindow, API SpendingGuard, and speculative app prefetch.

/// Smart hands-free open-mic lifetime tracker:
/// stays open for a configurable window after real use (default 5 min), ignores side talk with other people,
/// and automatically drops to standby after 3 consecutive side-talk utterances past 60 s idle.
struct OpenMicWindow: Equatable, Sendable {
    static let choicesMinutes = [1, 2, 5, 10, 15, 30, 60]
    static let defaultMinutes = 5
    static let conversationSentences = 3
    static let conversationSeconds: TimeInterval = 60.0

    enum Ending: Equatable, Sendable {
        case silence
        case conversation
    }

    private struct Snapshot: Equatable, Sendable {
        let lastUse: TimeInterval
        let sideTalk: Int
    }

    private var lastUse: TimeInterval
    private var sideTalkCount = 0
    private var beforeLastUse: Snapshot?

    init(startedAt now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.lastUse = now
    }

    static func isSleepCommand(_ raw: String) -> Bool {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trim)
        return ["sleep", "go to sleep", "standby", "go on standby", "mute mic", "stop listening"].contains(low)
    }

    mutating func recordUse(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        beforeLastUse = Snapshot(lastUse: lastUse, sideTalk: sideTalkCount)
        lastUse = now
        sideTalkCount = 0
    }

    mutating func stillInUse(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastUse = max(lastUse, now)
    }

    mutating func recordSideTalk() {
        sideTalkCount += 1
    }

    mutating func revertLastUseAsSideTalk() {
        if let prev = beforeLastUse {
            lastUse = prev.lastUse
            sideTalkCount = prev.sideTalk
        }
        beforeLastUse = nil
        sideTalkCount += 1
    }

    func ending(at now: TimeInterval = ProcessInfo.processInfo.systemUptime, windowMinutes: Int = defaultMinutes) -> Ending? {
        let unused = now - lastUse
        if unused >= Double(max(1, windowMinutes)) * 60.0 {
            return .silence
        }
        if sideTalkCount >= Self.conversationSentences && unused >= Self.conversationSeconds {
            return .conversation
        }
        return nil
    }
}

/// Per-command and daily spending guard for paid cloud API keys.
/// Local models (Ollama/Apple) and CLI subscriptions (Codex/Claude Code/Antigravity) count as $0.
enum SpendingGuard {
    static let firstCommandCheckpointUSD = 0.25
    static let defaultDailyLimitUSD = 5.0
    static let dailyLimitDefaultsKey = "dailySpendingLimitUSD"

    enum Decision: Equatable, Sendable {
        case proceed
        case askToContinue(spentUSD: Double)
        case stopForDailyLimit(limitUSD: Double)
    }

    static func evaluate(
        commandSpendUSD: Double,
        nextCheckpointUSD: Double,
        todaySpendUSD: Double,
        dailyLimitUSD: Double
    ) -> Decision {
        if dailyLimitUSD > 0 && todaySpendUSD >= dailyLimitUSD {
            return .stopForDailyLimit(limitUSD: dailyLimitUSD)
        }
        if commandSpendUSD >= nextCheckpointUSD {
            return .askToContinue(spentUSD: commandSpendUSD)
        }
        return .proceed
    }

    static func nextCheckpoint(after checkpointUSD: Double, spentUSD: Double) -> Double {
        max(checkpointUSD, spentUSD, firstCommandCheckpointUSD) * 2.0
    }

    /// Rough per-turn cost estimate for paid API backends (subscription CLIs & local models = $0).
    static func estimateTurnUSD(backend: Backend, model: String, inputChars: Int, hasImage: Bool) -> Double {
        switch backend {
        case .apple, .local, .codexCLI, .claudeCode, .antigravity:
            return 0.0
        case .openAI, .gemini, .openRouter:
            let inputTokens = Double(max(200, inputChars / 4)) + (hasImage ? 850.0 : 0.0)
            let outputTokens = 160.0
            let low = model.lowercased()
            let (inPerM, outPerM): (Double, Double)
            if low.contains("flash") || low.contains("mini") || low.contains("nano") || low.contains("haiku") {
                (inPerM, outPerM) = (0.30, 1.20)
            } else if low.contains("pro") || low.contains("sonnet") || low.contains("gpt-5") || low.contains("gpt-6") {
                (inPerM, outPerM) = (3.00, 12.00)
            } else {
                (inPerM, outPerM) = (1.50, 6.00)
            }
            return (inputTokens / 1_000_000.0) * inPerM + (outputTokens / 1_000_000.0) * outPerM
        }
    }

    static func formatUSD(_ usd: Double) -> String {
        let v = max(0, usd)
        return String(format: "$%.2f", v)
    }
}

/// Thread-safe daily spend ledger persisted in UserDefaults (resets automatically each calendar day).
final class DailySpendTracker: @unchecked Sendable {
    static let shared = DailySpendTracker()

    private let lock = NSLock()
    private var dayKey: String = ""
    private var spentTodayUSD: Double = 0

    private static func todayKey() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    func dailyLimitUSD(defaults: UserDefaults = .standard) -> Double {
        let raw = defaults.double(forKey: SpendingGuard.dailyLimitDefaultsKey)
        return raw > 0 ? min(raw, 10_000) : SpendingGuard.defaultDailyLimitUSD
    }

    func todaySpend(defaults: UserDefaults = .standard) -> Double {
        let today = Self.todayKey()
        return lock.withLock {
            if dayKey != today {
                dayKey = today
                spentTodayUSD = defaults.string(forKey: "spendDayKey") == today ? defaults.double(forKey: "spendTodayUSD") : 0
            }
            return spentTodayUSD
        }
    }

    @discardableResult
    func addSpend(_ usd: Double, defaults: UserDefaults = .standard) -> Double {
        guard usd > 0, usd.isFinite else { return todaySpend(defaults: defaults) }
        let today = Self.todayKey()
        return lock.withLock {
            if dayKey != today {
                dayKey = today
                spentTodayUSD = defaults.string(forKey: "spendDayKey") == today ? defaults.double(forKey: "spendTodayUSD") : 0
            }
            spentTodayUSD += usd
            defaults.set(today, forKey: "spendDayKey")
            defaults.set(spentTodayUSD, forKey: "spendTodayUSD")
            return spentTodayUSD
        }
    }

    func resetForTesting() {
        lock.withLock {
            dayKey = Self.todayKey()
            spentTodayUSD = 0
        }
    }
}

/// "Starts before you finish" speculative mid-sentence app opener:
/// detects `"open <App> and ..."` / `"switch to <App> and ..."` once the user moves past the app name,
/// so the app is already open and in front before the user even finishes speaking.
enum EarlyAppPrefetch {
    private static let leads = ["open ", "launch ", "switch to ", "go to ", "bring up "]
    private static let boundaryWords: Set<String> = ["and", "then", "to", "in", "on", "for", "check", "show", "find", "write", "send", "search", "look"]

    /// Returns a verified installed app name only once a subsequent word confirms the app name is complete.
    static func detectAppToPrefetch(
        partialTranscript: String,
        installed: (String) -> Bool
    ) -> String? {
        let cleaned = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = cleaned.lowercased()
        for lead in leads where low.hasPrefix(lead) {
            let after = String(cleaned.dropFirst(lead.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let words = after.split(whereSeparator: \.isWhitespace).map(String.init)
            // Wait until at least one boundary word follows the app name so "Google" of "Google Chrome" isn't premature.
            guard words.count >= 2 else { return nil }
            for len in stride(from: min(3, words.count - 1), through: 1, by: -1) {
                let nextWord = words[len].lowercased().trimmingCharacters(in: .punctuationCharacters)
                guard boundaryWords.contains(nextWord) else { continue }
                let candidate = words[0..<len].joined(separator: " ")
                    .trimmingCharacters(in: .punctuationCharacters)
                if candidate.count >= 2, installed(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}
