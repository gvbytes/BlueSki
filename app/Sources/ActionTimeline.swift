import AppKit
import CoreGraphics
import Foundation

// Timeline, scheduler, and per-step hold-ownership engine.

/// Identifies the specific timeline step/repetition that owns a held key or mouse button.
struct TimelineOwner: Hashable, Sendable {
    let batch: Int
    let index: Int
    let rep: Int
}

/// Physical control that can be held down and released independently.
enum TimelineControl: Hashable, Sendable {
    case key(String) // canonical lowercase key name from Shortcut.codes or modifier name
    case button(MouseButtonKind)

    var isPointer: Bool {
        if case .button = self { return true }
        return false
    }

    var isModifier: Bool {
        guard case .key(let k) = self else { return false }
        return Self.modifierNames.contains(k)
    }

    var displayName: String {
        switch self {
        case .key(let k): return "key \(k)"
        case .button(let b): return "button \(b.rawValue)"
        }
    }

    var cgKeyCode: CGKeyCode? {
        guard case .key(let k) = self else { return nil }
        if let mod = Self.modifierCodes[k] { return mod }
        return Shortcut.codes[k]
    }

    static let modifierNames: Set<String> = [
        "cmd", "ctrl", "alt", "shift",
        "command_l", "command_r", "control_l", "control_r",
        "alt_l", "alt_r", "shift_l", "shift_r"
    ]

    static let modifierCodes: [String: CGKeyCode] = [
        "cmd": 55, "command_l": 55, "command_r": 54,
        "shift": 56, "shift_l": 56, "shift_r": 60,
        "alt": 58, "alt_l": 58, "alt_r": 61,
        "ctrl": 59, "control_l": 59, "control_r": 62
    ]

    static func parseKey(_ raw: String) -> TimelineControl? {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let alias: [String: String] = [
            "command": "cmd", "meta": "cmd", "primary": "cmd",
            "control": "ctrl", "option": "alt", "opt": "alt",
            "return": "enter", "esc": "escape", "spacebar": "space",
            "del": "delete"
        ]
        let canonical = alias[low] ?? low
        if modifierCodes[canonical] != nil || Shortcut.codes[canonical] != nil {
            return .key(canonical)
        }
        return nil
    }

    static func parseButton(_ raw: String) -> TimelineControl? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "left", "1", "button1": return .button(.left)
        case "right", "3", "button3": return .button(.right)
        case "middle", "center", "2", "button2": return .button(.middle)
        default: return nil
        }
    }
}

/// Bounded timed desktop motion primitive (supports overlapping offsets, holds, repeats, 60 Hz drags).
struct TimelineMotion: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case down, up, tap, drag, move, delay, release
    }

    let kind: Kind
    let controls: [TimelineControl]
    let points: [NormalizedPoint]
    let durationMs: Int
    let repeatCount: Int
    let intervalMs: Int
    let offsetMs: Int?

    init(
        kind: Kind,
        controls: [TimelineControl] = [],
        points: [NormalizedPoint] = [],
        durationMs: Int = 0,
        repeatCount: Int = 1,
        intervalMs: Int = 0,
        offsetMs: Int? = nil
    ) {
        self.kind = kind
        self.controls = controls
        self.points = points
        self.durationMs = durationMs
        self.repeatCount = repeatCount
        self.intervalMs = intervalMs
        self.offsetMs = offsetMs
    }

    var spanMs: Int {
        durationMs * repeatCount + intervalMs * max(0, repeatCount - 1)
    }
}

/// Expanded timed event on a monotonic nanosecond clock.
struct TimelineEvent: Equatable, Sendable {
    enum Verb: String, Equatable, Sendable {
        case move, down, up, delay, release
    }

    var dueNs: UInt64
    let order: Int
    let batch: Int
    let index: Int
    let verb: Verb
    let control: TimelineControl?
    let point: NormalizedPoint?
    let owner: TimelineOwner?
    let explicitOffset: Bool
}

enum TimelineError: LocalizedError, Equatable, Sendable {
    case budgetExceeded
    case invalidMotion(String)
    case controlAlreadyHeld(String)
    case controlNotHeld(String)
    case shortcutConflict(String)
    case releaseMustStandAlone

    var errorDescription: String? {
        switch self {
        case .budgetExceeded: return "Action timeline budget exceeded."
        case .invalidMotion(let msg): return "Invalid timeline motion: \(msg)"
        case .controlAlreadyHeld(let c): return "Control already held: \(c)"
        case .controlNotHeld(let c): return "Control not held by this session: \(c)"
        case .shortcutConflict(let s): return "Blocked reserved emergency shortcut: \(s)"
        case .releaseMustStandAlone: return "release must stand alone."
        }
    }
}

