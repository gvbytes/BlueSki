import CoreGraphics
import Foundation

/// One changed visual keyframe kept strictly in volatile RAM for short-term episodic recall.
struct EpisodicKeyframe: @unchecked Sendable, Identifiable {
    let id: UUID
    let sequence: UInt64
    let capturedAtUptime: TimeInterval
    let pid: pid_t
    let bundleID: String
    let windowID: CGWindowID
    let change: FrameChange
    let image: CGImage
    let grid: [UInt8]

    init(
        id: UUID = UUID(),
        sequence: UInt64,
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        pid: pid_t,
        bundleID: String,
        windowID: CGWindowID,
        change: FrameChange,
        image: CGImage,
        grid: [UInt8]
    ) {
        self.id = id
        self.sequence = sequence
        self.capturedAtUptime = capturedAtUptime
        self.pid = pid
        self.bundleID = bundleID
        self.windowID = windowID
        self.change = change
        self.image = image
        self.grid = grid
    }
}

/// RAM-only, privacy-gated 30-second changed-keyframe ring buffer.
/// Stores ONLY frames where `FrameGate` observed a real visual delta (zero disk writes, zero background uploads).
/// Instantly wiped on Private Session, Screen Recording pause, or excluded security/password apps.
/// Enables recalling transient UI events ("what error just flashed?", "click the notification that disappeared").
final class EpisodicRingBuffer: @unchecked Sendable {
    static let shared = EpisodicRingBuffer()

    private let lock = NSLock()
    private var frames: [EpisodicKeyframe] = []
    private var ocrCache: [UUID: [ScreenText]] = [:]
    private var privacyPaused = false

    let maxFrames: Int
    let retentionSeconds: TimeInterval
    let minSpacingSeconds: TimeInterval
    private let exclusionCheck: @Sendable (String?) -> Bool

    init(
        maxFrames: Int = 24,
        retentionSeconds: TimeInterval = 30.0,
        minSpacingSeconds: TimeInterval = 0.35,
        exclusionCheck: @escaping @Sendable (String?) -> Bool = { WindowReader.excluded($0) }
    ) {
        self.maxFrames = max(4, maxFrames)
        self.retentionSeconds = max(5.0, retentionSeconds)
        self.minSpacingSeconds = max(0.0, minSpacingSeconds)
        self.exclusionCheck = exclusionCheck
    }

    var count: Int {
        lock.withLock { frames.count }
    }

    var isPrivacyPaused: Bool {
        lock.withLock { privacyPaused }
    }

