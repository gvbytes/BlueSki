import Foundation

// Continuous history compactor and token-growth forecaster.
// Forecasts context token growth and runs asynchronous background compaction so foreground
// continuous loops switch to a compacted history in <1 ms with zero blocking.

struct CompactionPolicy: Equatable, Sendable {
    let contextLimitTokens: Int
    let reserveTokens: Int
    let triggerThresholdTokens: Int
    let keepRecentTurns: Int
    let minNewTurnsBetweenRuns: Int
    let minSavedTokens: Int
    let cooldownTurns: Int
    let maxSummaryChars: Int

    init(
        contextLimitTokens: Int = 64_000,
        reserveTokens: Int = 8_000,
        triggerThresholdTokens: Int = 24_000,
        keepRecentTurns: Int = 4,
        minNewTurnsBetweenRuns: Int = 3,
        minSavedTokens: Int = 1_200,
        cooldownTurns: Int = 3,
        maxSummaryChars: Int = 6_000
    ) {
        self.contextLimitTokens = contextLimitTokens
        self.reserveTokens = reserveTokens
        self.triggerThresholdTokens = triggerThresholdTokens
        self.keepRecentTurns = keepRecentTurns
        self.minNewTurnsBetweenRuns = minNewTurnsBetweenRuns
        self.minSavedTokens = minSavedTokens
        self.cooldownTurns = cooldownTurns
        self.maxSummaryChars = maxSummaryChars
    }
}

struct CompactionRound: Equatable, Sendable {
    let step: Int
    let userSummary: String
    let assistantActions: String
    let feedbackSummary: String
    let estimatedTokens: Int
}

struct CompactionCandidate: Equatable, Sendable {
    let coveredThroughStep: Int
    let summaryText: String
    let estimatedSummaryTokens: Int
    let readySeconds: Double
}

/// Rolling growth-rate forecaster (short 10 s + long 60 s + p95 peak rate).
final class TokenGrowthForecast: @unchecked Sendable {
    private let policy: CompactionPolicy
    private var samples: [(t: Double, tokens: Int)] = []
    private var peakRates: [(t: Double, rate: Double)] = []
    private var cycleDurations: [Double] = []
    private var expectedCompactionSeconds: Double = 8.0
    private var lastStep = 0
    private var switchedAtStep = 0
    private(set) var currentPromptTokens = 0
    private(set) var currentTriggerTokens: Int
    private(set) var currentGrowthRate: Double = 0

    init(policy: CompactionPolicy = CompactionPolicy()) {
        self.policy = policy
        self.currentTriggerTokens = policy.triggerThresholdTokens
    }

    func reset(atStep step: Int = 0) {
        samples.removeAll()
        peakRates.removeAll()
        lastStep = step
        switchedAtStep = step
        currentPromptTokens = 0
        currentTriggerTokens = policy.triggerThresholdTokens
        currentGrowthRate = 0
    }

    func notePromoted(step: Int, readySeconds: Double) {
        cycleDurations.append(max(0.05, readySeconds))
        if cycleDurations.count > 32 { cycleDurations.removeFirst() }
        if cycleDurations.count >= 5 {
            let sorted = cycleDurations.sorted()
            let idx = min(sorted.count - 1, max(0, Int(ceil(0.95 * Double(sorted.count))) - 1))
            expectedCompactionSeconds = max(2.0, 1.25 * sorted[idx])
        }
        reset(atStep: step)
    }

    func isDue(step: Int, promptTokens: Int, nowSeconds: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard step > lastStep, promptTokens > 0 else { return false }
        lastStep = step
        currentPromptTokens = promptTokens
        currentGrowthRate = measureGrowth(now: nowSeconds, size: promptTokens)
        let projectedMargin = Int(ceil((currentGrowthRate + 200.0) * expectedCompactionSeconds))
        let safeTrigger = policy.contextLimitTokens - policy.reserveTokens - projectedMargin
        let floor = min(policy.triggerThresholdTokens, max(policy.minSavedTokens, policy.triggerThresholdTokens / 2))
        currentTriggerTokens = max(floor, min(policy.triggerThresholdTokens, safeTrigger))
        let cooling = switchedAtStep > 0 && (step - switchedAtStep) < policy.cooldownTurns
        let highPressure = promptTokens >= (policy.contextLimitTokens - policy.reserveTokens)
        return promptTokens >= currentTriggerTokens && (!cooling || highPressure)
    }

    func permits(candidateTokens: Int) -> Bool {
        guard candidateTokens > 0 else { return false }
        return (currentPromptTokens - candidateTokens) >= policy.minSavedTokens
    }

