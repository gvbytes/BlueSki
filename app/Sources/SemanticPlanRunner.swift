import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import NaturalLanguage

/// Resolved local grounding target for a semantic plan step (`click_label`, `type_into`, `menu`).
enum SemanticGroundMatch: @unchecked Sendable {
    case control(Control, score: Double)
    case menu(OSMenuAction, score: Double)
    case ocr(ScreenText, point: NormalizedPoint, score: Double)

    var label: String {
        switch self {
        case .control(let c, _): return c.label
        case .menu(let m, _): return m.title
        case .ocr(let s, _, _): return s.text
        }
    }

    var score: Double {
        switch self {
        case .control(_, let s), .menu(_, let s), .ocr(_, _, let s): return s
        }
    }
}

/// Plan-Once, Ground-Locally Semantic Grounder (<15 ms, $0, zero hardcoded apps/websites):
/// Resolves high-level semantic targets emitted by a deep brain (`click_label "Pull requests"`,
/// `type_into "Search" | blueski`, `menu "Export as PDF"`) locally against the freshly settled
/// live AX controls, macOS AXMenuBar, and Apple Vision OCR so multi-step workflows run at OS speed
/// in ONE LLM pass instead of 5–6 slow thinking round-trips.
enum SemanticGrounder {
    private static let sentenceEmbedding: NLEmbedding? = NLEmbedding.sentenceEmbedding(for: .english)
    private static let wordEmbedding: NLEmbedding? = NLEmbedding.wordEmbedding(for: .english)

    private static let stopWords: Set<String> = [
        "the", "a", "an", "this", "that", "my", "to", "for", "of", "in", "on", "at",
        "button", "link", "tab", "icon", "field", "box", "input", "bar", "option", "item"
    ]

    private static let editableHints: Set<String> = [
        "search", "find", "filter", "type", "enter", "message", "email", "address",
        "url", "subject", "title", "comment", "reply", "name", "query", "input", "text"
    ]

