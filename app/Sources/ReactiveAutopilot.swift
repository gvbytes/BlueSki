import AppKit
import CoreGraphics
import Foundation

/// Outcome of a zero-token local visual event watch (`FrameGate` @ ~12 Hz).
enum ReactiveWatchOutcome: @unchecked Sendable {
    case changed(frame: CapturedFrame?, image: CGImage?, change: FrameChange, waitedMs: Int)
    case timeout(waitedMs: Int)
    case interrupted
}

/// Event-Driven Reactive Autopilot Engine (zero hardcoded sites or games):
/// Keeps continuous/interactive/turn-based tasks alive across turns (playing a game, monitoring live builds,
/// reacting to incoming updates) by waiting locally at $0 LLM cost via `FrameGate` pixel diffing until the
/// environment actually changes and settles — then waking the brain immediately with the exact dirty-region
/// bounding box (`changed=(x,y,wxh)`) and compact 768 px frame.
enum ReactiveAutopilot {
    /// Compact 768 px frame edge for fast continuous turns (~44% fewer vision tokens than 1024 px).
    static let fastContinuousMaxEdge: CGFloat = 768
    /// Default wait cap per reactive turn (25 s) before checking in with the brain.
    static let defaultWatchTimeoutMs: Int = 25_000
    /// Minimum visual fraction change to count as a real external event (ignores blinking carets/tiny clocks).
    static let defaultChangeThresholdFraction: Double = 0.0038

    /// Detect whether a user request implies an ongoing, continuous, or turn-based session rather than a 1-shot click.
    static func isContinuousTask(_ raw: String) -> Bool {
        let low = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !low.isEmpty else { return false }
        if Planner.isPureQuestion(low) { return false }

        // Avoid matching media playback ("play music", "play this video", "play next song").
        let mediaOnly = ["play music", "play video", "play this video", "play song", "play next", "play pause", "play/pause"]
        if mediaOnly.contains(where: { low == $0 || low.hasPrefix($0 + " ") }) { return false }

        let continuousLeads = [
            "play ", "keep playing", "keep going", "continuously ", "autopilot ",
            "auto play", "autoplay", "watch and ", "monitor and ", "live play"
        ]
        if continuousLeads.contains(where: { low.hasPrefix($0) }) { return true }

        let continuousMarkers = [
            " until ", " every time ", " whenever ", " continuously", " keep doing ",
            " play a game", " play this game", " play against ", " play with ",
            " full game", " whole game", " next move", " every turn", " on autopilot"
        ]
        return continuousMarkers.contains(where: { low.contains($0) })
    }

    /// True only when a `done` summary explicitly indicates an ongoing session/match has genuinely ended
    /// (prevents continuous games/monitors from halting after move #1 when the model reflexively emits bare `done`).
    static func isTerminalCompletion(_ summary: String) -> Bool {
        let low = summary.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !low.isEmpty else { return false }
        let terminalMarkers = [
            "game over", "checkmate", "stalemate", "draw", "won", "victory", "lost", "defeat",
            "resigned", "match ended", "match over", "all done", "session complete",
            "finished the game", "completed all", "no more", "cannot continue", "stopped"
        ]
        return terminalMarkers.contains(where: { low.contains($0) })
    }

    /// Filter out tiny single-pixel clock ticks / caret blinks while catching real board/UI changes
    /// (e.g., an opponent moving a piece, a dialog appearing, a build line printing).
    static func isSignificantChange(
        _ delta: FrameChange?,
        minFraction: Double = defaultChangeThresholdFraction
    ) -> Bool {
        guard let delta else { return false }
        if delta.changedFraction >= minFraction { return true }
        // Also catch localized medium-area changes (e.g. two small squares shifting cleanly).
        let areaNorm = delta.normW * delta.normH
        return delta.changedFraction >= 0.0018 && areaNorm >= 1600
    }

