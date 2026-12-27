import Foundation

// Versioned action feedback ledger and closed refusal vocabulary.

/// Closed failure/refusal vocabulary so the model receives deterministic machine-readable reasons
/// instead of raw OS exception text.
enum ActionFailureCode: String, Equatable, Sendable {
    case targetChanged = "target_changed"
    case focusScope = "focus_scope"
    case pointScope = "point_scope"
    case occluded = "occluded"
    case secureField = "secure_field"
    case userTakeover = "user_takeover"
    case paused = "paused"
    case permission = "permission"
    case invalid = "invalid"
    case timeout = "timeout"
    case blockedSafety = "blocked_safety"
    case unconfirmed = "unconfirmed"
    case staleFrame = "stale_frame"
    case shortcutConflict = "shortcut_conflict"
    case holdConflict = "hold_conflict"

    static func classify(_ error: Error) -> ActionFailureCode {
        if let f = error as? InputFailure {
            switch f {
            case .changed: return .targetChanged
            case .permission: return .permission
            case .unsupported: return .focusScope
            case .outside: return .pointScope
            case .occluded: return .occluded
            case .unavailable: return .unconfirmed
            case .secure: return .secureField
            case .uncertain: return .unconfirmed
            case .userTakeover: return .userTakeover
            }
        }
        if let t = error as? TimelineError {
            switch t {
            case .shortcutConflict: return .shortcutConflict
            case .controlAlreadyHeld, .controlNotHeld: return .holdConflict
            case .budgetExceeded, .invalidMotion, .releaseMustStandAlone: return .invalid
            }
        }
        if error is InterruptedTypingError { return .userTakeover }
        return .unconfirmed
    }
}

/// Versioned causality ledger reporting pending/completed/failed actions relative to the attached frame timestamp.
/// Prevents models from double-clicking or re-typing actions whose effects happened after the frame was captured.
final class ActionFeedbackLedger: @unchecked Sendable {
    enum Stage: String, Equatable, Sendable {
        case queued, running, completed, partial, notSent = "not_sent", unknown
    }

    struct Entry: Equatable, Sendable {
        let number: Int
        let label: String
        var stage: Stage
        let queuedUptimeMs: Int64
        var startedUptimeMs: Int64?
        var endedUptimeMs: Int64?
        let hasTyping: Bool
        var partialTypedPrefix: String?
        var failureCode: ActionFailureCode?
        var detail: String
        var offeredVersion: Int?

        var isTerminal: Bool {
            stage == .completed || stage == .partial || stage == .notSent || stage == .unknown
        }
    }

    private let lock = NSLock()
    private let recentLimit: Int
    private var nextNumber = 0
    private var version = 0
    private var seenVersion = 0
    private var entries: [Entry] = []
    private var visibleAnnotations = 0
    private var annotationRemovalVersion = 0
    private var resumeAfterTakeoverPending = false
    private var resumeVersion: Int?

    init(recentLimit: Int = 8) {
        self.recentLimit = max(1, recentLimit)
    }

    var currentVersion: Int {
        lock.withLock { version }
    }

    var hasPendingFeedback: Bool {
        lock.withLock {
            entries.contains { !$0.isTerminal }
                || resumeAfterTakeoverPending
                || annotationRemovalVersion > seenVersion
        }
    }

    func reset() {
        lock.withLock {
            nextNumber = 0
            version = 0
            seenVersion = 0
            entries.removeAll()
            visibleAnnotations = 0
            annotationRemovalVersion = 0
            resumeAfterTakeoverPending = false
            resumeVersion = nil
        }
    }

    static func uptimeMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    @discardableResult
    func begin(label: String, hasTyping: Bool = false, nowMs: Int64 = ActionFeedbackLedger.uptimeMs()) -> Int {
        lock.withLock {
            nextNumber += 1
            let num = nextNumber
            entries.append(Entry(
                number: num,
                label: label,
                stage: .running,
                queuedUptimeMs: nowMs,
                startedUptimeMs: nowMs,
                endedUptimeMs: nil,
                hasTyping: hasTyping,
                partialTypedPrefix: nil,
                failureCode: nil,
                detail: "",
                offeredVersion: nil
            ))
            trimLocked()
            return num
        }
    }

    func finish(
        number: Int,
        stage: Stage,
        failureCode: ActionFailureCode? = nil,
        detail: String = "",
        partialTypedPrefix: String? = nil,
        endedUptimeMs: Int64? = ActionFeedbackLedger.uptimeMs()
    ) {
        lock.withLock {
            guard let idx = entries.firstIndex(where: { $0.number == number }) else { return }
            entries[idx].stage = stage
            entries[idx].failureCode = failureCode
            entries[idx].detail = detail
            entries[idx].partialTypedPrefix = partialTypedPrefix
            entries[idx].endedUptimeMs = endedUptimeMs
            trimLocked()
        }
    }

