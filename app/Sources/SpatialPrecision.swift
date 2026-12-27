import CoreGraphics
import Foundation

/// A single exact normalized vertex/landmark rendered on the annotated image so the model can snap
/// subsequent strokes directly onto previously drawn corners and endpoints with zero visual guesswork.
struct SpatialVertexPin: Equatable, Sendable {
    let point: NormalizedPoint
    let tag: String
}

/// One executed canvas/spatial gesture recorded with exact 0..1000 normalized coordinates.
struct SpatialAnchorRecord: Equatable, Sendable {
    let index: Int
    let kind: String   // "drag" or "path"
    let points: [NormalizedPoint]

    var minX: Int { points.map(\.x).min() ?? 0 }
    var maxX: Int { points.map(\.x).max() ?? 0 }
    var minY: Int { points.map(\.y).min() ?? 0 }
    var maxY: Int { points.map(\.y).max() ?? 0 }
    var midX: Int { (minX + maxX) / 2 }
    var midY: Int { (minY + maxY) / 2 }

    /// Derived exact geometric landmarks (corners + midpoints for bounding shapes, exact endpoints for lines/paths).
    var keyLandmarks: [(label: String, point: NormalizedPoint)] {
        guard let first = points.first, let last = points.last else { return [] }
        if points.count == 2 {
            let dx = abs(last.x - first.x)
            let dy = abs(last.y - first.y)
            if dx >= 25 && dy >= 25 {
                // 2D span (could be rectangle, oval, diamond, or diagonal line):
                // expose exact start/end plus bounding corners and edge midpoints.
                return [
                    ("TL", NormalizedPoint(x: minX, y: minY)!),
                    ("TR", NormalizedPoint(x: maxX, y: minY)!),
                    ("BL", NormalizedPoint(x: minX, y: maxY)!),
                    ("BR", NormalizedPoint(x: maxX, y: maxY)!),
                    ("topMid", NormalizedPoint(x: midX, y: minY)!),
                    ("botMid", NormalizedPoint(x: midX, y: maxY)!)
                ]
            }
            return [
                ("start", first),
                ("end", last),
                ("mid", NormalizedPoint(x: midX, y: midY)!)
            ]
        }
        var out: [(String, NormalizedPoint)] = [("start", first)]
        if points.count >= 3 {
            for i in 1..<(points.count - 1) {
                out.append(("v\(i)", points[i]))
            }
        }
        out.append(("end", last))
        return out
    }

    var summaryLine: String {
        let chain = points.map(\.formatted).joined(separator: "->")
        let lm = keyLandmarks.map { "\($0.label)(\($0.point.formatted))" }.joined(separator: " ")
        return "#\(index) \(kind) \(chain) | \(lm)"
    }
}

/// Pure geometric spatial-anchor memory for the active window/task (zero hardcoded apps or shapes).
/// Records exact 0..1000 coordinates of every executed drag/path stroke so subsequent strokes connect
/// mathematically onto real corners, midpoints, and baselines instead of eyeballing blank canvas space.
final class SpatialAnchorLedger: @unchecked Sendable {
    static let shared = SpatialAnchorLedger()

    private let lock = NSLock()
    private var boundWindowID: CGWindowID = 0
    private var boundURL: String = ""
    private var records: [SpatialAnchorRecord] = []
    private let maxRecords = 14

    init() {}

    func reset() {
        lock.withLock {
            boundWindowID = 0
            boundURL = ""
            records.removeAll(keepingCapacity: false)
        }
    }

    /// Clear anchors automatically when switching to a different window or navigating to a different URL.
    func bindContext(windowID: CGWindowID?, url: String = "") {
        let wid = windowID ?? 0
        lock.withLock {
            if (wid != 0 && boundWindowID != 0 && wid != boundWindowID)
                || (!url.isEmpty && !boundURL.isEmpty && url != boundURL) {
                records.removeAll(keepingCapacity: false)
            }
            if wid != 0 { boundWindowID = wid }
            if !url.isEmpty { boundURL = url }
        }
    }