/// Pure, deterministic timeline compiler, 60 Hz drag interpolator, dry-run hold validator, and drift retimer.
enum ActionTimeline {
    static let maxEvents = 2048
    static let maxSpanMs = 60_000
    static let maxBatchMotions = 48
    static let maxRepeat = 40
    static let maxDurationMs = 30_000

    /// Reject model-generated chords that could trigger BlueSki emergency pause/stop shortcuts (F8/F9/F10, Ctrl+Alt+S).
    static func guardShortcut(held: Set<TimelineControl>, adding: Set<TimelineControl>) throws {
        let combined = held.union(adding)
        let keys = Set(combined.compactMap { control -> String? in
            if case .key(let k) = control { return k }
            return nil
        })
        if keys.contains("f8") || keys.contains("f9") || keys.contains("f10") {
            throw TimelineError.shortcutConflict("F8/F9/F10 session control")
        }
        let hasCtrl = keys.contains("ctrl") || keys.contains("control_l") || keys.contains("control_r")
        let hasAlt = keys.contains("alt") || keys.contains("alt_l") || keys.contains("alt_r")
        if hasCtrl && hasAlt && keys.contains("s") {
            throw TimelineError.shortcutConflict("ctrl+alt+s emergency stop")
        }
        if hasCtrl && hasAlt && keys.contains("f8") {
            throw TimelineError.shortcutConflict("ctrl+alt+f8 pause")
        }
    }

    /// Preserve waypoints and interpolate straight segments at ~60 Hz (16 ms ticks).
    static func interpolate(points: [CGPoint], durationMs: Int) -> [(deltaMs: Int, point: CGPoint)] {
        guard points.count >= 2 else { return [] }
        let totalDur = max(1, min(maxDurationMs, durationMs))
        var out: [(Int, CGPoint)] = []
        var start = 0
        let segments = points.count - 1
        for i in 1...segments {
            let p0 = points[i - 1]
            let p1 = points[i]
            let end = Int((Double(totalDur) * Double(i) / Double(segments)).rounded())
            let count = max(1, min(120, Int((Double(end - start) / 16.0).rounded())))
            for j in 1...count {
                let frac = Double(j) / Double(count)
                let t = start + Int((Double(end - start) * frac).rounded())
                let pt = CGPoint(
                    x: (p0.x + (p1.x - p0.x) * CGFloat(frac)).rounded(),
                    y: (p0.y + (p1.y - p0.y) * CGFloat(frac)).rounded()
                )
                out.append((t, pt))
            }
            start = end
        }
        return out
    }

    /// Interpolate normalized 0..1000 waypoints at ~60 Hz for timeline expansion.
    static func interpolateNormalized(points: [NormalizedPoint], durationMs: Int) -> [(deltaMs: Int, point: NormalizedPoint)] {
        let cgPts = points.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
        return interpolate(points: cgPts, durationMs: durationMs).compactMap { pair in
            let nx = min(1000, max(0, Int(pair.point.x.rounded())))
            let ny = min(1000, max(0, Int(pair.point.y.rounded())))
            guard let np = NormalizedPoint(x: nx, y: ny) else { return nil }
            return (pair.deltaMs, np)
        }
    }