    func recordUnsent(label: String, failureCode: ActionFailureCode, detail: String = "", nowMs: Int64 = ActionFeedbackLedger.uptimeMs()) {
        lock.withLock {
            nextNumber += 1
            entries.append(Entry(
                number: nextNumber,
                label: label,
                stage: .notSent,
                queuedUptimeMs: nowMs,
                startedUptimeMs: nil,
                endedUptimeMs: nil,
                hasTyping: false,
                partialTypedPrefix: nil,
                failureCode: failureCode,
                detail: detail,
                offeredVersion: nil
            ))
            trimLocked()
        }
    }

    func noteAnnotations(visibleCount: Int, disappeared: Bool) {
        lock.withLock {
            if disappeared {
                version += 1
                annotationRemovalVersion = version
            }
            visibleAnnotations = max(0, visibleCount)
        }
    }

    func noteUserTakeoverEnded() {
        lock.withLock {
            resumeAfterTakeoverPending = true
            resumeVersion = nil
        }
    }

    func acknowledge(version ack: Int) {
        lock.withLock {
            seenVersion = max(seenVersion, min(ack, version))
            if let rv = resumeVersion, seenVersion >= rv {
                resumeAfterTakeoverPending = false
                resumeVersion = nil
            }
            trimLocked()
        }
    }

    /// Render capture-relative feedback text for the model turn and return the offered ledger version.
    func render(
        frameCaptureMs: Int64?,
        heldControls: [String] = [],
        blockedReason: String? = nil
    ) -> (text: String, offeredVersion: Int) {
        lock.withLock {
            var lines: [String] = []
            if annotationRemovalVersion > seenVersion {
                lines.append(visibleAnnotations > 0
                    ? "Earlier annotations disappeared."
                    : "All annotations disappeared. None remain visible.")
            }
            if visibleAnnotations > 0 {
                lines.append("Annotations still visible to the user: \(visibleAnnotations). They are not part of the video.")
            }
            if let blockedReason, !blockedReason.isEmpty {
                lines.append("Observe only: \(blockedReason). Do not issue or queue input.")
            } else if resumeAfterTakeoverPending {
                lines.append("User control ended. Use this fresh frame. Never replay cancelled input.")
                if resumeVersion == nil {
                    version += 1
                    resumeVersion = version
                }
            }
            for hold in heldControls {
                lines.append("held: \(hold)")
            }

            var anyCompleted = false
            var anyCaution = false
            var rows: [(Int, String)] = []

            for idx in entries.indices {
                var e = entries[idx]
                var desc = "\(e.label) \(e.stage.rawValue)"
                if !e.isTerminal {
                    if let started = e.startedUptimeMs, let cap = frameCaptureMs {
                        let delta = cap - started
                        if delta < 0 {
                            desc += " (worker started \(-delta) ms after capture, effect not visible in this image)"
                        } else {
                            desc += " (worker started \(delta) ms before capture, completion unconfirmed)"
                        }
                    } else {
                        desc += " (awaiting dispatch)"
                    }
                    rows.append((e.number, desc))
                    continue
                }

                if e.hasTyping && e.stage != .completed {
                    if let typed = e.partialTypedPrefix, !typed.isEmpty {
                        desc = "\(e.label) incomplete type (already typed: \"\(typed)\"; do NOT repeat prefix) \(e.stage.rawValue)"
                    } else {
                        desc = "\(e.label) incomplete type (do NOT repeat prefix) \(e.stage.rawValue)"
                    }
                }

                var extras: [String] = []
                if let code = e.failureCode { extras.append(code.rawValue) }
                if !e.detail.isEmpty { extras.append(e.detail) }
                if !extras.isEmpty {
                    desc += " (" + extras.joined(separator: ", ") + ")"
                }

                if let end = e.endedUptimeMs, let cap = frameCaptureMs {
                    let delta = cap - end
                    let dir = delta >= 0 ? "before" : "after"
                    desc += " (\(abs(delta)) ms \(dir) capture)"
                }

                if e.offeredVersion == nil && (e.stage != .completed || e.endedUptimeMs == nil || frameCaptureMs == nil || frameCaptureMs! >= e.endedUptimeMs!) {
                    version += 1
                    e.offeredVersion = version
                    entries[idx] = e
                }

                if e.stage == .completed {
                    anyCompleted = true
                } else {
                    anyCaution = true
                }
                rows.append((e.number, desc))
            }

            rows.sort { $0.0 < $1.0 }
            for (num, text) in rows {
                lines.append("#\(num) \(text)")
            }
            if anyCompleted {
                lines.append("Input execution only. The UI may still be updating.")
            }
            if anyCaution {
                lines.append("Check the current state. Do not repeat uncertain or partial input.")
            }
            return (lines.joined(separator: "\n"), version)
        }
    }

    private func trimLocked() {
        guard entries.count > recentLimit else { return }
        entries.sort { $0.number < $1.number }
        let split = entries.count - recentLimit
        let older = entries[..<split].filter { !$0.isTerminal || $0.offeredVersion == nil || ($0.offeredVersion ?? 0) > seenVersion }
        let newer = entries[split...]
        entries = Array(older) + Array(newer)
    }
}
