import Foundation

/// Classification of speech or text received while BlueSki is actively executing a task.
enum MidFlightIntent: Equatable, Sendable {
    /// Immediate abort ("stop", "cancel").
    case abort
    /// Pause the running task without losing progress.
    case pause
    /// Quick local status readout without interrupting execution.
    case status
    /// Mid-flight course correction injected directly into the active turn / next tick (no cold restart!).
    case steer(String)
    /// Non-disruptive read-only side question answered in-flight without abandoning the active goal.
    case sideQuestion(String)
    /// Explicit temporary detour ("wait, first open X") that pauses the active task and auto-resumes after finishing.
    case detour(String)
    /// Room filler / background noise — ignore completely.
    case ignore
}

/// Snapshot of a paused task kept on `TaskAgendaStack` for automatic post-detour resumption.
struct PausedTaskItem: Equatable, Sendable {
    let request: String
    let history: [String]
    let appBundleID: String?
    let appName: String
    let host: String
    let actionsCompleted: Int
    let pausedAt: TimeInterval
}

/// Bounded (max depth 2, 90 s TTL) detour/auto-resume stack so voice detours cleanly return to prior work
/// without ever resurrecting stale or destructive instructions.
struct TaskAgendaStack: Equatable, Sendable {
    static let maxDepth = 2
    static let ttlSeconds: TimeInterval = 90.0

    private(set) var items: [PausedTaskItem] = []

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    @discardableResult
    mutating func push(_ item: PausedTaskItem) -> Bool {
        // Never stash destructive goals onto the auto-resume stack.
        if SafetyGuard.isRiskyLabel(item.request, unleashed: false, profile: .balanced) {
            return false
        }
        items.append(item)
        if items.count > Self.maxDepth {
            items.removeFirst(items.count - Self.maxDepth)
        }
        return true
    }

    mutating func popFresh(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PausedTaskItem? {
        while let last = items.popLast() {
            if now - last.pausedAt <= Self.ttlSeconds {
                return last
            }
        }
        return nil
    }

    mutating func clear() {
        items.removeAll()
    }

    static func isDiscardPausedCommand(_ raw: String) -> Bool {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .lowercased()
        return [
            "discard paused task", "forget paused task", "drop paused task",
            "discard previous task", "forget previous task", "drop previous task",
            "cancel paused task", "clear paused tasks"
        ].contains(low)
    }

    static func extractDetourRequest(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        let prefixes = [
            "wait, first ", "wait first ", "wait a second, first ", "hold on, first ", "hold on first ",
            "before that, ", "before that ", "quick detour, ", "quick detour ", "detour, ", "detour ",
            "first, ", "first "
        ]
        for p in prefixes where low.hasPrefix(p) {
            let rest = String(trimmed.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.count >= 3 { return rest }
        }
        return nil
    }
}

/// One queued live steering directive bound to an active session `generation`.
struct SteeringDirective: Equatable, Sendable, Identifiable {
    enum Kind: String, Equatable, Sendable {
        case steer
        case sideQuestion
    }

    let id: UUID
    let generation: UUID
    let kind: Kind
    let text: String
    let createdAtUptime: TimeInterval

    init(
        id: UUID = UUID(),
        generation: UUID,
        kind: Kind,
        text: String,
        createdAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.id = id
        self.generation = generation
        self.kind = kind
        self.text = text
        self.createdAtUptime = createdAtUptime
    }
}

/// Zero-hardcoding classifier for live speech/text arriving while BlueSki is busy executing a task.
/// Routes abort/pause/status to immediate local handlers, drops ambient filler, and converts every
/// substantive correction or side-question into a live non-destructive steering directive.
enum LiveSteeringClassifier {
    static func classify(_ raw: String) -> MidFlightIntent {
        let cleaned = VoiceTurn.cleanTranscript(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return .ignore }

        let action = VoiceTurn.decide(cleaned, waiting: false)
        if action == .stop || action == .cancel {
            return .abort
        }
        if VoiceTurn.isPauseCommand(cleaned) {
            return .pause
        }
        if VoiceTurn.isStatusQuestion(cleaned) {
            return .status
        }
        if ReplyPolicy.isFiller(cleaned) {
            return .ignore
        }

        if let detourReq = TaskAgendaStack.extractDetourRequest(cleaned) {
            return .detour(detourReq)
        }

        // Unwrap explicit revision lead-ins ("actually ...", "no, ...", "instead ...") into clean text.
        let body = VoiceTurn.revision(cleaned) ?? cleaned
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .ignore
        }

        if VoiceTurn.isPausedReadOnlyQuestion(body) || (body.hasSuffix("?") && Planner.isPureQuestion(body)) {
            return .sideQuestion(body)
        }
        return .steer(body)
    }
}

/// Thread-safe Mid-Flight Live Steering Bus.
/// Allows live voice or text corrections to flow straight into an active `ContinuousLoopController`,
/// `CodexAppServer` (`turn/steer` + tool outcome injection), or `Agent` planner turn with zero cold restart.
final class LiveSteeringBus: @unchecked Sendable {
    static let shared = LiveSteeringBus()

