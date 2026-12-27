import CoreGraphics
import Foundation

// Click accuracy telemetry, missed-click close-ups, and state-fingerprint loop breaker.

/// Per-click telemetry sample for benchmarking model grounding accuracy.
struct ClickSample: Sendable, Equatable {
    let model: String
    let landedOnControl: Bool?
    let snapped: Bool
    let changedNothing: Bool
    let failed: Bool
}

struct ClickAccuracySummary: Sendable, Equatable {
    var clicks = 0
    var onControl = 0
    var offControl = 0
    var snapped = 0
    var changedNothing = 0
    var failed = 0

    var onControlRate: Double? {
        let known = onControl + offControl
        return known > 0 ? Double(onControl) / Double(known) : nil
    }

    var troubleRate: Double {
        clicks > 0 ? Double(snapped + changedNothing + failed) / Double(clicks) : 0
    }
}

/// Thread-safe in-memory session click accuracy tracker.
final class ClickAccuracyLog: @unchecked Sendable {
    static let shared = ClickAccuracyLog()
    static let maxSamples = 2000

    private let lock = NSLock()
    private var samples: [ClickSample] = []

    func record(_ sample: ClickSample) {
        lock.withLock {
            samples.append(sample)
            if samples.count > Self.maxSamples {
                samples.removeFirst(samples.count - Self.maxSamples)
            }
        }
    }

    func reset() {
        lock.withLock { samples.removeAll() }
    }

    func summarize() -> [String: ClickAccuracySummary] {
        let snap = lock.withLock { samples }
        var out: [String: ClickAccuracySummary] = [:]
        for s in snap {
            var sum = out[s.model] ?? ClickAccuracySummary()
            sum.clicks += 1
            if let landed = s.landedOnControl {
                if landed && !s.snapped { sum.onControl += 1 } else { sum.offControl += 1 }
            }
            if s.snapped { sum.snapped += 1 }
            if s.changedNothing { sum.changedNothing += 1 }
            if s.failed { sum.failed += 1 }
            out[s.model] = sum
        }
        return out
    }
}

/// Magnetic 10-pt AX control snapping and automatic 2× close-up crop calculator on missed clicks.
enum ClickGrounder {
    struct SnapOutcome: Equatable, Sendable {
        let point: NormalizedPoint
        let snapped: Bool
        let matchedLabel: String?
        let landedOnControl: Bool
    }

    /// Snap a slightly off-center normalized click onto the nearest visible control within `maxRadiusNorm`
    /// (~10 pt on a 1000 px window) when the click does not already fall inside a control box.
    static func magneticSnap(
        point: NormalizedPoint,
        controls: [Control],
        windowBounds: CGRect?,
        maxRadiusPt: CGFloat = 10.0
    ) -> SnapOutcome {
        guard !controls.isEmpty else {
            return SnapOutcome(point: point, snapped: false, matchedLabel: nil, landedOnControl: false)
        }
        let w = max(1.0, windowBounds?.width ?? 1000.0)
        let h = max(1.0, windowBounds?.height ?? 800.0)
        let clickPx = CGPoint(x: CGFloat(point.x) / 1000.0 * w, y: CGFloat(point.y) / 1000.0 * h)

        // 1. Check if already directly inside an interactive control box (normBox is 0...1000).
        for c in controls {
            let boxPx = CGRect(
                x: c.normBox.minX / 1000.0 * w,
                y: c.normBox.minY / 1000.0 * h,
                width: max(4, c.normBox.width / 1000.0 * w),
                height: max(4, c.normBox.height / 1000.0 * h)
            )
            if boxPx.contains(clickPx) {
                return SnapOutcome(point: point, snapped: false, matchedLabel: c.label, landedOnControl: true)
            }
        }

        // 2. Otherwise check if within `maxRadiusPt` of the edge of a nearby control — snap to its center.
        var best: (control: Control, dist: CGFloat)? = nil
        for c in controls {
            let boxPx = CGRect(
                x: c.normBox.minX / 1000.0 * w,
                y: c.normBox.minY / 1000.0 * h,
                width: max(4, c.normBox.width / 1000.0 * w),
                height: max(4, c.normBox.height / 1000.0 * h)
            )
            let dx = max(boxPx.minX - clickPx.x, 0, clickPx.x - boxPx.maxX)
            let dy = max(boxPx.minY - clickPx.y, 0, clickPx.y - boxPx.maxY)
            let dist = hypot(dx, dy)
            if dist <= maxRadiusPt {
                if best == nil || dist < best!.dist {
                    best = (c, dist)
                }
            }
        }

        if let hit = best, let snappedNP = NormalizedPoint(x: hit.control.normX, y: hit.control.normY) {
            return SnapOutcome(point: snappedNP, snapped: true, matchedLabel: hit.control.label, landedOnControl: true)
        }
        return SnapOutcome(point: point, snapped: false, matchedLabel: nil, landedOnControl: false)
    }

    /// Build a clamped 2× close-up `InspectRegion` centered around a missed click so the next turn
    /// sees small icons/text clearly while preserving full-window 0..1000 coordinates.
    static func missedClickCloseUp(around point: NormalizedPoint, halfSpan: Int = 180) -> InspectRegion {
        let span = max(80, min(420, halfSpan * 2))
        let x = max(0, min(1000 - span, point.x - span / 2))
        let y = max(0, min(1000 - span, point.y - span / 2))
        return InspectRegion(x: x, y: y, w: span, h: span) ?? InspectRegion(x: 0, y: 0, w: 360, h: 360)!
    }