    /// Wait locally at $0 LLM cost until the watched window shows a real visual change and settles cleanly
    /// (~110 ms quiet confirmation), returning the exact `FrameChange` dirty bounding box immediately.
    @MainActor
    static func awaitVisualEvent(
        pid: pid_t,
        bundleID: String?,
        windowID: CGWindowID?,
        baselineGrid: [UInt8]?,
        afterSequence: UInt64,
        timeoutMs: Int = defaultWatchTimeoutMs,
        maxEdge: CGFloat = fastContinuousMaxEdge,
        onTick: ((Int) -> Void)? = nil
    ) async -> ReactiveWatchOutcome {
        let clampedTimeout = max(800, min(60_000, timeoutMs))
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + Double(clampedTimeout) / 1000.0

        // Capture a clean baseline grid right after our own action finishes if caller didn't supply one.
        var referenceGrid = baselineGrid
        if referenceGrid == nil {
            if let wid = windowID, let f = LiveScreenFeed.shared.latestFrame(for: pid, windowID: wid, allowSame: true) {
                referenceGrid = f.grid
            } else if !WindowReader.excluded(bundleID),
                      let img = try? await WindowReader.capture(pid, maxEdge: maxEdge) {
                referenceGrid = FrameGate.sample(img)
            }
        }

        var prevPollGrid: [UInt8]? = referenceGrid
        var detectedChange: FrameChange? = nil
        var detectedFrame: CapturedFrame? = nil
        var detectedImage: CGImage? = nil
        var stablePollsAfterChange = 0
        var lastReportedSec = -1

        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled else { return .interrupted }
            if let denied = InputAuthorityGate.shared.checkDispatch(), denied == .userTakeover {
                return .interrupted
            }

            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
            let sec = elapsedMs / 1000
            if sec != lastReportedSec {
                lastReportedSec = sec
                onTick?(sec)
            }

            try? await Task.sleep(nanoseconds: 85_000_000)
            guard !Task.isCancelled else { return .interrupted }
            guard !WindowReader.excluded(bundleID) else { continue }

            var currentFrame: CapturedFrame? = nil
            var currentImg: CGImage? = nil
            var currentGrid: [UInt8]? = nil

            if let wid = windowID, LiveScreenFeed.shared.isStreaming,
               let f = LiveScreenFeed.shared.latestFrame(for: pid, windowID: wid, allowSame: true),
               f.sequence > afterSequence {
                currentFrame = f
                currentImg = f.image
                currentGrid = f.grid
            } else if let img = try? await WindowReader.capture(pid, maxEdge: maxEdge),
                      let g = FrameGate.sample(img) {
                currentImg = img
                currentGrid = g
            }

            guard let grid = currentGrid else { continue }
            if referenceGrid == nil {
                referenceGrid = grid
                prevPollGrid = grid
                continue
            }

            let deltaFromBase = FrameGate.diff(before: referenceGrid!, after: grid, threshold: 10)
            if isSignificantChange(deltaFromBase) {
                let stepDiff = prevPollGrid.flatMap { FrameGate.diff(before: $0, after: grid, threshold: 10) }
                let stillMoving = (stepDiff?.changedFraction ?? 0) >= 0.0025
                detectedChange = deltaFromBase
                detectedFrame = currentFrame
                detectedImage = currentImg
                if !stillMoving {
                    stablePollsAfterChange += 1
                    if stablePollsAfterChange >= 1 {
                        let waited = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
                        return .changed(frame: detectedFrame, image: detectedImage, change: deltaFromBase!, waitedMs: waited)
                    }
                } else {
                    stablePollsAfterChange = 0
                }
            } else if let priorChange = detectedChange {
                // Brief flash/animation settled cleanly back or finished.
                let waited = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
                return .changed(frame: detectedFrame, image: detectedImage, change: priorChange, waitedMs: waited)
            }
            prevPollGrid = grid
        }

        let waited = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
        if let pending = detectedChange {
            return .changed(frame: detectedFrame, image: detectedImage, change: pending, waitedMs: waited)
        }
        return .timeout(waitedMs: waited)
    }
}
