import AppKit
import Foundation

/// One reversible mutation snapshot captured before/during execution for Time-Travel Undo.
enum CheckpointKind: Equatable, Sendable {
    case switchedApp(fromBundleID: String, fromAppName: String)
    case openedURL(url: String, bundleID: String?)
    case closedTab(bundleID: String?)
    case typedText(charCount: Int, bundleID: String?)
    case clipboardReplaced(previousString: String?)
    case fileCreated(path: String)
    case fileModified(path: String, previousData: Data)
    case undoableEdit(bundleID: String?, label: String)
}

/// Ordered execution checkpoint bound to an app, window, and action signature.
struct ExecutionCheckpoint: Equatable, Sendable, Identifiable {
    let id: UUID
    let taskID: UUID
    let stepIndex: Int
    let timestampUptime: TimeInterval
    let actionSignature: String
    let appBundleID: String
    let windowTitle: String
    let kind: CheckpointKind

    init(
        id: UUID = UUID(),
        taskID: UUID,
        stepIndex: Int,
        timestampUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        actionSignature: String,
        appBundleID: String,
        windowTitle: String,
        kind: CheckpointKind
    ) {
        self.id = id
        self.taskID = taskID
        self.stepIndex = stepIndex
        self.timestampUptime = timestampUptime
        self.actionSignature = actionSignature
        self.appBundleID = appBundleID
        self.windowTitle = windowTitle
        self.kind = kind
    }
}

/// Concrete reverse operation produced by `TimeTravelUndoManager` to rewind N steps cleanly.
enum RewindInstruction: Equatable, Sendable {
    case sendUndo(bundleID: String?)
    case closeTab(bundleID: String?, url: String)
    case reopenTab(bundleID: String?)
    case restoreClipboard(String?)
    case restoreFile(path: String, data: Data)
    case trashFile(path: String)
    case activateApp(bundleID: String)
}

/// Negative-memory entry recording an action the user explicitly rolled back so the brain avoids repeating it.
struct UndoneActionMemory: Equatable, Sendable {
    let appBundleID: String
    let actionSignature: String
    let windowTitle: String
    let undoneAtUptime: TimeInterval
}

/// Live Multi-Step Execution Replay & Time-Travel Undo Engine.
/// Captures reversible checkpoints (typed text, opened/closed tabs, clipboard swaps, file creations/edits,
/// app switches, undoable edits), executes counted N-step rollbacks ("undo the last 3 steps"), and feeds
/// rolled-back actions into short-term Negative Memory so the model learns what NOT to retry.
final class TimeTravelUndoManager: @unchecked Sendable {
    static let shared = TimeTravelUndoManager()

    static let maxCheckpoints = 50
    static let maxSingleFileBackupBytes = 5 * 1024 * 1024     // 5 MB per file
    static let maxTotalFileBackupBytes = 25 * 1024 * 1024     // 25 MB total RAM cap
    static let negativeMemoryTTLSeconds: TimeInterval = 300.0 // 5 min negative memory

    private let lock = NSLock()
    private var activeTaskID = UUID()
    private var stepCounter = 0
    private var checkpoints: [ExecutionCheckpoint] = []
    private var totalBackupBytes = 0
    private var avoidedActions: [UndoneActionMemory] = []

    init() {}

    var checkpointCount: Int {
        lock.withLock { checkpoints.count }
    }

    /// Start a new checkpoint task group (preserves previous task checkpoints up to `maxCheckpoints` for multi-step time travel).
    @discardableResult
    func beginTask(priorBundleID: String?, priorAppName: String?) -> UUID {
        lock.withLock {
            let tid = UUID()
            activeTaskID = tid
            stepCounter = 0
            if let bid = priorBundleID, !bid.isEmpty {
                appendLocked(ExecutionCheckpoint(
                    taskID: tid,
                    stepIndex: 0,
                    actionSignature: "switch_app \(priorAppName ?? bid)",
                    appBundleID: bid,
                    windowTitle: "",
                    kind: .switchedApp(fromBundleID: bid, fromAppName: priorAppName ?? "")
                ))
            }
            return tid
        }
    }