    static func closeUpPromptNote(region: InspectRegion, missedAt: NormalizedPoint) -> String {
        "SECOND PICTURE (2x close-up of region \(region.x),\(region.y) size \(region.w)x\(region.h) around missed click \(missedAt.formatted)): look here to locate the exact target, but still output full-window 0..1000 coordinates."
    }
}

/// Semantic UI state fingerprint (immune to minor visual jitter via <=2-bit Hamming tolerance on `screenHash`).
struct StateFingerprint: Equatable, Hashable, Sendable {
    let bundleID: String
    let windowTitle: String
    let url: String
    let focusedRole: String
    let screenHash: UInt64

    init(
        bundleID: String,
        windowTitle: String,
        url: String = "",
        focusedRole: String = "",
        screenHash: UInt64 = 0
    ) {
        self.bundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.windowTitle = String(windowTitle.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased().prefix(80))
        self.url = Self.normalizeURL(url)
        self.focusedRole = focusedRole.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.screenHash = screenHash
    }

    func matches(_ other: StateFingerprint) -> Bool {
        guard bundleID == other.bundleID,
              windowTitle == other.windowTitle,
              url == other.url,
              focusedRole == other.focusedRole else {
            return false
        }
        if screenHash != 0 && other.screenHash != 0 {
            return (screenHash ^ other.screenHash).nonzeroBitCount <= 2
        }
        return true
    }

    /// Compute a compact 64-bit perceptual hash from a FrameGate grayscale grid (`[UInt8]`).
    static func hash(fromGrid grid: [UInt8]?) -> UInt64 {
        guard let grid, grid.count >= 65 else { return 0 }
        let strideStep = max(1, (grid.count - 1) / 64)
        var bits: UInt64 = 0
        for i in 0..<64 {
            let idx = min(grid.count - 2, i * strideStep)
            if grid[idx] > grid[idx + 1] {
                bits |= (1 << UInt64(i))
            }
        }
        return bits
    }

    private static func normalizeURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if let comps = URLComponents(string: s), let host = comps.host?.lowercased(), !host.isEmpty {
            let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return path.isEmpty ? host : "\(host)/\(path)"
        }
        return String(s.lowercased().prefix(100))
    }
}

/// State-graph cycle detector and loop breaker (1-, 2-, 3-, and 4-step cycles + failed-pair blocking).
struct LoopBreaker: Sendable {
    struct Transition: Equatable, Sendable {
        let turn: Int
        let state: StateFingerprint
        let actionSignature: String
        let failed: Bool
        let stateChanged: Bool
    }

    enum Decision: Equatable, Sendable {
        case ok
        case blockFailedRepeat(hint: String)
        case escalateCycle(cycleLength: Int, recoveryCount: Int, hint: String)
        case haltAndAskUser(reply: String)
    }

    static let historyWindow = 12
    static let maxStagnantRecoveries = 2

    private(set) var transitions: [Transition] = []
    private(set) var stagnantRecoveries = 0
    private var failedPairs: [(state: StateFingerprint, sig: String)] = []

    mutating func evaluate(
        turn: Int,
        state: StateFingerprint,
        actionSignature: String,
        failed: Bool,
        stateChanged: Bool
    ) -> Decision {
        let sig = actionSignature.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !sig.isEmpty else { return .ok }

        // 1. Hard-block repeating an exact previously-failed (state, action).
        if failedPairs.contains(where: { $0.sig == sig && $0.state.matches(state) }) {
            return .blockFailedRepeat(
                hint: "Action '\(sig)' already failed in this exact screen state. Take a different approach (keyboard shortcut, menu, or different target)."
            )
        }

        if failed {
            failedPairs.append((state, sig))
            if failedPairs.count > 24 { failedPairs.removeFirst() }
        }

        transitions.append(Transition(turn: turn, state: state, actionSignature: sig, failed: failed, stateChanged: stateChanged))
        if transitions.count > Self.historyWindow {
            transitions.removeFirst(transitions.count - Self.historyWindow)
        }

        // 2. Detect 1-step stagnant repeat (same action 3× in a row with no state change).
        if transitions.count >= 3 {
            let tail3 = transitions.suffix(3)
            if tail3.allSatisfy({ $0.actionSignature == sig && !$0.stateChanged }) {
                return escalateOrHalt(cycleLength: 1, hint: "You repeated '\(sig)' 3 times with no screen change. Try a keyboard shortcut, menu bar item, or different control.")
            }
        }

        // 3. Detect 2-, 3-, or 4-step cycles returning to a matching UI state without progress.
        for period in 2...4 {
            guard transitions.count >= period * 2 else { continue }
            let recent = Array(transitions.suffix(period * 2))
            let firstHalf = recent[0..<period]
            let secondHalf = recent[period..<(period * 2)]
            let sameActions = zip(firstHalf, secondHalf).allSatisfy { $0.actionSignature == $1.actionSignature }
            let sameAnchorState = recent[0].state.matches(recent[period].state)
            if sameActions && sameAnchorState {
                return escalateOrHalt(cycleLength: period, hint: "Detected a \(period)-step repeating UI cycle with no forward progress. Switch strategy (keyboard, URL, or ask the user).")
            }
        }

        if stateChanged {
            stagnantRecoveries = 0
        }
        return .ok
    }

    private mutating func escalateOrHalt(cycleLength: Int, hint: String) -> Decision {
        stagnantRecoveries += 1
        if stagnantRecoveries > Self.maxStagnantRecoveries {
            return .haltAndAskUser(reply: "Stopped: stuck repeating the same steps without UI progress. Tell me how you'd like to proceed.")
        }
        return .escalateCycle(cycleLength: cycleLength, recoveryCount: stagnantRecoveries, hint: hint)
    }
}
