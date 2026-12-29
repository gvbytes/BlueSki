import AppKit
import CoreGraphics
import SwiftUI

/// Live execution phase displayed in BlueSki's click-through Real-Time Execution HUD.
enum LiveHUDPhase: String, Equatable, Sendable {
    case watching = "WATCHING"
    case thinking = "THINKING"
    case acting = "ACTING"
    case paused = "PAUSED"
    case done = "DONE"
    case error = "ISSUE"

    var color: Color {
        switch self {
        case .watching: return Color(red: 0.25, green: 0.85, blue: 0.96)
        case .thinking: return Color(red: 0.58, green: 0.65, blue: 1.0)
        case .acting: return Color(red: 0.28, green: 0.92, blue: 0.64)
        case .paused: return Color(red: 1.0, green: 0.72, blue: 0.26)
        case .done: return Color(red: 0.30, green: 0.92, blue: 0.62)
        case .error: return Color(red: 1.0, green: 0.42, blue: 0.42)
        }
    }
}

@MainActor final class LiveHUDModel: ObservableObject {
    @Published var phase: LiveHUDPhase = .thinking
    @Published var engineBadge: String = ""
    @Published var headline: String = ""
    @Published var detail: String = ""
    @Published var stepNumber: Int = 0
    @Published var continuousMode: Bool = false
    @Published var timingLine: String = ""
}

private struct LiveExecutionHUDView: View {
    @ObservedObject var model: LiveHUDModel

    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(model.phase.color)
                .frame(width: 8, height: 8)
                .shadow(color: model.phase.color.opacity(0.75), radius: 4)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(model.continuousMode ? "LIVE · \(model.phase.rawValue)" : model.phase.rawValue)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(model.phase.color)
                    if model.stepNumber > 0 {
                        Text("#\(model.stepNumber)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    if !model.engineBadge.isEmpty {
                        Text(model.engineBadge)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    if !model.timingLine.isEmpty {
                        Text("· \(model.timingLine)")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.48))
                            .lineLimit(1)
                    }
                }
                Text(model.headline.isEmpty ? "Working…" : model.headline)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)
                if !model.detail.isEmpty {
                    Text(model.detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.60))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minWidth: 260, maxWidth: 440, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.88))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(model.phase.color.opacity(0.36), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }
}

/// Click-through (`ignoresMouseEvents = true`), non-focus-stealing Real-Time Live Execution HUD.
/// Streams live step progress, visual change detection, and millisecond obs/brain/act timing on screen
/// without ever blocking clicks or popping open the big text drawer.
@MainActor final class LiveExecutionHUD {
    static let shared = LiveExecutionHUD()

    private let model = LiveHUDModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    var suppressed = false

    private init() {}

    private var canShowUI: Bool {
        !suppressed
            && ProcessInfo.processInfo.environment["BLUESKI_HEADLESS_TEST"] != "1"
            && ProcessInfo.processInfo.environment["CI"] == nil
            && NSApp != nil
            && NSApp.delegate != nil
    }

    func update(
        phase: LiveHUDPhase,
        engine: String? = nil,
        headline: String,
        detail: String = "",
        step: Int = 0,
        continuous: Bool = false,
        obsMs: Int? = nil,
        brainMs: Int? = nil,
        actMs: Int? = nil,
        anchorWindowTopLeft: CGRect? = nil,
        autoHideAfter: TimeInterval? = nil
    ) {
        hideTask?.cancel()
        hideTask = nil

        model.phase = phase
        if let engine { model.engineBadge = engine }
        model.headline = String(headline.prefix(72))
        model.detail = String(detail.prefix(84))
        model.stepNumber = step
        model.continuousMode = continuous

        var timings: [String] = []
        if let obsMs, obsMs > 0 { timings.append("obs \(obsMs)ms") }
        if let brainMs, brainMs > 0 { timings.append("brain \(brainMs)ms") }
        if let actMs, actMs > 0 { timings.append("act \(actMs)ms") }
        model.timingLine = timings.joined(separator: " ")

        guard canShowUI else { return }
        ensurePanel()
        positionPanel(anchorWindowTopLeft: anchorWindowTopLeft)
        panel?.orderFrontRegardless()

        if let delay = autoHideAfter, delay > 0 {
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        if panel != nil { return }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.isMovable = false
        let host = NSHostingView(rootView: LiveExecutionHUDView(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        p.contentView = host
        panel = p
    }

    private func positionPanel(anchorWindowTopLeft: CGRect?) {
        guard let p = panel else { return }
        let size = p.contentView?.fittingSize ?? NSSize(width: 360, height: 50)
        let w = min(440, max(260, size.width))
        let h = max(40, size.height)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? (screen?.frame.maxY ?? 900)
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = vis.midX - w / 2.0
        var y = vis.maxY - h - 10.0

        if let winTL = anchorWindowTopLeft, winTL.width > 120, winTL.height > 120 {
            // Convert top-left CG window rect to bottom-left AppKit screen coordinates.
            let winTopAppKit = primaryMaxY - winTL.minY
            x = winTL.midX - w / 2.0
            y = min(vis.maxY - h - 8.0, winTopAppKit - h - 12.0)
        }

        // Clamp cleanly inside visible screen bounds so it never clips off edges.
        x = max(vis.minX + 8.0, min(vis.maxX - w - 8.0, x))
        y = max(vis.minY + 8.0, min(vis.maxY - h - 8.0, y))
        p.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }
}