    /// Record a reversible checkpoint during execution.
    func record(
        actionSignature: String,
        appBundleID: String?,
        windowTitle: String = "",
        kind: CheckpointKind,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            // Enforce RAM budget on binary file snapshots.
            if case .fileModified(_, let data) = kind {
                guard data.count <= Self.maxSingleFileBackupBytes else { return }
                while totalBackupBytes + data.count > Self.maxTotalFileBackupBytes,
                      let oldestFileIdx = checkpoints.firstIndex(where: {
                          if case .fileModified = $0.kind { return true }
                          return false
                      }) {
                    if case .fileModified(_, let oldData) = checkpoints[oldestFileIdx].kind {
                        totalBackupBytes = max(0, totalBackupBytes - oldData.count)
                    }
                    checkpoints.remove(at: oldestFileIdx)
                }
                totalBackupBytes += data.count
            }
            stepCounter += 1
            appendLocked(ExecutionCheckpoint(
                taskID: activeTaskID,
                stepIndex: stepCounter,
                timestampUptime: now,
                actionSignature: String(actionSignature.prefix(120)),
                appBundleID: appBundleID ?? "",
                windowTitle: String(windowTitle.prefix(80)),
                kind: kind
            ))
        }
    }

    /// Snapshot an existing file into RAM BEFORE modifying it (safe up to 5 MB; silently skips huge binaries).
    func snapshotFileBeforeWrite(path: String, actionSignature: String, appBundleID: String? = nil) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? Int,
               size <= Self.maxSingleFileBackupBytes,
               let data = try? Data(contentsOf: url) {
                record(
                    actionSignature: actionSignature,
                    appBundleID: appBundleID,
                    kind: .fileModified(path: path, previousData: data)
                )
            }
        } else {
            record(
                actionSignature: actionSignature,
                appBundleID: appBundleID,
                kind: .fileCreated(path: path)
            )
        }
    }

    /// Parse counted multi-step time-travel undo requests:
    /// - `"undo the last 3 steps"` / `"rewind 2 actions"` / `"rollback 4"` -> `3`, `2`, `4`
    /// - `"undo last step"` / `"undo one step"` -> `1`
    /// - returns `nil` when not a counted multi-step undo phrase.
    static func parseCountedUndo(_ raw: String) -> Int? {
        let low = raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let prefixes = ["undo ", "rewind ", "rollback ", "roll back ", "revert "]
        guard prefixes.contains(where: { low.hasPrefix($0) }) else { return nil }

        let numberWords: [String: Int] = [
            "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
            "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10
        ]
        let tokens = low.split(whereSeparator: \.isWhitespace).map(String.init)
        let hasStepUnit = tokens.contains { ["step", "steps", "action", "actions", "move", "moves", "change", "changes"].contains($0) }
        guard hasStepUnit else { return nil }

        for tok in tokens {
            if let n = Int(tok), (1...20).contains(n) { return n }
            if let n = numberWords[tok] { return n }
        }
        if tokens.contains("last") || tokens.contains("previous") {
            return 1
        }
        return nil
    }

    /// Pop the last `steps` mutating checkpoints (or the entire latest mutating task when `steps == nil`),
    /// build reverse `RewindInstruction`s, and teach `avoidedActions` what the user just rolled back.
    func takeRewindPlan(
        steps: Int? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (instructions: [RewindInstruction], undone: [ExecutionCheckpoint], summary: String) {
        lock.withLock {
            guard !checkpoints.isEmpty else { return ([], [], "") }

            var popped: [ExecutionCheckpoint] = []
            if let count = steps, count > 0 {
                var mutatingPopped = 0
                while let last = checkpoints.popLast() {
                    if case .fileModified(_, let data) = last.kind {
                        totalBackupBytes = max(0, totalBackupBytes - data.count)
                    }
                    popped.append(last)
                    if !isPassiveSwitch(last.kind) {
                        mutatingPopped += 1
                        if mutatingPopped >= count { break }
                    }
                }
            } else {
                // Rewind the entire most recent task containing at least one mutating step.
                guard let latestMutating = checkpoints.last(where: { !isPassiveSwitch($0.kind) }) else {
                    return ([], [], "")
                }
                let targetTaskID = latestMutating.taskID
                while let last = checkpoints.last, last.taskID == targetTaskID {
                    let item = checkpoints.removeLast()
                    if case .fileModified(_, let data) = item.kind {
                        totalBackupBytes = max(0, totalBackupBytes - data.count)
                    }
                    popped.append(item)
                }
            }

            // Build reverse execution instructions + record negative memory.
            var instructions: [RewindInstruction] = []
            var restoreApp: String? = nil
            for cp in popped {
                switch cp.kind {
                case .switchedApp(let bid, _):
                    restoreApp = bid
                case .openedURL(let url, let bid):
                    instructions.append(.closeTab(bundleID: bid, url: url))
                case .closedTab(let bid):
                    instructions.append(.reopenTab(bundleID: bid))
                case .typedText(_, let bid):
                    instructions.append(.sendUndo(bundleID: bid))
                case .clipboardReplaced(let prev):
                    instructions.append(.restoreClipboard(prev))
                case .fileCreated(let path):
                    instructions.append(.trashFile(path: path))
                case .fileModified(let path, let data):
                    instructions.append(.restoreFile(path: path, data: data))
                case .undoableEdit(let bid, _):
                    instructions.append(.sendUndo(bundleID: bid))
                }
                if !isPassiveSwitch(cp.kind) && !cp.actionSignature.isEmpty {
                    avoidedActions.append(UndoneActionMemory(
                        appBundleID: cp.appBundleID,
                        actionSignature: cp.actionSignature,
                        windowTitle: cp.windowTitle,
                        undoneAtUptime: now
                    ))
                }
            }
            if let restoreApp {
                instructions.append(.activateApp(bundleID: restoreApp))
            }
            pruneAvoidedLocked(now: now)
            let summary = Self.summarize(popped)
            return (instructions, popped, summary)
        }
    }

    /// Return recent undone action signatures for `bundleID` so the model avoids immediately repeating mistakes.
    func avoidedPromptNote(
        forBundleID bundleID: String?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> String? {
        lock.withLock {
            pruneAvoidedLocked(now: now)
            let matching = avoidedActions.filter { entry in
                guard let bundleID, !bundleID.isEmpty, !entry.appBundleID.isEmpty else { return true }
                return entry.appBundleID == bundleID
            }
            guard !matching.isEmpty else { return nil }
            var unique: [String] = []
            for m in matching.reversed() {
                if !unique.contains(m.actionSignature) {
                    unique.append(m.actionSignature)
                    if unique.count >= 5 { break }
                }
            }
            return "avoid_retrying (user just rolled back): " + unique.joined(separator: "; ")
        }
    }

    func clear() {
        lock.withLock {
            checkpoints.removeAll(keepingCapacity: false)
            totalBackupBytes = 0
            avoidedActions.removeAll(keepingCapacity: false)
            stepCounter = 0
        }
    }

    /// Clear negative memory only (e.g. entering Private Session).
    func clearAvoidedMemory() {
        lock.withLock {
            avoidedActions.removeAll(keepingCapacity: false)
        }
    }

    private func isPassiveSwitch(_ kind: CheckpointKind) -> Bool {
        if case .switchedApp = kind { return true }
        return false
    }

    private func appendLocked(_ cp: ExecutionCheckpoint) {
        checkpoints.append(cp)
        while checkpoints.count > Self.maxCheckpoints {
            let dropped = checkpoints.removeFirst()
            if case .fileModified(_, let data) = dropped.kind {
                totalBackupBytes = max(0, totalBackupBytes - data.count)
            }
        }
    }

    private func pruneAvoidedLocked(now: TimeInterval) {
        avoidedActions.removeAll { (now - $0.undoneAtUptime) > Self.negativeMemoryTTLSeconds }
        if avoidedActions.count > 20 {
            avoidedActions = Array(avoidedActions.suffix(20))
        }
    }

    private static func summarize(_ list: [ExecutionCheckpoint]) -> String {
        let mutating = list.filter {
            if case .switchedApp = $0.kind { return false }
            return true
        }
        guard !mutating.isEmpty else { return "last step" }
        var parts: [String] = []
        let files = mutating.filter {
            switch $0.kind { case .fileCreated, .fileModified: return true; default: return false }
        }.count
        let tabs = mutating.filter {
            switch $0.kind { case .openedURL, .closedTab: return true; default: return false }
        }.count
        let edits = mutating.filter {
            switch $0.kind { case .typedText, .undoableEdit: return true; default: return false }
        }.count
        let clips = mutating.filter {
            if case .clipboardReplaced = $0.kind { return true }
            return false
        }.count
        if files > 0 { parts.append("\(files) file change\(files == 1 ? "" : "s")") }
        if tabs > 0 { parts.append("\(tabs) tab\(tabs == 1 ? "" : "s")") }
        if edits > 0 { parts.append("\(edits) edit\(edits == 1 ? "" : "s")") }
        if clips > 0 { parts.append("clipboard") }
        return parts.isEmpty ? "\(mutating.count) step\(mutating.count == 1 ? "" : "s")" : parts.joined(separator: ", ")
    }
}