    private func measureGrowth(now: Double, size: Int) -> Double {
        guard let first = samples.first, let last = samples.last else {
            samples.append((now, size))
            return 0
        }
        func rate(over windowSec: Double) -> Double {
            let ref = samples.last(where: { $0.t <= now - windowSec }) ?? first
            let dt = now - ref.t
            return dt > 0 ? Double(max(0, size - ref.tokens)) / dt : 0
        }
        let shortRate = rate(over: 10.0)
        let longRate = rate(over: 60.0)
        if now - last.t >= 1.0 {
            if now - first.t >= 10.0 {
                peakRates.append((now, shortRate))
            }
            samples.append((now, size))
            if samples.count > 62 { samples.removeFirst() }
        }
        peakRates.removeAll { now - $0.t > 300.0 }
        let p95Peak: Double
        if peakRates.isEmpty {
            p95Peak = 0
        } else {
            let sorted = peakRates.map(\.rate).sorted()
            let idx = min(sorted.count - 1, max(0, Int(ceil(0.95 * Double(sorted.count))) - 1))
            p95Peak = sorted[idx]
        }
        return max(shortRate, max(longRate, p95Peak))
    }
}

/// Asynchronous background memory compactor for indefinite continuous sessions.
/// Never blocks the foreground turn; swaps a verified compacted history in <1 ms at a clean turn boundary.
final class ContinuousMemoryCompactor: @unchecked Sendable {
    typealias Summarizer = @Sendable (_ originalTask: String, _ priorSummary: String, _ rounds: [CompactionRound]) async -> String

    private let lock = NSLock()
    private let policy: CompactionPolicy
    private let forecast: TokenGrowthForecast
    private let summarizer: Summarizer?
    private var originalTask = ""
    private var rollingSummary = ""
    private var compactedThroughStep = 0
    private var lastTriggerStep = 0
    private var rounds: [CompactionRound] = []
    private var backgroundTask: Task<CompactionCandidate?, Never>?
    private var readyCandidate: CompactionCandidate?
    private(set) var compactionCount = 0

    init(policy: CompactionPolicy = CompactionPolicy(), summarizer: Summarizer? = nil) {
        self.policy = policy
        self.forecast = TokenGrowthForecast(policy: policy)
        self.summarizer = summarizer
    }

    func reset(originalTask: String) {
        lock.withLock {
            backgroundTask?.cancel()
            backgroundTask = nil
            readyCandidate = nil
            self.originalTask = originalTask
            rollingSummary = ""
            compactedThroughStep = 0
            lastTriggerStep = 0
            rounds.removeAll()
            compactionCount = 0
            forecast.reset(atStep: 0)
        }
    }

    /// Rough token estimator (~4 chars/token + ~800 tokens per attached screenshot).
    static func estimateTokens(for history: [ModelConfig.LoopMessage]) -> Int {
        history.reduce(0) { acc, msg in
            let textTokens = max(1, msg.text.utf8.count / 4)
            let imgTokens = msg.image != nil ? 850 : 0
            return acc + textTokens + imgTokens
        }
    }