    func recordDrag(from: NormalizedPoint, to: NormalizedPoint, windowID: CGWindowID? = nil, url: String = "") {
        recordStroke(kind: "drag", points: [from, to], windowID: windowID, url: url)
    }

    func recordPath(points: [NormalizedPoint], windowID: CGWindowID? = nil, url: String = "") {
        guard points.count >= 2 else { return }
        recordStroke(kind: "path", points: points, windowID: windowID, url: url)
    }

    private func recordStroke(kind: String, points: [NormalizedPoint], windowID: CGWindowID?, url: String) {
        bindContext(windowID: windowID, url: url)
        lock.withLock {
            let nextIdx = (records.last?.index ?? 0) + 1
            records.append(SpatialAnchorRecord(index: nextIdx, kind: kind, points: points))
            if records.count > maxRecords {
                records.removeFirst(records.count - maxRecords)
            }
        }
    }

    var count: Int {
        lock.withLock { records.count }
    }

    /// Deduplicated visual vertex pins from recent strokes rendered onto the next annotated screenshot.
    func visualPins(maxPins: Int = 12) -> [SpatialVertexPin] {
        lock.withLock {
            guard !records.isEmpty else { return [] }
            var pins: [SpatialVertexPin] = []
            var seenBuckets = Set<String>()
            for rec in records.suffix(5).reversed() {
                for lm in rec.keyLandmarks {
                    let bucket = "\(lm.point.x / 18),\(lm.point.y / 18)"
                    guard seenBuckets.insert(bucket).inserted else { continue }
                    pins.append(SpatialVertexPin(point: lm.point, tag: lm.point.formatted))
                    if pins.count >= maxPins { return pins }
                }
            }
            return pins
        }
    }

    /// Compact structured coordinate ledger injected into the model's prompt so it can reuse exact vertices.
    func promptBlock() -> String? {
        lock.withLock {
            guard !records.isEmpty else { return nil }
            let lines = records.suffix(8).map(\.summaryLine)
            return "spatial_anchors (exact 0..1000 coords of strokes already drawn — reuse these vertices to align seamlessly):\n"
                + lines.joined(separator: "\n")
        }
    }

    /// Parse multi-point polyline/path syntax: `"x1,y1->x2,y2->x3,y3[|shift|alt|cmd]"`.
    /// Requires 2...16 valid 0..1000 normalized points.
    static func parsePathSpec(_ raw: String) -> (points: [NormalizedPoint], modifiers: [String])? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 400 else { return nil }
        let modSplit = trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let coordPart = String(modSplit[0]).trimmingCharacters(in: .whitespaces)
        let rawSegments = coordPart.components(separatedBy: "->")
        guard rawSegments.count >= 2, rawSegments.count <= 16 else { return nil }
        var pts: [NormalizedPoint] = []
        for seg in rawSegments {
            guard let np = NormalizedPoint.parse(seg) else { return nil }
            pts.append(np)
        }
        var mods: [String] = []
        if modSplit.count == 2 {
            let allowed: Set<String> = ["shift", "alt", "cmd", "ctrl"]
            let rawMods = String(modSplit[1]).lowercased()
                .replacingOccurrences(of: "option", with: "alt")
                .replacingOccurrences(of: "command", with: "cmd")
                .split(whereSeparator: { $0 == "+" || $0 == "," || $0.isWhitespace })
                .map(String.init)
            for m in rawMods where !m.isEmpty {
                guard allowed.contains(m) else { return nil }
                if !mods.contains(m) { mods.append(m) }
            }
        }
        return (pts, mods)
    }

    /// Estimate mean luminance (0.0 = pure black, 1.0 = pure white) from a CGImage so the visual grid
    /// automatically switches between dark-ink-on-light-canvas and cyan-on-dark-canvas contrast.
    static func estimateMeanLuminance(_ image: CGImage) -> Double {
        let w = 24, h = 16
        var gray = [UInt8](repeating: 128, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0.5
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sum = gray.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(gray.count * 255)
    }
}
