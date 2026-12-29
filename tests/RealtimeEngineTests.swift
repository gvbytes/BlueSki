import CoreGraphics
import Foundation

@main
enum RealtimeEngineTests {
    static var passed = 0
    static var failed = 0

    static func check(_ cond: Bool, _ msg: String) {
        if cond {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL: \(msg)\n", stderr)
        }
    }

    static func main() {

// 1. ActionTimeline: 60 Hz drag interpolation, overlapping offsets, owner-scoped dry run, shortcut guard, drift retiming
do {
    let pts = ActionTimeline.interpolate(points: [CGPoint(x: 0, y: 0), CGPoint(x: 160, y: 80)], durationMs: 160)
    check(pts.count == 10, "60 Hz interpolation over 160 ms should produce 10 segments (got \(pts.count))")
    check(pts.last?.point == CGPoint(x: 160, y: 80), "interpolation must land exactly on end waypoint")

    // Overlapping timed motions (hold w 300ms + tap space 100ms at +50ms)
    let origin: UInt64 = 1_000_000_000
    let motions = [
        TimelineMotion(kind: .tap, controls: [.key("w")], durationMs: 300, offsetMs: 0),
        TimelineMotion(kind: .tap, controls: [.key("space")], durationMs: 100, offsetMs: 50)
    ]
    let events = try ActionTimeline.expand(motions, batch: 1, originNs: origin)
    check(events.count == 4, "two overlapping taps should produce 4 edge events")
    check(events[0].verb == .down && events[0].control == .key("w"), "w down first")
    check(events[1].verb == .down && events[1].control == .key("space"), "space down at +50ms")
    check(events[2].verb == .up && events[2].control == .key("space"), "space up at +150ms")
    check(events[3].verb == .up && events[3].control == .key("w"), "w up at +300ms")

    let endHeld = try ActionTimeline.dryRunTransitions(events)
    check(endHeld.isEmpty, "balanced overlapping taps should leave zero held controls")

    // Drift retiming: if w down fires 40ms late, w up must shift +40ms so duration stays 300ms
    var rem = Array(events.dropFirst())
    let lateNs = events[0].dueNs + 40_000_000
    ActionTimeline.retimeLateDown(fired: events[0], actualNs: lateNs, remaining: &rem)
    let wUp = rem.first(where: { $0.verb == .up && $0.control == .key("w") })
    check(wUp?.dueNs == origin + 340_000_000, "w up must shift by late dispatch delta")

    // Reserved emergency shortcut guard (F8/F9/F10, Ctrl+Alt+S)
    var blockedF8 = false
    do {
        try ActionTimeline.guardShortcut(held: [], adding: [.key("f8")])
    } catch TimelineError.shortcutConflict {
        blockedF8 = true
    }
    check(blockedF8, "F8 must be blocked by shortcut guard")

    var blockedCtrlAltS = false
    do {
        try ActionTimeline.guardShortcut(held: [.key("ctrl"), .key("alt")], adding: [.key("s")])
    } catch TimelineError.shortcutConflict {
        blockedCtrlAltS = true
    }
    check(blockedCtrlAltS, "Ctrl+Alt+S must be blocked by shortcut guard")

    // Owner-scoped release: stale timer owner must not unlock a control held by a newer owner
    let oldOwner = TimelineOwner(batch: 1, index: 0, rep: 0)
    let newOwner = TimelineOwner(batch: 2, index: 0, rep: 0)
    let staleUp = TimelineEvent(dueNs: 0, order: 0, batch: 1, index: 0, verb: .up, control: .key("shift"), point: nil, owner: oldOwner, explicitOffset: false)
    let afterStale = try ActionTimeline.dryRunTransitions([staleUp], initiallyHeld: [.key("shift"): newOwner])
    check(afterStale[.key("shift")] == newOwner, "stale timer must not release newer owner's hold")
} catch {
    check(false, "ActionTimeline unexpected error: \(error)")
}

// 2. ActionFeedbackLedger: capture-relative ms timing, incomplete typing warning, takeover handoff
do {
    let ledger = ActionFeedbackLedger(recentLimit: 4)
    let a1 = ledger.begin(label: "click 420,310", nowMs: 1000)
    ledger.finish(number: a1, stage: .completed, endedUptimeMs: 1020)
    let a2 = ledger.begin(label: "type hello world", hasTyping: true, nowMs: 1080)
    ledger.finish(number: a2, stage: .partial, failureCode: .userTakeover, detail: "interrupted", partialTypedPrefix: "hello ", endedUptimeMs: 1110)
    let a3 = ledger.begin(label: "scroll down", nowMs: 1150) // still running after frame capture at 1120
    _ = a3

    ledger.noteAnnotations(visibleCount: 2, disappeared: false)
    ledger.noteUserTakeoverEnded()

    let rendered = ledger.render(frameCaptureMs: 1120, heldControls: ["key shift dispatched down"], blockedReason: nil)
    check(rendered.text.contains("#1 click 420,310 completed (100 ms before capture)"), "completed action must report ms before capture: \(rendered.text)")
    check(rendered.text.contains("already typed: \"hello \""), "partial typing must warn not to repeat prefix")
    check(rendered.text.contains("worker started 30 ms after capture, effect not visible in this image"), "running action after capture must flag non-visibility")
    check(rendered.text.contains("held: key shift dispatched down"), "held controls must appear in ledger")
    check(rendered.text.contains("Annotations still visible to the user: 2"), "visible annotations must be reported")
    check(rendered.text.contains("User control ended. Use this fresh frame."), "handoff warning must appear")

    ledger.acknowledge(version: rendered.offeredVersion)
    let second = ledger.render(frameCaptureMs: 1200)
    check(!second.text.contains("User control ended."), "handoff warning clears after acknowledgement")
}

// 3. InputAuthorityGate: frame binding, F8 pause, F9 resume fence, layout change, manual takeover
do {
    let gate = InputAuthorityGate(capacity: 8)
    let b1 = gate.bindFrame(seq: 1, capturedNs: 100, layoutHash: 111)
    check(b1.accepted && !b1.layoutChanged, "first frame accepted")
    check(gate.checkDispatch(frameSeq: 1, frameCapturedNs: 100, actionGeneration: gate.snapshot().generation) == nil, "fresh frame authorized")

    let oldGen = gate.snapshot().generation
    gate.pauseInput(nowNs: 200)
    check(gate.checkDispatch(frameSeq: 1, frameCapturedNs: 100, actionGeneration: oldGen) == .paused, "F8 pause blocks dispatch")

    gate.resumeInput(nowNs: 300)
    check(gate.checkDispatch(frameSeq: 1, frameCapturedNs: 100, actionGeneration: oldGen) == .staleFrame, "stale pre-resume generation rejected")
    check(gate.checkDispatch(frameSeq: 1, frameCapturedNs: 100) == .staleFrame, "stale pre-resume frame seq rejected")

    let b2 = gate.bindFrame(seq: 2, capturedNs: 400, layoutHash: 222)
    check(b2.accepted && b2.layoutChanged, "layout change flagged and old frames fenced")
    check(gate.checkDispatch(frameSeq: 2, frameCapturedNs: 400) == nil, "post-resume frame authorized")

    check(gate.beginManualTakeover(nowNs: 500), "manual takeover enters once")
    check(gate.checkDispatch(frameSeq: 2, frameCapturedNs: 400) == .userTakeover, "manual takeover blocks dispatch")
    check(gate.endManualTakeover(nowNs: 1500), "manual handoff clears takeover")
    check(gate.checkDispatch(frameSeq: 2, frameCapturedNs: 400) == .staleFrame, "frame captured before handoff rejected")
    _ = gate.bindFrame(seq: 3, capturedNs: 1600, layoutHash: 222)
    check(gate.checkDispatch(frameSeq: 3, frameCapturedNs: 1600) == nil, "fresh post-handoff frame authorized")
}

// 4. MediaRateAdapter: step down under backlog, require 6 healthy seconds to recover
do {
    let adapter = MediaRateAdapter(maxFPS: 12, maxQuality: 0.82)
    let sec = MediaRateAdapter.secondNs
    adapter.update(nowNs: 0, sample: MediaRateAdapter.Sample(sentFrames: 0, readyFrames: 0, queuedBytes: 0))
    adapter.update(nowNs: sec, sample: MediaRateAdapter.Sample(sentFrames: 10, readyFrames: 10, queuedBytes: 64 * 1024))
    check(adapter.status.level == 1 && adapter.status.reason == "backlog", "backlog must step down to level 1 (got level=\(adapter.status.level) reason=\(adapter.status.reason))")

    // 5 healthy seconds should NOT step back up yet
    for s in 2...6 {
        adapter.update(nowNs: Int64(s) * sec, sample: MediaRateAdapter.Sample(sentFrames: s * 10, readyFrames: s * 10, queuedBytes: 0))
    }
    check(adapter.status.level == 1, "5 healthy seconds must not recover prematurely")

    // 6th healthy second steps back up to level 0
    adapter.update(nowNs: 7 * sec, sample: MediaRateAdapter.Sample(sentFrames: 70, readyFrames: 70, queuedBytes: 0))
    check(adapter.status.level == 0 && adapter.status.reason == "recovered", "6 healthy seconds must recover to level 0")
}

// 5. ContinuousMemoryCompactor: async background compaction + <1 ms non-blocking swap
do {
    let policy = CompactionPolicy(
        contextLimitTokens: 6000,
        reserveTokens: 1000,
        triggerThresholdTokens: 1600,
        keepRecentTurns: 2,
        minNewTurnsBetweenRuns: 2,
        minSavedTokens: 400,
        cooldownTurns: 2,
        maxSummaryChars: 2000
    )
    let compactor = ContinuousMemoryCompactor(policy: policy)
    compactor.reset(originalTask: "Inspect dashboard and export weekly CSV report")

    var history: [ModelConfig.LoopMessage] = []
    for step in 1...6 {
        let bigUser = String(repeating: "observation data for step \(step) ", count: 55)
        let bigAssistant = "move 300,400\nclick 300,400\ntype report-\(step)"
        history.append(ModelConfig.LoopMessage(role: "user", text: bigUser, image: nil))
        history.append(ModelConfig.LoopMessage(role: "assistant", text: bigAssistant, image: nil))
        compactor.recordRound(
            step: step,
            userSummary: bigUser,
            assistantActions: bigAssistant,
            feedbackSummary: "completed step \(step)",
            currentHistoryTokens: ContinuousMemoryCompactor.estimateTokens(for: history),
            feedbackPending: false,
            nowSeconds: Double(step) * 2.0
        )
    }

    // Give the background utility task a moment to complete compaction.
    var swapped = false
    for _ in 0..<150 {
        if compactor.swapIfReady(history: &history, currentStep: 6, feedbackPending: false) {
            swapped = true
            break
        }
        usleep(10_000)
    }
    check(swapped, "background compactor should produce and swap a verified candidate")
    check(compactor.compactionCount == 1, "compaction count must increment on swap")
    check(history.first?.text.contains("Historical records only") == true, "compacted history must start with summary header")
    check(history.count <= 5, "compacted history should shrink to summary + recent tail (got \(history.count))")
}

// 6. FastActionDSL: timed key holds, keydown/keyup, mousedown/mouseup, release
do {
    check(FastActionDSL.parseLine("hold space 250") == .timedKey(control: .key("space"), durationMs: 250, repeatCount: 1, intervalMs: 0), "hold space 250")
    check(FastActionDSL.parseLine("key down 80 repeat=4 interval=30") == .timedKey(control: .key("down"), durationMs: 80, repeatCount: 4, intervalMs: 30), "key down timed repeat")
    check(FastActionDSL.parseLine("keydown shift") == .holdEdge(control: .key("shift"), down: true, point: nil), "keydown shift")
    check(FastActionDSL.parseLine("keyup shift") == .holdEdge(control: .key("shift"), down: false, point: nil), "keyup shift")
    check(FastActionDSL.parseLine("mousedown left 450,500") == .holdEdge(control: .button(.left), down: true, point: NormalizedPoint(x: 450, y: 500)), "mousedown left x,y")
    check(FastActionDSL.parseLine("mouseup left") == .holdEdge(control: .button(.left), down: false, point: nil), "mouseup left")
    check(FastActionDSL.parseLine("release") == .releaseAll, "release parses to releaseAll")
}

// 7. Synthetic CGEvent marker tagging
do {
    let mv = try Events.move(CGPoint(x: 100, y: 200))
    check(mv.getIntegerValueField(.eventSourceUserData) == BlueskiSyntheticEventMarker, "Events.move must tag BlueskiSyntheticEventMarker")
    let ke = try Events.keyEdge(code: 49, down: true)
    check(ke.getIntegerValueField(.eventSourceUserData) == BlueskiSyntheticEventMarker, "Events.keyEdge must tag BlueskiSyntheticEventMarker")
} catch {
    check(false, "Event tagging test failed: \(error)")
}

print("RealtimeEngineTests: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }
    }
}