    /// Pause ingestion and immediately purge all buffered keyframes from RAM.
    func setPrivacyPaused(_ paused: Bool) {
        lock.withLock {
            privacyPaused = paused
            if paused {
                frames.removeAll(keepingCapacity: false)
                ocrCache.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Immediately clear all keyframes and cached OCR from RAM.
    func wipe() {
        lock.withLock {
            frames.removeAll(keepingCapacity: false)
            ocrCache.removeAll(keepingCapacity: false)
        }
    }

    /// Record a changed frame into the 30-second ring buffer if privacy rules allow it.
    /// Returns `true` if kept, `false` if gated by privacy/exclusion/spacing.
    @discardableResult
    func ingest(
        sequence: UInt64,
        pid: pid_t,
        bundleID: String?,
        windowID: CGWindowID,
        change: FrameChange,
        image: CGImage,
        grid: [UInt8],
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        if exclusionCheck(bundleID) {
            return false
        }
        guard grid.count == FrameGate.cols * FrameGate.rows else { return false }
        return lock.withLock {
            guard !privacyPaused else { return false }
            pruneLocked(now: now)
            if let last = frames.last,
               last.pid == pid && last.windowID == windowID,
               (now - last.capturedAtUptime) < minSpacingSeconds {
                // Replace the very recent frame in-place if this new delta is larger so transient peaks aren't lost.
                if change.changedFraction > last.change.changedFraction {
                    let oldID = frames.removeLast().id
                    ocrCache.removeValue(forKey: oldID)
                } else {
                    return false
                }
            }
            let kf = EpisodicKeyframe(
                sequence: sequence,
                capturedAtUptime: now,
                pid: pid,
                bundleID: bundleID ?? "",
                windowID: windowID,
                change: change,
                image: image,
                grid: grid
            )
            frames.append(kf)
            while frames.count > maxFrames {
                let evicted = frames.removeFirst()
                ocrCache.removeValue(forKey: evicted.id)
            }
            return true
        }
    }

    /// Retrieve the buffered keyframe closest to `now - secondsAgo` (optionally scoped to `pid`).
    func frame(
        secondsAgo: TimeInterval,
        pid: pid_t? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> EpisodicKeyframe? {
        let clampedAgo = max(0.0, min(retentionSeconds, secondsAgo))
        let targetTime = now - clampedAgo
        return lock.withLock {
            guard !privacyPaused else { return nil }
            pruneLocked(now: now)
            let candidates = pid.map { p in frames.filter { $0.pid == p } } ?? frames
            return candidates.min(by: {
                abs($0.capturedAtUptime - targetTime) < abs($1.capturedAtUptime - targetTime)
            })
        }
    }

    /// Return recent buffered keyframes in reverse chronological order (newest first).
    func recentFrames(
        withinSeconds: TimeInterval = 30.0,
        pid: pid_t? = nil,
        limit: Int = 8,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [EpisodicKeyframe] {
        let cutoff = now - max(0.5, min(retentionSeconds, withinSeconds))
        return lock.withLock {
            guard !privacyPaused else { return [] }
            pruneLocked(now: now)
            let filtered = frames.reversed().filter { kf in
                kf.capturedAtUptime >= cutoff && (pid == nil || kf.pid == pid)
            }
            return Array(filtered.prefix(max(1, limit)))
        }
    }

    /// Pure pixel-level transient detector (zero hardcoded text or error strings):
    /// Scans backwards for the most recent keyframe `B` bracketed by `(A, B, C)` where `B` diverged
    /// visibly from `A`, and `C` subsequently reverted closer to `A` than to `B` — catching
    /// fleeting toasts, error banners, popups, or tooltips that appeared and vanished.
    func mostRecentTransient(
        pid: pid_t? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> EpisodicKeyframe? {
        let snapshot: [EpisodicKeyframe] = lock.withLock {
            guard !privacyPaused else { return [] }
            pruneLocked(now: now)
            return pid.map { p in frames.filter { $0.pid == p } } ?? frames
        }
        guard snapshot.count >= 3 else { return snapshot.dropLast().last }

        for idx in stride(from: snapshot.count - 2, through: 1, by: -1) {
            let a = snapshot[idx - 1]
            let b = snapshot[idx]
            let c = snapshot[idx + 1]
            guard a.windowID == b.windowID && b.windowID == c.windowID else { continue }
            let ab = Self.meanAbsGridDiff(a.grid, b.grid)
            let bc = Self.meanAbsGridDiff(b.grid, c.grid)
            let ac = Self.meanAbsGridDiff(a.grid, c.grid)
            // Transient pulse: A->B jumped noticeably, B->C jumped back, and C returned much closer to A.
            if ab >= 1.5 && bc >= 1.5 && ac < (ab * 0.65) {
                return b
            }
        }
        // Fallback: return the second-most-recent changed frame (just before the current screen).
        return snapshot.count >= 2 ? snapshot[snapshot.count - 2] : snapshot.last
    }

    /// Lazily search recent keyframes locally using Apple Vision OCR (cached in RAM) for text that disappeared.
    func searchOCR(
        query: String,
        pid: pid_t? = nil,
        maxScan: Int = 6,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        ocrProvider: ((CGImage) -> [ScreenText])? = nil
    ) -> (frame: EpisodicKeyframe, matchedText: String)? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard needle.count >= 2 else { return nil }
        let candidates = recentFrames(withinSeconds: retentionSeconds, pid: pid, limit: maxScan, now: now)
        let recognizer = ocrProvider ?? { img in WindowReader.recognizeWithCoords(img, detailed: false) }

        for kf in candidates {
            let hits: [ScreenText]
            if let cached = lock.withLock({ ocrCache[kf.id] }) {
                hits = cached
            } else {
                let fresh = recognizer(kf.image)
                lock.withLock {
                    if !privacyPaused && frames.contains(where: { $0.id == kf.id }) {
                        ocrCache[kf.id] = fresh
                    }
                }
                hits = fresh
            }
            if let hit = hits.first(where: { $0.text.lowercased().contains(needle) }) {
                return (kf, hit.text)
            }
        }
        return nil
    }

    /// Compact 1-line metadata note for the prompt (zero images uploaded unless the brain explicitly recalls one).
    func metadataSummary(
        pid: pid_t? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> String? {
        lock.withLock {
            guard !privacyPaused else { return nil }
            pruneLocked(now: now)
            let list = pid.map { p in frames.filter { $0.pid == p } } ?? frames
            guard list.count >= 2, let oldest = list.first, let newest = list.last else { return nil }
            let span = max(1, Int((newest.capturedAtUptime - oldest.capturedAtUptime).rounded()))
            return "episodic_ring: \(list.count) changed keyframes in RAM over last \(span)s (emit `recall_frame <seconds>` or `recall_transient` to inspect what appeared earlier)"
        }
    }

    private func pruneLocked(now: TimeInterval) {
        let cutoff = now - retentionSeconds
        var removedIDs: [UUID] = []
        frames.removeAll { kf in
            if kf.capturedAtUptime < cutoff {
                removedIDs.append(kf.id)
                return true
            }
            return false
        }
        for id in removedIDs {
            ocrCache.removeValue(forKey: id)
        }
    }

    private static func meanAbsGridDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var sum = 0
        for i in 0..<a.count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(a.count)
    }
}