    /// Record a completed round and kick off non-blocking background compaction if forecasted due.
    func recordRound(
        step: Int,
        userSummary: String,
        assistantActions: String,
        feedbackSummary: String,
        currentHistoryTokens: Int,
        feedbackPending: Bool,
        nowSeconds: Double = ProcessInfo.processInfo.systemUptime
    ) {
        let shouldStart: (task: String, prior: String, slice: [CompactionRound], throughStep: Int, startedAt: Double)? = lock.withLock {
            let roundTokens = max(16, (userSummary.utf8.count + assistantActions.utf8.count + feedbackSummary.utf8.count) / 4)
            rounds.append(CompactionRound(
                step: step,
                userSummary: String(userSummary.prefix(240)),
                assistantActions: String(assistantActions.prefix(320)),
                feedbackSummary: String(feedbackSummary.prefix(240)),
                estimatedTokens: roundTokens
            ))

            let due = forecast.isDue(step: step, promptTokens: currentHistoryTokens, nowSeconds: nowSeconds)
            guard backgroundTask == nil, readyCandidate == nil else { return nil }
            guard due, !feedbackPending,
                  rounds.count > policy.keepRecentTurns,
                  (step - lastTriggerStep) >= policy.minNewTurnsBetweenRuns else {
                return nil
            }
            let cut = rounds.count - policy.keepRecentTurns
            let older = Array(rounds.prefix(cut))
            guard let lastOlder = older.last, lastOlder.step > compactedThroughStep else { return nil }
            lastTriggerStep = step
            return (originalTask, rollingSummary, older, lastOlder.step, nowSeconds)
        }

        guard let job = shouldStart else { return }
        let maxChars = policy.maxSummaryChars
        let customSummarizer = summarizer
        let task = Task.detached(priority: .utility) { [weak self] () -> CompactionCandidate? in
            guard !Task.isCancelled else { return nil }
            let text: String
            if let customSummarizer {
                let raw = await customSummarizer(job.task, job.prior, job.slice)
                text = String(raw.prefix(maxChars))
            } else {
                text = Self.deterministicSummary(
                    originalTask: job.task,
                    priorSummary: job.prior,
                    rounds: job.slice,
                    maxChars: maxChars
                )
            }
            guard !Task.isCancelled, !text.isEmpty else { return nil }
            let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - job.startedAt)
            let cand = CompactionCandidate(
                coveredThroughStep: job.throughStep,
                summaryText: text,
                estimatedSummaryTokens: max(32, text.utf8.count / 4),
                readySeconds: elapsed
            )
            self?.storeReadyCandidate(cand)
            return cand
        }
        lock.withLock {
            backgroundTask = task
        }
    }

    private func storeReadyCandidate(_ cand: CompactionCandidate) {
        lock.withLock {
            readyCandidate = cand
            backgroundTask = nil
        }
    }

    /// Non-blocking foreground swap (<1 ms): if a verified background compaction finished,
    /// replaces older turns in `history` with a single compact summary message + recent tail.
    @discardableResult
    func swapIfReady(
        history: inout [ModelConfig.LoopMessage],
        currentStep: Int,
        feedbackPending: Bool,
        keepImages: Int = 2
    ) -> Bool {
        guard !feedbackPending else { return false }
        let candidate: CompactionCandidate? = lock.withLock {
            guard let cand = readyCandidate else { return nil }
            readyCandidate = nil
            return cand
        }
        guard let candidate else { return false }

        let beforeTokens = Self.estimateTokens(for: history)
        let keepMsgs = max(2, policy.keepRecentTurns * 2)
        let tail = Array(history.suffix(keepMsgs))
        var compacted: [ModelConfig.LoopMessage] = [
            ModelConfig.LoopMessage(
                role: "user",
                text: "Historical records only (compacted through step \(candidate.coveredThroughStep)). Do not repeat completed actions.\n\(candidate.summaryText)",
                image: nil
            )
        ]
        compacted.append(contentsOf: tail)

        // Strip older images beyond keepImages in the tail.
        var keptImages = 0
        for idx in compacted.indices.reversed() where compacted[idx].image != nil {
            if keptImages < keepImages {
                keptImages += 1
            } else {
                let m = compacted[idx]
                compacted[idx] = ModelConfig.LoopMessage(role: m.role, text: m.text, image: nil)
            }
        }

        let afterTokens = Self.estimateTokens(for: compacted)
        guard afterTokens < beforeTokens, (beforeTokens - afterTokens) >= max(200, policy.minSavedTokens / 4) else {
            return false
        }

        history = compacted
        lock.withLock {
            rollingSummary = candidate.summaryText
            compactedThroughStep = candidate.coveredThroughStep
            rounds.removeAll { $0.step <= candidate.coveredThroughStep }
            compactionCount += 1
            forecast.notePromoted(step: currentStep, readySeconds: candidate.readySeconds)
        }
        return true
    }

    static func deterministicSummary(
        originalTask: String,
        priorSummary: String,
        rounds: [CompactionRound],
        maxChars: Int
    ) -> String {
        var lines: [String] = []
        if !originalTask.isEmpty {
            lines.append("Goal: \(originalTask.prefix(240))")
        }
        if !priorSummary.isEmpty {
            let trimmedPrior = priorSummary.split(separator: "\n").suffix(10).joined(separator: "\n")
            lines.append(trimmedPrior)
        }
        for r in rounds {
            let acts = r.assistantActions.replacingOccurrences(of: "\n", with: "; ")
            let fb = r.feedbackSummary.replacingOccurrences(of: "\n", with: "; ")
            lines.append("step \(r.step): acts=[\(acts.prefix(140))] result=[\(fb.prefix(120))]")
        }
        let joined = lines.joined(separator: "\n")
        if joined.count <= maxChars { return joined }
        return String(joined.suffix(maxChars))
    }

    /// Build a compact `[SESSION MEMORY HANDOFF]` block asynchronously before an ACP context rollover
    /// (turn 7 of 10) so Turn 11 starts on a fresh standby session at Turn-1 speed with zero memory loss.
    static func buildSessionHandoffSummary(
        originalTask: String,
        priorHandoff: String,
        recentActions: [String],
        totalRounds: Int,
        maxChars: Int = 1_400
    ) async -> String {
        var lines: [String] = []
        lines.append("[SESSION MEMORY HANDOFF — fresh context window after \(totalRounds) turns]")
        lines.append("Original goal: \(originalTask.prefix(240))")
        if !priorHandoff.isEmpty {
            let trimmedPrior = priorHandoff
                .replacingOccurrences(of: "[SESSION MEMORY HANDOFF", with: "Earlier window")
                .prefix(420)
            lines.append("Prior summary: \(trimmedPrior)")
        }
        let recent = recentActions.suffix(12)
        if !recent.isEmpty {
            lines.append("Completed actions (do NOT repeat these):")
            for (idx, act) in recent.enumerated() {
                lines.append("\(idx + 1). \(act.prefix(110))")
            }
        }
        lines.append("Continue seamlessly from the live desktop state.")
        let out = lines.joined(separator: "\n")
        return out.count > maxChars ? String(out.prefix(maxChars)) : out
    }
}
