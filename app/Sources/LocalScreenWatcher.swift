import AppKit
import Foundation

// Zero-token local screen watcher (frame settle & Vision OCR triggers).

/// Parsed zero-token local screen watcher ("tell me when this build finishes", "click Join when it appears").
struct LocalWatchSpec: Equatable, Sendable {
    enum TriggerKind: Equatable, Sendable {
        /// Fires when the watched window changes and then visually settles (build/download/export done).
        case visuallyFinished
        /// Fires as soon as the keyword appears via local Apple Vision OCR ($0 cloud tokens).
        case ocrKeyword(String)
    }

    let label: String
    let trigger: TriggerKind
    let followUpCommand: String?

    init(label: String, trigger: TriggerKind, followUpCommand: String? = nil) {
        self.label = label
        self.trigger = trigger
        self.followUpCommand = followUpCommand
    }
}

/// Zero-token background screen watcher: polls the active window locally every 1.5 s via FrameGate
/// pixel diffing and Apple Vision OCR ($0 API cost), auto-expiring after 30 minutes.
@MainActor final class LocalScreenWatcher {
    static let shared = LocalScreenWatcher()

    private var watchTask: Task<Void, Never>?
    private(set) var activeSpec: LocalWatchSpec?

    var isWatching: Bool { watchTask != nil }

    private init() {}

    // MARK: - Pure Voice Command Parser

    nonisolated static func isCancelCommand(_ raw: String) -> Bool {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trim)
        let phrases: Set<String> = [
            "cancel watchers", "cancel watcher", "cancel all watchers",
            "stop watching", "stop watcher", "stop all watchers",
            "clear watchers", "cancel alert", "cancel screen watcher"
        ]
        return phrases.contains(low)
    }

    nonisolated static func parseCommand(_ raw: String) -> LocalWatchSpec? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let cleaned = raw.trimmingCharacters(in: trim)
        let low = cleaned.lowercased()
        guard !low.isEmpty else { return nil }

        // Avoid matching third-person or hypothetical chatter ("if someone tells me when...").
        if low.hasPrefix("if ") || low.hasPrefix("someone ") || low.hasPrefix("he ") || low.hasPrefix("she ") {
            return nil
        }

        let alertPrefixes = [
            "tell me when ", "alert me when ", "notify me when ",
            "let me know when ", "ping me when ", "watch until "
        ]
        for prefix in alertPrefixes where low.hasPrefix(prefix) {
            let cond = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: trim)
            guard !cond.isEmpty else { continue }
            let condLow = cond.lowercased()
            if condLow.contains("finish") || condLow.contains("done") || condLow.contains("complete")
                || condLow.contains("build") || condLow.contains("download") || condLow.contains("export") {
                return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
            }
            if let keyword = extractQuotedOrKeyword(from: cond) {
                return LocalWatchSpec(label: cond, trigger: .ocrKeyword(keyword), followUpCommand: nil)
            }
            return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
        }

        // Pattern 2: "<action> when <condition>" (e.g. "click Join when the host starts")
        if let whenRange = low.range(of: " when ") {
            let actionPart = String(cleaned[..<whenRange.lowerBound]).trimmingCharacters(in: trim)
            let condPart = String(cleaned[whenRange.upperBound...]).trimmingCharacters(in: trim)
            let actionLow = actionPart.lowercased()
            if (actionLow.hasPrefix("click ") || actionLow.hasPrefix("press ") || actionLow.hasPrefix("open ")),
               !condPart.isEmpty {
                let targetWord: String
                if actionLow.hasPrefix("click ") {
                    targetWord = String(actionPart.dropFirst(6)).trimmingCharacters(in: trim)
                } else if actionLow.hasPrefix("press ") {
                    targetWord = String(actionPart.dropFirst(6)).trimmingCharacters(in: trim)
                } else {
                    targetWord = extractQuotedOrKeyword(from: condPart) ?? condPart
                }
                if !targetWord.isEmpty && targetWord.split(separator: " ").count <= 3 {
                    return LocalWatchSpec(
                        label: "\(actionPart) when \(condPart)",
                        trigger: .ocrKeyword(targetWord),
                        followUpCommand: actionPart
                    )
                }
            }
        }
        return nil
    }

    private nonisolated static func extractQuotedOrKeyword(from cond: String) -> String? {
        for quote in ["\"", "'"] {
            let parts = cond.components(separatedBy: quote)
            if parts.count >= 3 {
                let inner = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
        }
        let low = cond.lowercased()
        for cue in ["says ", "shows ", "appears "] {
            if let r = low.range(of: cue) {
                let tail = String(cond[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty && tail.split(separator: " ").count <= 4 {
                    return tail
                }
            }
        }
        return nil
    }

    // MARK: - Lifecycle

    func cancel() {
        watchTask?.cancel()
        watchTask = nil
        activeSpec = nil
    }

    func start(
        _ spec: LocalWatchSpec,
        targetPID: pid_t,
        targetBundleID: String?,
        targetAppName: String,
        onStatus: @escaping @MainActor (String) -> Void,
        onTriggered: @escaping @MainActor (LocalWatchSpec) -> Void
    ) {
        cancel()
        guard CGPreflightScreenCaptureAccess(), !WindowReader.excluded(targetBundleID) else {
            onStatus("Screen watcher unavailable (check Screen Recording permission or privacy list).")
            return
        }
        activeSpec = spec
        onStatus("Watching \(targetAppName) ($0 local): \(spec.label)")

        let maxSeconds: TimeInterval = 30 * 60
        watchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = ProcessInfo.processInfo.systemUptime
            var prevGrid: [UInt8]? = nil
            var sawMovement = false
            var stablePolls = 0

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                if ProcessInfo.processInfo.systemUptime - startedAt >= maxSeconds {
                    self.cancel()
                    onStatus("Screen watcher expired after 30 min (\(spec.label)).")
                    return
                }
                guard !WindowReader.excluded(targetBundleID) else { continue }
                guard let img = try? await WindowReader.capture(targetPID, maxEdge: 960) else { continue }

                switch spec.trigger {
                case .ocrKeyword(let keyword):
                    let texts = await Task.detached(priority: .utility) {
                        WindowReader.recognizeWithCoords(img, detailed: false)
                    }.value
                    if texts.contains(where: { !$0.redactedSecret && $0.text.localizedCaseInsensitiveContains(keyword) }) {
                        self.cancel()
                        onTriggered(spec)
                        return
                    }
                case .visuallyFinished:
                    guard let grid = FrameGate.sample(img) else { continue }
                    if let prev = prevGrid, let diff = FrameGate.diff(before: prev, after: grid, threshold: 10) {
                        if diff.changedFraction >= 0.008 {
                            sawMovement = true
                            stablePolls = 0
                        } else if sawMovement {
                            stablePolls += 1
                            if stablePolls >= 2 {
                                self.cancel()
                                onTriggered(spec)
                                return
                            }
                        }
                    }
                    prevGrid = grid
                }
            }
        }
    }
}