    private static func normalize(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func tokens(_ norm: String) -> [String] {
        norm.split(separator: " ").map(String.init).filter { $0.count >= 2 && !stopWords.contains($0) }
    }

    /// Score how well a visible UI label matches a semantic target query (0.0...1.0).
    static func similarity(query: String, label: String, preferEditable: Bool = false) -> Double {
        let qNorm = normalize(query)
        let lNorm = normalize(label)
        guard !qNorm.isEmpty, !lNorm.isEmpty else { return 0.0 }

        if qNorm == lNorm { return 1.0 }
        let qToks = tokens(qNorm)
        let lToks = tokens(lNorm)
        guard !qToks.isEmpty, !lToks.isEmpty else {
            return lNorm.contains(qNorm) ? 0.86 : 0.0
        }

        // Exact token-sequence containment (e.g., query "Pull requests" inside "Pull requests 3")
        let qJoined = qToks.joined(separator: " ")
        let lJoined = lToks.joined(separator: " ")
        if lJoined == qJoined { return 0.98 }
        if lJoined.contains(qJoined) {
            let ratio = Double(qJoined.count) / Double(max(1, lJoined.count))
            return min(0.95, 0.84 + ratio * 0.11)
        }
        if qJoined.contains(lJoined) && lToks.count >= 1 && Double(lJoined.count) / Double(max(1, qJoined.count)) >= 0.55 {
            return 0.86
        }

        // Bidirectional token + word-embedding overlap
        var qHit = 0.0
        for qt in qToks {
            var best = 0.0
            for lt in lToks {
                if qt == lt { best = 1.0; break }
                if qt.count >= 4 && lt.count >= 4 && (qt.hasPrefix(lt) || lt.hasPrefix(qt)) {
                    best = max(best, 0.88)
                } else if let we = wordEmbedding {
                    let d = we.distance(between: qt, and: lt)
                    if d.isFinite && d <= 0.82 {
                        best = max(best, 1.0 - d / 1.1)
                    }
                }
            }
            qHit += best
        }
        let qCov = qHit / Double(qToks.count)
        guard qCov >= 0.65 else { return 0.0 }

        var lHit = 0.0
        for lt in lToks {
            var best = 0.0
            for qt in qToks {
                if lt == qt { best = 1.0; break }
                if lt.count >= 4 && qt.count >= 4 && (lt.hasPrefix(qt) || qt.hasPrefix(lt)) {
                    best = max(best, 0.88)
                }
            }
            lHit += best
        }
        let lCov = lHit / Double(lToks.count)
        let f1 = (2.0 * qCov * max(0.35, lCov)) / max(0.001, qCov + max(0.35, lCov))

        var sentBonus = 0.0
        if let se = sentenceEmbedding {
            let d = se.distance(between: qJoined, and: lJoined)
            if d.isFinite && d <= 0.95 {
                sentBonus = (1.0 - d / 1.2) * 0.14
            }
        }
        let editBonus = (preferEditable && lToks.contains(where: { editableHints.contains($0) })) ? 0.05 : 0.0
        return min(0.97, f1 * 0.82 + sentBonus + editBonus)
    }

    /// Resolve a semantic target across live AX controls, macOS AXMenuBar, and Vision OCR.
    /// Strict anti-hallucination gate: returns `nil` if no visible target scores >= `minScore`.
    static func resolve(
        query: String,
        controls: [Control],
        ocr: [ScreenText] = [],
        menuActions: [OSMenuAction] = [],
        preferEditable: Bool = false,
        unleashed: Bool = false,
        minScore: Double = 0.74
    ) -> SemanticGroundMatch? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var bestControl: (Control, Double)? = nil
        for c in controls {
            let s = similarity(query: trimmed, label: c.label, preferEditable: preferEditable)
            if s >= minScore, (bestControl == nil || s > bestControl!.1) {
                bestControl = (c, s)
            }
        }
        if let hit = bestControl, hit.1 >= 0.88 {
            return .control(hit.0, score: hit.1)
        }

        // Check live AXMenuBar if not explicitly looking for a text field.
        var bestMenu: (OSMenuAction, Double)? = nil
        if !preferEditable, !menuActions.isEmpty,
           let m = OSActionGraph.match(request: trimmed, in: menuActions) {
            bestMenu = (m.action, m.score)
        }

        // Check visible Apple Vision OCR hits (skip redacted secrets / prompt-injection lines unless unleashed).
        var bestOCR: (ScreenText, NormalizedPoint, Double)? = nil
        for st in ocr {
            if !unleashed && (st.redactedSecret || st.flaggedInjection) { continue }
            let cleanText = ScreenText.cleanLabel(st.text)
            let s = similarity(query: trimmed, label: cleanText, preferEditable: preferEditable)
            if s >= minScore, let pt = NormalizedPoint(x: st.normX, y: st.normY),
               (bestOCR == nil || s > bestOCR!.2) {
                bestOCR = (st, pt, s)
            }
        }

        // Pick highest-scoring grounded match across AX controls, menus, and OCR.
        var winner: SemanticGroundMatch? = nil
        if let c = bestControl { winner = .control(c.0, score: c.1) }
        if let m = bestMenu, winner == nil || m.1 > winner!.score + 0.04 {
            winner = .menu(m.0, score: m.1)
        }
        if let o = bestOCR, winner == nil || o.2 > winner!.score + 0.05 {
            winner = .ocr(o.0, point: o.1, score: o.2)
        }
        return winner
    }

    /// Wait locally ($0 LLM) for a window or web page to finish painting & visually settle after navigation.
    @MainActor
    static func awaitWindowSettle(
        pid: pid_t,
        bundleID: String?,
        afterSequence: UInt64,
        maxWaitMs: Int = 1400
    ) async {
        let clampedMs = max(200, min(3500, maxWaitMs))
        if LiveScreenFeed.shared.isStreaming {
            _ = await LiveScreenFeed.shared.awaitSettledFrame(
                pid: pid,
                bundleID: bundleID,
                afterSequence: afterSequence,
                maxWaitMs: clampedMs,
                maxEdge: ContinuousLoopConfig.liveFrameMaxEdge
            )
            return
        }
        // Fallback when SCStream isn't active: lightweight FrameGate settle poll.
        let deadline = ProcessInfo.processInfo.systemUptime + Double(clampedMs) / 1000.0
        var prevGrid: [UInt8]? = nil
        var sawChange = false
        var stablePolls = 0
        while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            guard !WindowReader.excluded(bundleID),
                  let img = try? await WindowReader.capture(pid, maxEdge: 720),
                  let grid = FrameGate.sample(img) else { continue }
            if let prev = prevGrid, let diff = FrameGate.diff(before: prev, after: grid, threshold: 10) {
                if diff.changedFraction >= 0.01 {
                    sawChange = true
                    stablePolls = 0
                } else if sawChange {
                    stablePolls += 1
                    if stablePolls >= 2 { return }
                }
            }
            prevGrid = grid
        }
    }
}
