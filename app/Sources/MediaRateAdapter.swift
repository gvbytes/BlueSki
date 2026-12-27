import Foundation

// Adaptive capture rate controller and observation cadence manager.

/// Adaptive capture/encode rate controller.
/// Steps down 1 level per congested second (backlog, decode deficit, or >120 ms delay over floor);
/// requires 6 consecutive healthy seconds before stepping back up.
final class MediaRateAdapter: @unchecked Sendable {
    struct RateLevel: Equatable, Sendable {
        let fps: Int
        let quality: Double // 0.35 ... 0.85 JPEG/video quality scale
    }

    struct Sample: Sendable {
        let sentFrames: Int
        let readyFrames: Int?
        let gaps: Int
        let queuedBytes: Int
        let mediaRttNs: Int64?
        let controlRttNs: Int64?
        let readyRoundtripNs: Int64?
        let awaitingReadyNs: Int64?

        init(
            sentFrames: Int,
            readyFrames: Int? = nil,
            gaps: Int = 0,
            queuedBytes: Int = 0,
            mediaRttNs: Int64? = nil,
            controlRttNs: Int64? = nil,
            readyRoundtripNs: Int64? = nil,
            awaitingReadyNs: Int64? = nil
        ) {
            self.sentFrames = sentFrames
            self.readyFrames = readyFrames
            self.gaps = gaps
            self.queuedBytes = queuedBytes
            self.mediaRttNs = mediaRttNs
            self.controlRttNs = controlRttNs
            self.readyRoundtripNs = readyRoundtripNs
            self.awaitingReadyNs = awaitingReadyNs
        }
    }

    struct Status: Equatable, Sendable {
        let fps: Int
        let quality: Double
        let level: Int
        let reason: String
        let skipped: Int
    }

    static let secondNs: Int64 = 1_000_000_000
    private static let slowMarginNs: Int64 = 120_000_000

    private let lock = NSLock()
    let levels: [RateLevel]
    private var level = 0
    private var reason = "initial"
    private var skipped = 0
    private var windowStartNs: Int64?
    private var baseline: Sample?
    private var floors: [String: Int64] = [:]
    private var slowCounts: [String: Int] = [:]
    private var healthyNs: Int64 = 0
    private var busySamples = 0
    private var sampleCount = 0
    private var nextDueNs: Int64?

    init(maxFPS: Int = 12, maxQuality: Double = 0.82) {
        let top = max(3, min(30, maxFPS))
        self.levels = [
            RateLevel(fps: top, quality: maxQuality),
            RateLevel(fps: min(top, 10), quality: min(maxQuality, 0.72)),
            RateLevel(fps: min(top, 6), quality: min(maxQuality, 0.60)),
            RateLevel(fps: min(top, 3), quality: min(maxQuality, 0.48))
        ]
    }

    var current: RateLevel {
        lock.withLock { levels[level] }
    }

    var status: Status {
        lock.withLock {
            let r = levels[level]
            return Status(fps: r.fps, quality: r.quality, level: level, reason: reason, skipped: skipped)
        }
    }

    func reset() {
        lock.withLock {
            level = 0
            reason = "initial"
            skipped = 0
            windowStartNs = nil
            baseline = nil
            floors.removeAll()
            slowCounts.removeAll()
            healthyNs = 0
            busySamples = 0
            sampleCount = 0
            nextDueNs = nil
        }
    }

    func update(nowNs: Int64, sample: Sample) {
        lock.withLock {
            if windowStartNs == nil {
                windowStartNs = nowNs
                baseline = sample
            }
            sampleCount += 1
            if sample.queuedBytes >= 32 * 1024 {
                busySamples += 1
            }

            let delays: [(String, Int64?)] = [
                ("media_rtt", sample.mediaRttNs),
                ("control_rtt", sample.controlRttNs),
                ("ready_roundtrip", sample.readyRoundtripNs)
            ]
            for (name, val) in delays {
                guard let elapsed = val, elapsed >= 0 else { continue }
                let floor = min(floors[name] ?? elapsed, elapsed)
                floors[name] = floor
                if elapsed > floor + Self.slowMarginNs {
                    slowCounts[name, default: 0] += 1
                }
            }

            guard let start = windowStartNs, nowNs - start >= Self.secondNs, let before = baseline else {
                return
            }

            let sent = sample.sentFrames - before.sentFrames
            let ready: Int? = (sample.readyFrames != nil && before.readyFrames != nil)
                ? (sample.readyFrames! - before.readyFrames!)
                : nil

            var congestionReason: String?
            if busySamples * 2 >= sampleCount {
                congestionReason = "backlog"
            } else if sample.gaps > before.gaps {
                congestionReason = "video_gap"
            } else if let r = ready, sent >= 3, sent - r >= max(3, sent / 4) {
                congestionReason = "decode_deficit"
            } else if sent > 0, (sample.awaitingReadyNs ?? 0) >= Self.secondNs {
                congestionReason = "awaiting_ready"
            } else if sent > 0 {
                for (name, _) in delays {
                    let slow = slowCounts[name] ?? 0
                    if slow * 2 >= sampleCount && (name != "ready_roundtrip" || (ready ?? 0) > 0) {
                        congestionReason = name
                        break
                    }
                }
            }

            if let congestionReason {
                healthyNs = 0
                level = min(levels.count - 1, level + 1)
                reason = congestionReason
                nextDueNs = nil
            } else if sent > 0 && (ready == nil || ready! > 0) {
                healthyNs += nowNs - start
                if level > 0 && healthyNs >= 6 * Self.secondNs {
                    level -= 1
                    reason = "recovered"
                    healthyNs = 0
                    nextDueNs = nil
                }
            } else {
                healthyNs = 0
            }

            windowStartNs = nowNs
            baseline = sample
            sampleCount = 0
            busySamples = 0
            slowCounts.removeAll()
        }
    }

    /// Pace frame ingestion according to the current adapted FPS level.
    func admit(capturedNs: Int64) -> Bool {
        lock.withLock {
            let cur = levels[level]
            if level == 0 || cur.fps >= levels[0].fps {
                return true
            }
            let step = Self.secondNs / Int64(max(1, cur.fps))
            if let due = nextDueNs, capturedNs + step / 10 < due {
                skipped += 1
                return false
            }
            if nextDueNs == nil || capturedNs >= nextDueNs! + step {
                nextDueNs = capturedNs
            }
            nextDueNs = (nextDueNs ?? capturedNs) + step
            return true
        }
    }
}

/// Adaptive observation cadence: allows early post-input inspection (~25 ms) once pixels settle,
/// avoiding fixed multi-hundred-millisecond pauses between rapid clicks.
struct ObservationCadence: Equatable, Sendable {
    var hz: Double = 5.0
    var earlyAfterInput: Bool = true
    var earlyInputMs: Int64 = 25
    var maxPostInputWaitMs: Int = 140

    func quietPeriodMs(action: String) -> Int64 {
        switch action.lowercased() {
        case "open": return 220
        case "visit", "search": return 240
        case "drag": return 110
        case "move", "mv", "hover": return 0
        default: return earlyAfterInput ? earlyInputMs : 55
        }
    }
}