    private let lock = NSLock()
    private var queue: [SteeringDirective] = []
    private var waiters: [UUID: CheckedContinuation<SteeringDirective?, Never>] = [:]
    private let maxBuffered = 12

    init() {}

    /// Enqueue a steering directive for `generation` and immediately wake any sleeping watcher (e.g. `watch_change`).
    @discardableResult
    func enqueue(generation: UUID, kind: SteeringDirective.Kind, text: String) -> SteeringDirective? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let directive = SteeringDirective(generation: generation, kind: kind, text: clean)
        let toWake: [CheckedContinuation<SteeringDirective?, Never>] = lock.withLock {
            // Drop stale directives from older generations automatically.
            queue.removeAll { $0.generation != generation }
            if queue.count >= maxBuffered {
                queue.removeFirst(queue.count - maxBuffered + 1)
            }
            queue.append(directive)
            let w = Array(waiters.values)
            waiters.removeAll()
            return w
        }
        for cont in toWake {
            cont.resume(returning: directive)
        }
        return directive
    }

    /// Peek whether unread live steering exists for `generation`.
    func hasPending(forGeneration generation: UUID) -> Bool {
        lock.withLock { queue.contains { $0.generation == generation } }
    }

    /// Drain all queued steering directives for `generation` in FIFO order.
    func drain(forGeneration generation: UUID) -> [SteeringDirective] {
        lock.withLock {
            let matched = queue.filter { $0.generation == generation }
            queue.removeAll { $0.generation == generation }
            return matched
        }
    }

    /// Clear all queued directives and wake any waiters with `nil` (called on stop/reset/new generation).
    func clear(generation: UUID? = nil) {
        let toWake: [CheckedContinuation<SteeringDirective?, Never>] = lock.withLock {
            if let generation {
                queue.removeAll { $0.generation == generation }
            } else {
                queue.removeAll()
            }
            let w = Array(waiters.values)
            waiters.removeAll()
            return w
        }
        for cont in toWake {
            cont.resume(returning: nil)
        }
    }

    /// Suspend until a live steering directive arrives for `generation` or the task is cancelled.
    func waitForNext(generation: UUID) async -> SteeringDirective? {
        if let existing = lock.withLock({ queue.first(where: { $0.generation == generation }) }) {
            return existing
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let immediate: SteeringDirective? = lock.withLock {
                    if let existing = queue.first(where: { $0.generation == generation }) {
                        return existing
                    }
                    if Task.isCancelled {
                        return nil
                    }
                    waiters[waiterID] = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else if Task.isCancelled {
                    let removed = lock.withLock { waiters.removeValue(forKey: waiterID) }
                    removed?.resume(returning: nil)
                }
            }
        } onCancel: {
            let removed = self.lock.withLock { self.waiters.removeValue(forKey: waiterID) }
            removed?.resume(returning: nil)
        }
    }

    /// Format drained directives into a concise prompt block for immediate in-flight course correction.
    static func formatForPrompt(_ directives: [SteeringDirective]) -> String? {
        guard !directives.isEmpty else { return nil }
        var lines: [String] = []
        for d in directives {
            switch d.kind {
            case .steer:
                lines.append("LIVE USER STEERING (apply immediately without restarting completed steps): \(d.text)")
            case .sideQuestion:
                lines.append("LIVE USER SIDE-QUESTION (briefly answer via `say` or reply without abandoning the task): \(d.text)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