    /// Expand a validated batch of motions into a sorted nanosecond event timeline.
    static func expand(
        _ motions: [TimelineMotion],
        batch: Int,
        originNs: UInt64,
        defaultTapMs: Int = 18
    ) throws -> [TimelineEvent] {
        guard (1...maxBatchMotions).contains(motions.count) else {
            throw TimelineError.invalidMotion("motion count must be 1...\(maxBatchMotions)")
        }
        var events: [TimelineEvent] = []
        var cursorMs = 0

        func emit(tMs: Int, index: Int, verb: TimelineEvent.Verb, control: TimelineControl? = nil, point: NormalizedPoint? = nil, owner: TimelineOwner? = nil, explicit: Bool) throws {
            guard events.count < maxEvents, tMs >= 0, tMs <= maxSpanMs else {
                throw TimelineError.budgetExceeded
            }
            let due = originNs &+ UInt64(tMs) * 1_000_000
            let order = batch * maxEvents + events.count
            events.append(TimelineEvent(
                dueNs: due,
                order: order,
                batch: batch,
                index: index,
                verb: verb,
                control: control,
                point: point,
                owner: owner,
                explicitOffset: explicit
            ))
        }

        for (index, m) in motions.enumerated() {
            if m.kind == .release && (motions.count != 1 || m.offsetMs != nil) {
                throw TimelineError.releaseMustStandAlone
            }
            guard (1...maxRepeat).contains(m.repeatCount),
                  (0...maxDurationMs).contains(m.durationMs),
                  (0...5000).contains(m.intervalMs) else {
                throw TimelineError.invalidMotion("timing bounds exceeded")
            }
            if let off = m.offsetMs, !(0...maxSpanMs).contains(off) {
                throw TimelineError.budgetExceeded
            }
            let explicit = m.offsetMs != nil
            var t = m.offsetMs ?? cursorMs

            switch m.kind {
            case .release:
                try emit(tMs: t, index: index, verb: .release, explicit: explicit)
            case .delay:
                t += m.durationMs
                try emit(tMs: t, index: index, verb: .delay, explicit: explicit)
            case .move:
                guard let pt = m.points.first else {
                    throw TimelineError.invalidMotion("move requires a point")
                }
                try emit(tMs: t, index: index, verb: .move, point: pt, explicit: explicit)
            case .down, .up:
                guard m.controls.count == 1 else {
                    throw TimelineError.invalidMotion("\(m.kind.rawValue) requires exactly one control")
                }
                if let pt = m.points.first {
                    try emit(tMs: t, index: index, verb: .move, point: pt, explicit: explicit)
                }
                try emit(tMs: t, index: index, verb: m.kind == .down ? .down : .up, control: m.controls[0], point: m.points.first, explicit: explicit)
            case .tap, .drag:
                guard !m.controls.isEmpty, m.controls.count <= 7 else {
                    throw TimelineError.invalidMotion("\(m.kind.rawValue) requires 1...7 controls")
                }
                if m.kind == .drag && (m.points.count < 2 || m.durationMs < 1) {
                    throw TimelineError.invalidMotion("drag requires >=2 points and positive duration")
                }
                for rep in 0..<m.repeatCount {
                    if rep > 0 { t += m.intervalMs }
                    let owner = TimelineOwner(batch: batch, index: index, rep: rep)
                    if let firstPt = m.points.first {
                        try emit(tMs: t, index: index, verb: .move, point: firstPt, owner: owner, explicit: explicit)
                    }
                    for ctrl in m.controls {
                        try emit(tMs: t, index: index, verb: .down, control: ctrl, point: m.points.first, owner: owner, explicit: explicit)
                    }
                    if m.kind == .drag {
                        for wp in interpolateNormalized(points: m.points, durationMs: m.durationMs) {
                            try emit(tMs: t + wp.deltaMs, index: index, verb: .move, point: wp.point, owner: owner, explicit: explicit)
                        }
                    }
                    t += max(m.durationMs, defaultTapMs)
                    for ctrl in m.controls.reversed() {
                        try emit(tMs: t, index: index, verb: .up, control: ctrl, point: m.points.last, owner: owner, explicit: explicit)
                    }
                }
            }
            cursorMs = max(cursorMs, t)
        }

        events.sort { ($0.dueNs, $0.order) < ($1.dueNs, $1.order) }
        return events
    }

    /// Dry-run state transitions before sending any physical event.
    /// Enforces owner-scoped unlocks, shortcut guards, and conflict-free holds.
    static func dryRunTransitions(
        _ events: [TimelineEvent],
        initiallyHeld: [TimelineControl: TimelineOwner?] = [:]
    ) throws -> [TimelineControl: TimelineOwner?] {
        var held = initiallyHeld
        for ev in events {
            switch ev.verb {
            case .release:
                held.removeAll()
            case .down:
                guard let ctrl = ev.control else { throw TimelineError.invalidMotion("missing control") }
                if held.keys.contains(ctrl) {
                    throw TimelineError.controlAlreadyHeld(ctrl.displayName)
                }
                try guardShortcut(held: Set(held.keys), adding: [ctrl])
                held[ctrl] = ev.owner
            case .up:
                guard let ctrl = ev.control else { throw TimelineError.invalidMotion("missing control") }
                if let owner = ev.owner, let currentOwner = held[ctrl], currentOwner != owner {
                    // Stale timer release for a control now owned by a newer hold — safely no-op.
                    continue
                }
                guard held.keys.contains(ctrl) else {
                    throw TimelineError.controlNotHeld(ctrl.displayName)
                }
                held.removeValue(forKey: ctrl)
            case .move, .delay:
                break
            }
        }
        return held
    }

    /// Retime remaining dependent events when a down-edge starts late so requested hold durations
    /// are never compressed into 0 ms bursts.
    static func retimeLateDown(
        fired: TimelineEvent,
        actualNs: UInt64,
        remaining: inout [TimelineEvent]
    ) {
        guard fired.verb == .down, let owner = fired.owner, actualNs > fired.dueNs else { return }
        let lateNs = actualNs - fired.dueNs
        for idx in remaining.indices {
            let ev = remaining[idx]
            if ev.batch == fired.batch {
                if ev.index < fired.index || (ev.index != fired.index && ev.explicitOffset) {
                    continue
                }
                if ev.owner == owner || ev.index >= fired.index {
                    remaining[idx].dueNs = ev.dueNs &+ lateNs
                }
            }
        }
        remaining.sort { ($0.dueNs, $0.order) < ($1.dueNs, $1.order) }
    }
}

/// Thread-safe tracker of physically held keys & mouse buttons owned by BlueSki.
/// Guarantees clean physical release on pause, stop, user takeover, sleep, or window switch.
final class HoldTracker: @unchecked Sendable {
    static let shared = HoldTracker()

    struct HeldEntry: Sendable {
        let control: TimelineControl
        let owner: TimelineOwner?
        let recipientPID: pid_t?
        let lastPoint: CGPoint?
    }

    private let lock = NSLock()
    private var entries: [TimelineControl: HeldEntry] = [:]

    var count: Int {
        lock.withLock { entries.count }
    }

    func snapshotOwners() -> [TimelineControl: TimelineOwner?] {
        lock.withLock {
            var out: [TimelineControl: TimelineOwner?] = [:]
            for (k, v) in entries { out[k] = v.owner }
            return out
        }
    }

    func heldDescriptions() -> [String] {
        lock.withLock {
            entries.keys.map { "\($0.displayName) dispatched down" }.sorted()
        }
    }

    func activeModifierFlags() -> CGEventFlags {
        lock.withLock {
            var flags: CGEventFlags = []
            for ctrl in entries.keys {
                if case .key(let k) = ctrl {
                    if k == "cmd" || k == "command_l" || k == "command_r" { flags.insert(.maskCommand) }
                    if k == "shift" || k == "shift_l" || k == "shift_r" { flags.insert(.maskShift) }
                    if k == "alt" || k == "alt_l" || k == "alt_r" { flags.insert(.maskAlternate) }
                    if k == "ctrl" || k == "control_l" || k == "control_r" { flags.insert(.maskControl) }
                }
            }
            return flags
        }
    }

    func markDown(_ control: TimelineControl, owner: TimelineOwner? = nil, recipientPID: pid_t? = nil, at point: CGPoint? = nil) {
        lock.withLock {
            entries[control] = HeldEntry(control: control, owner: owner, recipientPID: recipientPID, lastPoint: point)
        }
    }

    func markUp(_ control: TimelineControl, owner: TimelineOwner? = nil) -> Bool {
        lock.withLock {
            guard let existing = entries[control] else { return false }
            if let owner, let existingOwner = existing.owner, existingOwner != owner {
                return false
            }
            entries.removeValue(forKey: control)
            return true
        }
    }

    func clearTrackingOnly() {
        lock.withLock { entries.removeAll() }
    }

    /// Release all tracked held controls (buttons first, then keys, then modifiers) using tagged events.
    @discardableResult
    func releaseAll(post: ((CGEvent, pid_t?) -> Void)? = nil) -> Int {
        let drained: [HeldEntry] = lock.withLock {
            let values = Array(entries.values)
            entries.removeAll()
            return values
        }
        guard !drained.isEmpty else { return 0 }
        // Release buttons and ordinary keys before modifier keys so chords unwind cleanly.
        let ordered = drained.sorted { lhs, rhs in
            let rank: (TimelineControl) -> Int = { c in
                if c.isPointer { return 0 }
                return c.isModifier ? 2 : 1
            }
            return rank(lhs.control) < rank(rhs.control)
        }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        for item in ordered {
            switch item.control {
            case .button(let kind):
                let upType: CGEventType
                let btn: CGMouseButton
                switch kind {
                case .left: upType = .leftMouseUp; btn = .left
                case .right: upType = .rightMouseUp; btn = .right
                case .middle: upType = .otherMouseUp; btn = .center
                }
                if let ev = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: item.lastPoint ?? cursor, mouseButton: btn) {
                    ev.flags = []
                    Events.tagOwnEvent(ev)
                    if let post { post(ev, item.recipientPID) } else { ev.post(tap: .cghidEventTap) }
                }
            case .key:
                if let code = item.control.cgKeyCode,
                   let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                    ev.flags = []
                    Events.tagOwnEvent(ev)
                    if let post {
                        post(ev, item.recipientPID)
                    } else if let pid = item.recipientPID {
                        ev.postToPid(pid)
                    } else {
                        ev.post(tap: .cghidEventTap)
                    }
                }
            }
        }
        return ordered.count
    }
}
