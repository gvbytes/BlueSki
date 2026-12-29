import AppKit
import CoreGraphics
import Foundation

private final class ThoughtHUDThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    private var lastUpdateAt: TimeInterval = 0

    func append(_ chunk: String) -> String? {
        lock.withLock {
            buffer.append(chunk)
            if buffer.count > 220 {
                buffer = String(buffer.suffix(220))
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastUpdateAt >= 0.14 else { return nil }
            lastUpdateAt = now
            let cleaned = buffer.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : String(cleaned.suffix(76))
        }
    }
}

private final class ACPHandoffBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingSummary: String?

    func store(_ summary: String) {
        lock.withLock { pendingSummary = summary }
    }

    func consume() -> String? {
        lock.withLock {
            let out = pendingSummary
            pendingSummary = nil
            return out
        }
    }
}

/// Configuration & provider routing for BlueSki's continuous fast execution loop.
enum ContinuousLoopConfig {
    static let defaultKey = "continuousFastLoop"
    static let speechChunksKey = "continuousSpeechChunks"
    static let maxTicksPerGoal = 200
    static let defaultQuietPeriodMs: Int64 = 25
    static let liveFrameMaxEdge: CGFloat = 1280
    static let fastVisualFrameMaxEdge: CGFloat = 768
    static let liveFrameFPS: Int = 12

    /// Zero-hardcoding DOM-first vision policy: skips uploading heavy screenshots when macOS Accessibility
    /// already exposes a rich interactive control tree, while immediately attaching adaptive-resolution frames
    /// whenever visual inspection, sparse/canvas UI, failures, or explicit `screenshot` requests occur.
    static func shouldAttachImage(
        backend: Backend,
        controlCount: Int,
        isContinuous: Bool,
        isReadOnlyQuestion: Bool,
        needsDetail: Bool,
        isLocateQuery: Bool,
        explicitScreenshotRequested: Bool,
        hasRetryCrosshair: Bool,
        hadFailureOrStall: Bool
    ) -> Bool {
        if explicitScreenshotRequested || hasRetryCrosshair || isContinuous || isReadOnlyQuestion || needsDetail || isLocateQuery || hadFailureOrStall {
            return true
        }
        if backend == .antigravity && controlCount >= 6 {
            return false
        }
        return true
    }

    static func adaptiveFrameMaxEdge(
        backend: Backend,
        isContinuous: Bool,
        needsDetail: Bool
    ) -> CGFloat {
        if needsDetail { return liveFrameMaxEdge }
        if isContinuous { return ReactiveAutopilot.fastContinuousMaxEdge }
        if backend == .antigravity { return fastVisualFrameMaxEdge }
        return liveFrameMaxEdge
    }

    /// Bound conversation history and strip stale images so HTTP/SSE loops never re-upload old frames.
    static func compactImageHistory(
        _ history: [ModelConfig.LoopMessage],
        maxMessages: Int = 12,
        keepImages: Int = 2
    ) -> [ModelConfig.LoopMessage] {
        var bounded = history
        if bounded.count > maxMessages, let first = bounded.first {
            bounded = [first] + bounded.suffix(max(1, maxMessages - 3))
        }
        var kept = 0
        for idx in bounded.indices.reversed() where bounded[idx].image != nil {
            if kept < keepImages {
                kept += 1
            } else {
                let m = bounded[idx]
                bounded[idx] = ModelConfig.LoopMessage(role: m.role, text: m.text, image: nil)
            }
        }
        return bounded
    }

    static func enabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: defaultKey) != nil {
            return defaults.bool(forKey: defaultKey)
        }
        return true
    }

    static func speechChunkingEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: speechChunksKey) != nil {
            return defaults.bool(forKey: speechChunksKey)
        }
        return true
    }

    /// Backends capable of low-latency continuous line-DSL streaming with persistent sockets / prefix caching.
    static func supportsLineLoop(_ config: ModelConfig) -> Bool {
        guard config.ready else { return false }
        switch config.backend {
        case .openAI:
            return !config.usesOpenAIRealtime
        case .openRouter, .local, .antigravity:
            return true
        case .gemini:
            // Standard Gemini REST models run SSE with thinkingBudget=0 cleanly; Gemini Live WebSocket models
            // still use native Bidi/Interactions tool sessions unless live mode is turned off.
            return !config.usesGeminiLive || !GeminiLiveWire.isInteractionsModel(config.effectiveModel)
        case .codexCLI, .claudeCode, .apple:
            return false
        }
    }

    /// Format compact per-tick delta context containing ONLY changed state + timestamp + speech chunk.
    static func buildTickPrompt(
        tick: Int,
        appName: String,
        bundleID: String?,
        windowTitle: String,
        browserURL: String?,
        frame: CapturedFrame?,
        controlsEvidence: String?,
        userTextDelta: String?,
        executionFeedback: String?,
        pointerNorm: NormalizedPoint?,
        asrUncertainty: String? = nil
    ) -> String {
        var lines: [String] = []
        lines.append("[tick \(tick)] app=\(appName)\(windowTitle.isEmpty ? "" : " | title=\(windowTitle.prefix(90))")")
        if let browserURL, !browserURL.isEmpty {
            lines.append("url=\(browserURL.prefix(160))")
        }
        if let pointerNorm {
            lines.append("pointer=\(pointerNorm.formatted)")
        }
        if let frame {
            lines.append("frame_ts=\(frame.enqueuedUptimeMs) seq=\(frame.sequence) delta=\(frame.change.summary)")
        } else {
            lines.append("frame=none (privacy or capture unavailable)")
        }
        if let executionFeedback, !executionFeedback.isEmpty {
            lines.append("last_result: \(executionFeedback)")
        }
        if let controlsEvidence, !controlsEvidence.isEmpty {
            lines.append("controls:\n\(controlsEvidence)")
        }
        if let userTextDelta, !userTextDelta.isEmpty {
            lines.append("user_speech: \(userTextDelta)")
        }
        if let asrUncertainty, !asrUncertainty.isEmpty {
            lines.append("asr_hints: \(asrUncertainty)")
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor extension Session {
    static var continuousFastLoop: Bool {
        ContinuousLoopConfig.enabled()
    }

    static var continuousSpeechChunks: Bool {
        ContinuousLoopConfig.speechChunkingEnabled()
    }

    /// Ensure background ScreenCaptureKit `LiveScreenFeed` is streaming the current safe target window.
    func refreshLiveScreenFeedIfAllowed() {
        guard CGPreflightScreenCaptureAccess(), visionEnabled, let app = target, app.isActive || executionMode == .background else {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        guard !privateSession, !WindowReader.excluded(app.bundleIdentifier) else {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        if !trusted || !canShareWindow(app) {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        LiveScreenFeed.shared.setPrivacyPaused(false)
        let pid = app.processIdentifier
        let bid = app.bundleIdentifier
        Task.detached(priority: .utility) {
            await LiveScreenFeed.shared.start(pid: pid, bundleID: bid, maxEdge: ContinuousLoopConfig.liveFrameMaxEdge, fps: ContinuousLoopConfig.liveFrameFPS)
        }
    }

    /// Continuous real-time fast loop:
    /// 1) Continuously captures changed-only frames via `SCStream` (`LiveScreenFeed`), merging static frames.
    /// 2) Sends ONLY newest frame + incremental delta over one persistent zero-reasoning cached connection.
    /// 3) Executes streamed short command lines (`move`, `click`, `type`, `scroll`, `sleep`, `confirm`, `ink`, `done`) the millisecond each `\n` arrives.
    func runContinuousGoal(overrideConfig: ModelConfig? = nil, allowMotorEscalation: Bool = false) {
        guard let task = goal else { return }
        let modeSnapshot = executionMode
        let configSnapshot = overrideConfig ?? provider
        let isMotorOverride = overrideConfig != nil
        let token = generation
        let engineLabel = isMotorOverride ? "Motor · \(configSnapshot.backend.rawValue)" : configSnapshot.backend.rawValue
        let isContinuousSession = !task.pausedQuestionMode && (self.forceContinuousLoop || ReactiveAutopilot.isContinuousTask(task.request))
        let needsVisualDetail = VisualIntent.needsDetail(task.request)
        let activeFrameMaxEdge: CGFloat = ContinuousLoopConfig.adaptiveFrameMaxEdge(
            backend: configSnapshot.backend,
            isContinuous: isContinuousSession,
            needsDetail: needsVisualDetail
        )
        let tRunStart = ProcessInfo.processInfo.systemUptime
        var promptCacheKey = "blueski-loop-" + UUID().uuidString
        let defaultDeadlineSeconds: TimeInterval = isContinuousSession ? 600.0 : 120.0
        let deadlineSeconds: TimeInterval = max(15.0, self.cliMaxSeconds ?? defaultDeadlineSeconds)
        let actionDeadline = tRunStart + deadlineSeconds
        let maxTicks = max(1, self.cliMaxTicks ?? ContinuousLoopConfig.maxTicksPerGoal)

        busy = true
        status = "\(engineLabel) · continuous loop…"
        if handsFree { resumeVoice(interrupt: true) }

        if configSnapshot.backend == .openAI {
            OpenAIResponsesSocket.shared.resetChain()
        } else if configSnapshot.backend == .antigravity {
            // Start each distinct goal on a clean pre-warmed standby ACP session (0 ms setup).
            HarnessRuntime.shared.startFreshACPTaskSession()
        }

        final class LoopRuntimeState: @unchecked Sendable {
            var guardState = InputGuard()
            let ledger = ActionFeedbackLedger(recentLimit: 8)
            let compactor = ContinuousMemoryCompactor()
            let cadence = ObservationCadence()
            var loopBreaker = LoopBreaker()
            var commandSpendUSD: Double = 0
            var nextSpendCheckpointUSD = SpendingGuard.firstCommandCheckpointUSD
            var lastClickSnapped = false
            var lastClickOnControl: Bool? = nil
            var lastActionSig = ""
            var lastActionFailed = false
            var lastActionState: StateFingerprint? = nil
            var lastOfferedLedgerVersion = 0
            var lastInjectedSeq: UInt64 = 0
            var lastSentFrameSeq: UInt64 = 0
            var lastClickPoint: NormalizedPoint? = nil
            var retryCrosshairPoint: NormalizedPoint? = nil
            var didClickThisTick = false
            var clickedBeforeFrameSeq: UInt64 = 0
            var totalObserveMs = 0
            var totalInferMs = 0
            var totalDispatchMs = 0
            var totalSettleMs = 0
            var totalActions = 0
            var actionSeq = 0
            var actionReceipts: [ActionExecutionReceipt] = []
            var rounds = 0
            var sawPixelChange = false
            var hadFailures = false
            var hadApprovalPause = false
            var userTookOver = false
            var lastOpenedApp: String? = nil
            var finalReply = ""
            var consecutiveNoops = 0
            var history: [ModelConfig.LoopMessage] = []
            var compiledSteps: [ReflexStep] = []
            var compiledSkillSteps: [CompiledSkillStep] = []
            var pendingRecalledFrame: (image: CGImage, note: String)? = nil
            var reflexEligible = false
            var escalationReason: String? = nil
            var metacognition = MetacognitiveThinkingState(mode: ThinkingMode.selected)
            var lastObsMs = 0
            var lastBrainMs = 0
            var lastActMs = 0
            var lastActionHeadline = ""
            var forceScreenshotNextTick = false
            var modelEscalation = ModelEscalationTracker(maxEscalationsPerGoal: 3)
            let acpHandoffBox = ACPHandoffBox()
            var lastACPPrecompactWindow = -1
            var latestAppliedHandoff = ""
            var executedActionLog: [String] = []
            var hadWarmACPSession = false
            var lastTurnWasModelEscalated = false
        }

        let state = LoopRuntimeState()
        state.reflexEligible = task.reflexEligible
        state.compactor.reset(originalTask: task.request)
        InputAuthorityGate.shared.resetForNewSession()
        self.activeFeedbackLedger = state.ledger
        self.onActivateTakeoverTap?(true)

        run = Task {
            let initWatch = WindowWatch()
            defer {
                initWatch.stop()
                _ = HoldTracker.shared.releaseAll()
                self.onActivateTakeoverTap?(false)
                if self.activeFeedbackLedger === state.ledger {
                    self.activeFeedbackLedger = nil
                }
                if self.busy == false && self.goal == nil {
                    LiveExecutionHUD.shared.hide()
                }
            }

            do {
                guard let app = self.target, (modeSnapshot == .background || app.isActive) else {
                    throw AgentError.noWindow
                }
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(root, 0.12)
                enableEnhancedAccessibility(root, bundleID: app.bundleIdentifier)
                let win = attr(root, "AXFocusedWindow") as AXUIElement?
                let initialPage = win.map { BrowserContext.inspect(app: app, window: $0) } ?? PageInfo(url: nil, host: nil, title: "")
                let initialTitle = win.flatMap { attr($0, "AXTitle") as String? } ?? ""

                // Pre-start continuous ScreenCaptureKit stream cleanly if privacy gates allow it.
                self.refreshLiveScreenFeedIfAllowed()
                // Zero-hardcoding metacognitive complexity gate (on-device neural model, strict 220 ms cap -> speculative 0-THINK).
                let initialThinking = await ThinkingPolicy.resolveInitial(request: task.request)
                state.metacognition = MetacognitiveThinkingState(mode: ThinkingMode.selected, initial: initialThinking)
                try? await Task.sleep(nanoseconds: 25_000_000)

                var pendingFeedback: String? = nil
                var latestViewForVerify = Observation(app: self.name, title: initialTitle, url: initialPage.url?.absoluteString ?? "")

                for tick in 0..<maxTicks {
                    guard token == self.generation, !Task.isCancelled else { return }
                    guard ProcessInfo.processInfo.systemUptime < actionDeadline else {
                        self.endGoal("Loop timed out safely after \(Int(deadlineSeconds))s.", badge: .needsAttention)
                        return
                    }

                    self.refresh()
                    guard let curApp = self.target, (modeSnapshot == .background || curApp.isActive) else {
                        throw AgentError.noWindow
                    }
                    let curPID = curApp.processIdentifier
                    let curBID = curApp.bundleIdentifier
                    let curWinID = WindowReader.firstWindow(curPID)

                    // Shared FastStreamItem executor used by BOTH Turn-1 Speculative Draft promotion and live streaming ticks.
                    var stepResults: [String] = []
                    var shouldContinueLoop = true
                    var finishedGoal = false
                    var tickEmittedCommands = 0
                    var requestedWatchChangeMs: Int? = nil
                    var pendingInspectCrop: (region: InspectRegion, image: CGImage)? = nil
                    var curWinForTick: AXUIElement? = nil
                    var curFrameForTick: CapturedFrame? = nil

                    @MainActor
                    func executeLoopItem(_ item: FastStreamItem, isReadOnlyQuestion: Bool) async -> Bool {
                        if modeSnapshot == .drive && tickEmittedCommands > 0 {
                            do {
                                try await state.guardState.awaitTakeoverOrSettle()
                            } catch {
                                state.userTookOver = true
                                shouldContinueLoop = false
                                return false
                            }
                        }

                        switch item {
                        case .noop:
                            return true

                        case .say(let msg):
                            if !msg.isEmpty {
                                self.status = String(msg.prefix(120))
                            }
                            return true

                        case .done(let summary):
                            _ = HoldTracker.shared.releaseAll()
                            if isContinuousSession && tickEmittedCommands > 0 && !ReactiveAutopilot.isTerminalCompletion(summary) {
                                // Prevent continuous/turn-based tasks (e.g. live games) from halting after move #1!
                                requestedWatchChangeMs = ReactiveAutopilot.defaultWatchTimeoutMs
                                return false
                            }
                            state.finalReply = summary
                            shouldContinueLoop = false
                            finishedGoal = true
                            return false

                        case .watchChange(let timeoutMs):
                            requestedWatchChangeMs = timeoutMs
                            return false

                        case .recallFrame(let secondsAgo):
                            guard !self.privateSession, self.visionEnabled, self.canShareWindow(curApp) else {
                                stepResults.append("Episodic recall unavailable (vision or privacy paused).")
                                return true
                            }
                            let recalled: EpisodicKeyframe? = if let secs = secondsAgo {
                                EpisodicRingBuffer.shared.frame(secondsAgo: secs, pid: curPID)
                            } else {
                                EpisodicRingBuffer.shared.mostRecentTransient(pid: curPID)
                            }
                            if let kf = recalled {
                                let ago = max(0, Int((ProcessInfo.processInfo.systemUptime - kf.capturedAtUptime).rounded()))
                                let label = secondsAgo == nil ? "transient keyframe from ~\(ago)s ago" : "keyframe from ~\(ago)s ago"
                                state.pendingRecalledFrame = (kf.image, "Recalled RAM episodic \(label) (\(kf.change.summary)). Inspect it and answer or act accordingly.")
                                stepResults.append("Recalled \(label) from local 30s ring buffer")
                                return false
                            }
                            stepResults.append("No matching past keyframe in local 30s episodic ring buffer.")
                            return true

                        case .releaseAll:
                            let released = HoldTracker.shared.releaseAll()
                            let num = state.ledger.begin(label: "release")
                            state.ledger.finish(number: num, stage: .completed, detail: "released \(released)")
                            stepResults.append("Released \(released) held controls")
                            return true

                        case .thinkDeep(let reason):
                            if allowMotorEscalation && isMotorOverride {
                                state.escalationReason = reason.isEmpty ? "Needs deep reasoning." : reason
                                shouldContinueLoop = false
                                return false
                            }
                            if state.metacognition.recordModelSelfEscalation(reason: reason) {
                                let note = reason.isEmpty ? "Deep Thinking unlocked — solve accurately now." : "Deep Thinking unlocked (\(reason)) — solve accurately now."
                                stepResults.append(note)
                                self.status = "\(engineLabel) · Deep Thinking unlocked…"
                                return false
                            }
                            return true

                        case .escalate(let reason):
                            if allowMotorEscalation && isMotorOverride {
                                state.escalationReason = reason.isEmpty ? "Needs deep reasoning." : reason
                                shouldContinueLoop = false
                                return false
                            }
                            return true

                        case .awaitSettle(let timeoutMs):
                            self.refresh()
                            let settlePID = self.target?.processIdentifier ?? curPID
                            let settleBID = self.target?.bundleIdentifier ?? curBID
                            self.status = "Settling view…"
                            await SemanticGrounder.awaitWindowSettle(
                                pid: settlePID,
                                bundleID: settleBID,
                                afterSequence: state.lastInjectedSeq,
                                maxWaitMs: timeoutMs
                            )
                            self.refresh()
                            self.windowCache = nil
                            state.compiledSkillSteps.append(CompiledSkillStep(kind: .awaitSettle, target: "\(timeoutMs)"))
                            stepResults.append("View settled")
                            return true

                        case .menuSemantic(let query):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped menu '\(query)'.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "menu \(query.prefix(32))", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            self.refresh()
                            guard let activeApp = self.target, (modeSnapshot == .background || activeApp.isActive) else {
                                stepResults.append("No active app for menu '\(query)'.")
                                return false
                            }
                            let menuItems = OSActionGraph.harvestMenuActions(
                                pid: activeApp.processIdentifier,
                                bundleID: activeApp.bundleIdentifier,
                                unleashed: self.unleashed
                            )
                            guard let hit = OSActionGraph.match(request: query, in: menuItems) else {
                                stepResults.append("Menu '\(query)' not found in \(self.name) menu bar.")
                                return false
                            }
                            if hit.action.requiresConfirmation && !self.unleashed {
                                state.hadApprovalPause = true
                                state.reflexEligible = false
                                _ = self.prepare("Sensitive menu action · Run “\(hit.action.breadcrumb)” in \(self.name)?", sensitive: true) { [weak session = self] in
                                    guard OSActionGraph.performMenuAction(hit.action) else {
                                        throw ModelFailure(description: "Couldn't run \(hit.action.title).")
                                    }
                                    session?.windowCache = nil
                                    return "\(hit.action.title)."
                                }
                                shouldContinueLoop = false
                                return false
                            }
                            let mNum = state.ledger.begin(label: "menu \(hit.action.title)")
                            if OSActionGraph.performMenuAction(hit.action) {
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .menu, target: query))
                                self.windowCache = nil
                                state.ledger.finish(number: mNum, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                stepResults.append("Menu '\(hit.action.title)' executed")
                                return true
                            }
                            state.hadFailures = true
                            state.ledger.finish(number: mNum, stage: .notSent, failureCode: .unconfirmed)
                            stepResults.append("Menu '\(hit.action.title)' failed to trigger.")
                            return false

                        case .spotlight(let scope, let query, let autoSubmit):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped Spotlight '\(query)'.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "spotlight \(query.prefix(24))", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            let sNum = state.ledger.begin(label: "spotlight \(scope.rawValue) \(query.prefix(24))".trimmingCharacters(in: .whitespaces))
                            self.ownLaunch = true
                            let ok = await SpotlightDriver.run(scope: scope, query: query, autoSubmit: autoSubmit)
                            if ok && autoSubmit {
                                try? await Task.sleep(nanoseconds: 280_000_000)
                                self.refresh()
                                if let newApp = self.target {
                                    await SemanticGrounder.awaitWindowSettle(
                                        pid: newApp.processIdentifier,
                                        bundleID: newApp.bundleIdentifier,
                                        afterSequence: state.lastInjectedSeq,
                                        maxWaitMs: 850
                                    )
                                }
                            }
                            self.ownLaunch = false
                            self.refresh()
                            self.windowCache = nil
                            if ok {
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .spotlight, target: scope.rawValue, value: query))
                                state.ledger.finish(number: sNum, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                stepResults.append("Spotlight (\(scope.rawValue)) '\(query)' ran")
                                return true
                            }
                            state.hadFailures = true
                            state.ledger.finish(number: sNum, stage: .notSent, failureCode: .unconfirmed)
                            stepResults.append("Spotlight did not open (check ⌘ Space shortcut in System Settings).")
                            return false

                        case .clickSemantic(let label):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped click_label '\(label)'.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "click_label \(label.prefix(32))", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            self.refresh()
                            guard let activeApp = self.target, (modeSnapshot == .background || activeApp.isActive) else {
                                stepResults.append("No active app for click_label '\(label)'.")
                                return false
                            }
                            let aPID = activeApp.processIdentifier
                            let aBID = activeApp.bundleIdentifier
                            let aRoot = AXUIElementCreateApplication(aPID)
                            AXUIElementSetMessagingTimeout(aRoot, 0.14)
                            enableEnhancedAccessibility(aRoot, bundleID: aBID)
                            let aWin = attr(aRoot, "AXFocusedWindow") as AXUIElement?
                            let liveCtrls: [Control] = if let w = aWin {
                                await Task.detached(priority: .userInitiated) { scan(w) }.value
                            } else { [] }
                            let liveMenus = OSActionGraph.harvestMenuActions(pid: aPID, bundleID: aBID, unleashed: self.unleashed)
                            var liveOCR: [ScreenText] = []
                            var match = SemanticGrounder.resolve(
                                query: label,
                                controls: liveCtrls,
                                ocr: [],
                                menuActions: liveMenus,
                                unleashed: self.unleashed
                            )
                            if match == nil, self.visionEnabled, self.canShareWindow(activeApp), CGPreflightScreenCaptureAccess(),
                               let snapImg = try? await WindowReader.capture(aPID, maxEdge: 960) {
                                liveOCR = await Task.detached(priority: .userInitiated) {
                                    WindowReader.recognizeWithCoords(snapImg, detailed: false)
                                }.value
                                match = SemanticGrounder.resolve(
                                    query: label,
                                    controls: liveCtrls,
                                    ocr: liveOCR,
                                    menuActions: liveMenus,
                                    unleashed: self.unleashed
                                )
                            }
                            guard let grounded = match else {
                                let sampleLabels = liveCtrls.prefix(10).map(\.label).joined(separator: ", ")
                                stepResults.append("Semantic target '\(label)' not visible yet in \(self.name). Visible: [\(sampleLabels)]")
                                return false
                            }
                            self.controls = liveCtrls
                            switch grounded {
                            case .menu(let mAction, _):
                                if mAction.requiresConfirmation && !self.unleashed {
                                    state.hadApprovalPause = true
                                    _ = self.prepare("Run “\(mAction.breadcrumb)” in \(self.name)?", sensitive: true) { [weak session = self] in
                                        guard OSActionGraph.performMenuAction(mAction) else {
                                            throw ModelFailure(description: "Couldn't run \(mAction.title).")
                                        }
                                        session?.windowCache = nil
                                        return "\(mAction.title)."
                                    }
                                    shouldContinueLoop = false
                                    return false
                                }
                                let ok = OSActionGraph.performMenuAction(mAction)
                                if ok {
                                    tickEmittedCommands += 1
                                    state.totalActions += 1
                                    self.windowCache = nil
                                    stepResults.append("Clicked menu '\(mAction.title)'")
                                }
                                return ok

                            case .control(let ctrl, _):
                                guard let np = NormalizedPoint(x: ctrl.normX, y: ctrl.normY) else { return false }
                                let move = Decision(action: "click_xy", argument: np.formatted)
                                let obs = Observation(
                                    app: self.name,
                                    title: aWin.flatMap { attr($0, "AXTitle") as String? } ?? "",
                                    url: latestViewForVerify.url,
                                    labels: liveCtrls.map(\.label),
                                    controlCoords: liveCtrls.map { ($0.normX, $0.normY) },
                                    screenTexts: liveOCR
                                )
                                state.actionSeq += 1
                                let res = await self.performWithSafetyGate(
                                    .clickXY(np),
                                    move: move,
                                    userRequest: task.request,
                                    observed: obs,
                                    allowWebAreaTyping: true,
                                    receiptSeq: state.actionSeq
                                )
                                if self.pending != nil || res.receipt.pausedForConfirm {
                                    state.hadApprovalPause = true
                                    shouldContinueLoop = false
                                    return false
                                }
                                if res.ok {
                                    tickEmittedCommands += 1
                                    state.totalActions += 1
                                    state.compiledSkillSteps.append(CompiledSkillStep(kind: .clickLabel, target: label))
                                    state.lastClickPoint = np
                                    state.didClickThisTick = true
                                    state.clickedBeforeFrameSeq = state.lastSentFrameSeq
                                    LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                    stepResults.append("Clicked semantic '\(ctrl.label)'")
                                    return true
                                }
                                state.hadFailures = true
                                stepResults.append(res.receipt.receiptLine)
                                return false

                            case .ocr(let st, let np, _):
                                let move = Decision(action: "click_xy", argument: np.formatted)
                                let obs = Observation(
                                    app: self.name,
                                    title: aWin.flatMap { attr($0, "AXTitle") as String? } ?? "",
                                    url: latestViewForVerify.url,
                                    labels: liveCtrls.map(\.label),
                                    controlCoords: liveCtrls.map { ($0.normX, $0.normY) },
                                    screenTexts: liveOCR
                                )
                                state.actionSeq += 1
                                let res = await self.performWithSafetyGate(
                                    .clickXY(np),
                                    move: move,
                                    userRequest: task.request,
                                    observed: obs,
                                    allowWebAreaTyping: true,
                                    receiptSeq: state.actionSeq
                                )
                                if self.pending != nil || res.receipt.pausedForConfirm {
                                    state.hadApprovalPause = true
                                    shouldContinueLoop = false
                                    return false
                                }
                                if res.ok {
                                    tickEmittedCommands += 1
                                    state.totalActions += 1
                                    state.compiledSkillSteps.append(CompiledSkillStep(kind: .clickLabel, target: label))
                                    state.lastClickPoint = np
                                    state.didClickThisTick = true
                                    state.clickedBeforeFrameSeq = state.lastSentFrameSeq
                                    LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                    stepResults.append("Clicked OCR '\(st.text)'")
                                    return true
                                }
                                state.hadFailures = true
                                stepResults.append(res.receipt.receiptLine)
                                return false
                            }

                        case .typeIntoSemantic(let field, let text):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped type_into '\(field)'.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "type_into \(field.prefix(24))", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            self.refresh()
                            guard let activeApp = self.target, (modeSnapshot == .background || activeApp.isActive) else {
                                stepResults.append("No active app for type_into '\(field)'.")
                                return false
                            }
                            let aPID = activeApp.processIdentifier
                            let aRoot = AXUIElementCreateApplication(aPID)
                            AXUIElementSetMessagingTimeout(aRoot, 0.14)
                            enableEnhancedAccessibility(aRoot, bundleID: activeApp.bundleIdentifier)
                            let aWin = attr(aRoot, "AXFocusedWindow") as AXUIElement?
                            let liveCtrls: [Control] = if let w = aWin {
                                await Task.detached(priority: .userInitiated) { scan(w) }.value
                            } else { [] }
                            var liveOCR: [ScreenText] = []
                            var fieldMatch = SemanticGrounder.resolve(
                                query: field,
                                controls: liveCtrls,
                                ocr: [],
                                menuActions: [],
                                preferEditable: true,
                                unleashed: self.unleashed
                            )
                            if fieldMatch == nil, self.visionEnabled, self.canShareWindow(activeApp), CGPreflightScreenCaptureAccess(),
                               let snapImg = try? await WindowReader.capture(aPID, maxEdge: 960) {
                                liveOCR = await Task.detached(priority: .userInitiated) {
                                    WindowReader.recognizeWithCoords(snapImg, detailed: false)
                                }.value
                                fieldMatch = SemanticGrounder.resolve(
                                    query: field,
                                    controls: liveCtrls,
                                    ocr: liveOCR,
                                    menuActions: [],
                                    preferEditable: true,
                                    unleashed: self.unleashed
                                )
                            }
                            let targetPt: NormalizedPoint?
                            switch fieldMatch {
                            case .control(let c, _): targetPt = NormalizedPoint(x: c.normX, y: c.normY)
                            case .ocr(_, let np, _): targetPt = np
                            default: targetPt = nil
                            }
                            guard let pt = targetPt else {
                                stepResults.append("Field '\(field)' not visible yet in \(self.name).")
                                return false
                            }
                            let obs = Observation(
                                app: self.name,
                                title: aWin.flatMap { attr($0, "AXTitle") as String? } ?? "",
                                url: latestViewForVerify.url,
                                labels: liveCtrls.map(\.label),
                                controlCoords: liveCtrls.map { ($0.normX, $0.normY) },
                                screenTexts: liveOCR
                            )
                            state.actionSeq += 1
                            let clickRes = await self.performWithSafetyGate(
                                .clickXY(pt),
                                move: Decision(action: "click_xy", argument: pt.formatted),
                                userRequest: task.request,
                                observed: obs,
                                allowWebAreaTyping: true,
                                receiptSeq: state.actionSeq
                            )
                            guard clickRes.ok, self.pending == nil else {
                                if self.pending != nil { state.hadApprovalPause = true; shouldContinueLoop = false }
                                return false
                            }
                            try? await Task.sleep(nanoseconds: 55_000_000)
                            state.actionSeq += 1
                            let typeRes = await self.performWithSafetyGate(
                                .type(text),
                                move: Decision(action: "type", argument: text),
                                userRequest: task.request,
                                observed: obs,
                                allowWebAreaTyping: true,
                                receiptSeq: state.actionSeq
                            )
                            if self.pending != nil || typeRes.receipt.pausedForConfirm {
                                state.hadApprovalPause = true
                                shouldContinueLoop = false
                                return false
                            }
                            if typeRes.ok {
                                tickEmittedCommands += 2
                                state.totalActions += 2
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .typeInto, target: field, value: text))
                                TimeTravelUndoManager.shared.record(
                                    actionSignature: "type_into \(field)",
                                    appBundleID: activeApp.bundleIdentifier,
                                    windowTitle: obs.title,
                                    kind: .typedText(charCount: text.count, bundleID: activeApp.bundleIdentifier)
                                )
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                stepResults.append("Typed into '\(field)'")
                                return true
                            }
                            state.hadFailures = true
                            stepResults.append(typeRes.receipt.receiptLine)
                            return false

                        case .paste(let text):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped paste.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "paste (\(text.count) chars)", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            self.refresh()
                            guard let activeApp = self.target, (modeSnapshot == .background || activeApp.isActive) else {
                                stepResults.append("No active app for paste.")
                                return false
                            }
                            let pRoot = AXUIElementCreateApplication(activeApp.processIdentifier)
                            guard let pWin: AXUIElement = attr(pRoot, "AXFocusedWindow") else {
                                stepResults.append("No focused window for paste.")
                                return false
                            }
                            let pNum = state.ledger.begin(label: "paste (\(text.count) chars)", hasTyping: true)
                            let pasteTarget = InputTarget(pid: activeApp.processIdentifier, window: pWin, background: modeSnapshot == .background)
                            do {
                                let allowWeb = InputTarget.prefersWebAreaTyping(bundleID: activeApp.bundleIdentifier, name: self.name) || tickEmittedCommands > 0
                                let msg = try await pasteTarget.paste(text, allowWebArea: allowWeb)
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                state.guardState.noteOwnKeyboard()
                                state.ledger.finish(number: pNum, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                TimeTravelUndoManager.shared.record(
                                    actionSignature: "paste \(text.prefix(32))",
                                    appBundleID: activeApp.bundleIdentifier,
                                    windowTitle: latestViewForVerify.title,
                                    kind: .typedText(charCount: text.count, bundleID: activeApp.bundleIdentifier)
                                )
                                stepResults.append("\(msg) (\(text.count) chars)")
                                return true
                            } catch {
                                state.hadFailures = true
                                let code = ActionFailureCode.classify(error)
                                state.ledger.finish(number: pNum, stage: .notSent, failureCode: code, detail: error.localizedDescription)
                                stepResults.append("Paste failed: \(error.localizedDescription)")
                                return false
                            }

                        case .switchTab(let query):
                            guard modeSnapshot.allowsChanges else {
                                stepResults.append("Preview only; skipped switch_tab '\(query)'.")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "switch_tab \(query.prefix(28))", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            self.refresh()
                            guard let activeApp = self.target, (modeSnapshot == .background || activeApp.isActive) else {
                                stepResults.append("No active app for switch_tab '\(query)'.")
                                return false
                            }
                            let tRoot = AXUIElementCreateApplication(activeApp.processIdentifier)
                            let tWin: AXUIElement? = attr(tRoot, "AXFocusedWindow")
                            let tNum = state.ledger.begin(label: "switch_tab \(query.prefix(28))")
                            if let tWin, let activated = BrowserContext.activateTab(matching: query, in: tWin) {
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                self.windowCache = nil
                                state.ledger.finish(number: tNum, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 120)
                                stepResults.append("Switched to tab '\(activated)'")
                                return true
                            }
                            state.hadFailures = true
                            state.ledger.finish(number: tNum, stage: .notSent, failureCode: .unconfirmed)
                            stepResults.append("Tab matching '\(query)' not found in \(self.name).")
                            return false

                        case .waitFor(let label, let timeoutMs):
                            self.status = "Waiting for '\(label)'…"
                            let waitDeadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
                            var appeared = false
                            while ProcessInfo.processInfo.systemUptime < waitDeadline {
                                guard token == self.generation, !Task.isCancelled else { return false }
                                self.refresh()
                                if let appNow = self.target {
                                    let wRoot = AXUIElementCreateApplication(appNow.processIdentifier)
                                    if let wWin: AXUIElement = attr(wRoot, "AXFocusedWindow"),
                                       findControlFast(wWin, matching: label) != nil {
                                        appeared = true
                                        break
                                    }
                                }
                                try? await Task.sleep(nanoseconds: 80_000_000)
                            }
                            self.windowCache = nil
                            stepResults.append(appeared ? "Element '\(label)' appeared" : "Timed out waiting \(timeoutMs)ms for '\(label)'")
                            return appeared

                        case .requestScreenshot:
                            state.forceScreenshotNextTick = true
                            stepResults.append("Live screenshot requested for next turn")
                            return false

                        case .holdEdge(let control, let down, let normPt):
                            guard modeSnapshot.allowsChanges else {
                                state.ledger.recordUnsent(label: "\(down ? "down" : "up") \(control.displayName)", failureCode: .paused, detail: "preview mode")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "\(down ? "down" : "up") \(control.displayName)", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            let num = state.ledger.begin(label: "\(down ? "down" : "up") \(control.displayName)")
                            do {
                                if down {
                                    try ActionTimeline.guardShortcut(held: Set(HoldTracker.shared.snapshotOwners().keys), adding: [control])
                                }
                                switch control {
                                case .key:
                                    guard let code = control.cgKeyCode else { throw InputFailure.unavailable }
                                    let flags = HoldTracker.shared.activeModifierFlags()
                                    let ev = try Events.keyEdge(code: code, down: down, flags: flags)
                                    ev.post(tap: .cghidEventTap)
                                    if down { HoldTracker.shared.markDown(control, recipientPID: curPID) }
                                    else { _ = HoldTracker.shared.markUp(control) }
                                case .button(let btn):
                                    let screenPt: CGPoint
                                    if let np = normPt, let w = curWinForTick, let b = frameOf(w) {
                                        screenPt = np.screenPoint(in: b)
                                        let mv = try Events.move(screenPt)
                                        mv.post(tap: .cghidEventTap)
                                        Events.awaitPointerConvergence(to: screenPt)
                                    } else {
                                        screenPt = CGEvent(source: nil)?.location ?? self.pointer
                                    }
                                    let ev = try Events.mouseEdge(button: btn, down: down, at: screenPt, flags: HoldTracker.shared.activeModifierFlags())
                                    ev.post(tap: .cghidEventTap)
                                    if down { HoldTracker.shared.markDown(control, recipientPID: curPID, at: screenPt) }
                                    else { _ = HoldTracker.shared.markUp(control) }
                                }
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                state.guardState.noteOwnPointer(CGEvent(source: nil)?.location ?? self.pointer)
                                state.guardState.noteOwnKeyboard()
                                state.ledger.finish(number: num, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                return true
                            } catch {
                                state.hadFailures = true
                                let code = ActionFailureCode.classify(error)
                                state.ledger.finish(number: num, stage: .notSent, failureCode: code, detail: error.localizedDescription)
                                return false
                            }

                        case .timedKey(let control, let durationMs, let repeatCount, let intervalMs):
                            guard modeSnapshot.allowsChanges else {
                                state.ledger.recordUnsent(label: "hold \(control.displayName) \(durationMs)ms", failureCode: .paused, detail: "preview mode")
                                return false
                            }
                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "hold \(control.displayName) \(durationMs)ms", failureCode: denied)
                                if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                return false
                            }
                            let num = state.ledger.begin(label: "hold \(control.displayName) \(durationMs)ms")
                            do {
                                let motion = TimelineMotion(kind: .tap, controls: [control], durationMs: durationMs, repeatCount: repeatCount, intervalMs: intervalMs)
                                let originNs = DispatchTime.now().uptimeNanoseconds
                                var events = try ActionTimeline.expand([motion], batch: num, originNs: originNs)
                                _ = try ActionTimeline.dryRunTransitions(events, initiallyHeld: HoldTracker.shared.snapshotOwners())
                                guard let code = control.cgKeyCode else { throw InputFailure.unavailable }
                                var idx = 0
                                while idx < events.count {
                                    guard token == self.generation, !Task.isCancelled else {
                                        _ = HoldTracker.shared.releaseAll()
                                        state.ledger.finish(number: num, stage: .partial, failureCode: .paused)
                                        return false
                                    }
                                    if let denied = InputAuthorityGate.shared.checkDispatch() {
                                        _ = HoldTracker.shared.releaseAll()
                                        state.ledger.finish(number: num, stage: .partial, failureCode: denied)
                                        if denied == .userTakeover { state.userTookOver = true; shouldContinueLoop = false }
                                        return false
                                    }
                                    let ev = events[idx]
                                    let nowNs = DispatchTime.now().uptimeNanoseconds
                                    if ev.dueNs > nowNs {
                                        try? await Task.sleep(nanoseconds: ev.dueNs - nowNs)
                                    }
                                    let fireNs = DispatchTime.now().uptimeNanoseconds
                                    if ev.verb == .down {
                                        let cg = try Events.keyEdge(code: code, down: true, flags: HoldTracker.shared.activeModifierFlags())
                                        cg.post(tap: .cghidEventTap)
                                        HoldTracker.shared.markDown(control, owner: ev.owner, recipientPID: curPID)
                                        var tail = Array(events[(idx + 1)...])
                                        ActionTimeline.retimeLateDown(fired: ev, actualNs: fireNs, remaining: &tail)
                                        events.replaceSubrange((idx + 1)..., with: tail)
                                    } else if ev.verb == .up {
                                        let cg = try Events.keyEdge(code: code, down: false, flags: HoldTracker.shared.activeModifierFlags())
                                        cg.post(tap: .cghidEventTap)
                                        _ = HoldTracker.shared.markUp(control, owner: ev.owner)
                                    }
                                    idx += 1
                                }
                                tickEmittedCommands += 1
                                state.totalActions += 1
                                state.guardState.noteOwnKeyboard()
                                state.ledger.finish(number: num, stage: .completed)
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.earlyInputMs)
                                return true
                            } catch {
                                _ = HoldTracker.shared.releaseAll()
                                state.hadFailures = true
                                let code = ActionFailureCode.classify(error)
                                state.ledger.finish(number: num, stage: .notSent, failureCode: code, detail: error.localizedDescription)
                                return false
                            }

                        case .inspect(let region):
                            if !isReadOnlyQuestion || self.visionEnabled, let curWinID,
                               let cropImg = LiveScreenFeed.shared.cropRegion(region, pid: curPID, windowID: curWinID)
                                ?? curFrameForTick.flatMap({ LiveScreenFeed.crop(image: $0.image, region: region) }) {
                                pendingInspectCrop = (region, cropImg)
                                stepResults.append("Inspected HD region (\(region.x),\(region.y),\(region.w)x\(region.h))")
                            } else {
                                stepResults.append("HD region unavailable (Vision off or empty buffer)")
                            }
                            return false

                        case .sleepMs(let ms):
                            self.status = "Waiting \(ms) ms…"
                            LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: Int64(ms))
                            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                            state.totalSettleMs += ms
                            return false

                        case .confirm(let question):
                            if self.unleashed {
                                if !question.isEmpty { self.status = String(question.prefix(120)) }
                                return true
                            }
                            state.hadApprovalPause = true
                            state.reflexEligible = false
                            _ = self.prepare(question, sensitive: true) { "Confirmed." }
                            shouldContinueLoop = false
                            return false

                        case .command(let move):
                            tickEmittedCommands += 1
                            state.totalActions += 1

                            if move.action == "search" {
                                guard modeSnapshot.allowsChanges else {
                                    stepResults.append("Preview only; skipped search.")
                                    shouldContinueLoop = false
                                    return false
                                }
                                var comps = URLComponents(string: "https://duckduckgo.com/")
                                comps?.queryItems = [URLQueryItem(name: "q", value: move.argument)]
                                self.ownLaunch = true
                                defer { self.ownLaunch = false }
                                if let url = comps?.url, NSWorkspace.shared.open(url) {
                                    stepResults.append("Opened search for \(move.argument)")
                                    LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 260)
                                    return false
                                }
                                state.hadFailures = true
                                stepResults.append("Search failed.")
                                return false
                            }

                            var cmd: Command
                            do {
                                cmd = try Planner.command(move, view: latestViewForVerify)
                            } catch {
                                state.hadFailures = true
                                state.reflexEligible = false
                                stepResults.append("Invalid \(move.action): \(error.localizedDescription)")
                                return false
                            }

                            // 10-pt magnetic AX control snap for off-center coordinate clicks.
                            var clickSnapOutcome: ClickGrounder.SnapOutcome? = nil
                            let snapBounds = curWinForTick.flatMap { frameOf($0) }
                            switch cmd {
                            case .clickXY(let pt):
                                let outcome = ClickGrounder.magneticSnap(point: pt, controls: self.controls, windowBounds: snapBounds)
                                clickSnapOutcome = outcome
                                if outcome.snapped { cmd = .clickXY(outcome.point) }
                            case .doubleClickXY(let pt):
                                let outcome = ClickGrounder.magneticSnap(point: pt, controls: self.controls, windowBounds: snapBounds)
                                clickSnapOutcome = outcome
                                if outcome.snapped { cmd = .doubleClickXY(outcome.point) }
                            case .rightClickXY(let pt):
                                let outcome = ClickGrounder.magneticSnap(point: pt, controls: self.controls, windowBounds: snapBounds)
                                clickSnapOutcome = outcome
                                if outcome.snapped { cmd = .rightClickXY(outcome.point) }
                            default:
                                break
                            }

                            _ = try? self.goal?.record(move, in: latestViewForVerify)
                            self.status = "\(engineLabel) · \(move.action)…"

                            if let denied = InputAuthorityGate.shared.checkDispatch() {
                                state.ledger.recordUnsent(label: "\(move.action) \(move.argument.prefix(40))", failureCode: denied)
                                if denied == .userTakeover {
                                    state.userTookOver = true
                                    shouldContinueLoop = false
                                }
                                return false
                            }

                            let allowWebTyping = InputTarget.prefersWebAreaTyping(bundleID: self.target?.bundleIdentifier, name: self.name)
                                || tickEmittedCommands > 1
                            state.actionSeq += 1
                            let ledgerNum = state.ledger.begin(
                                label: "\(move.action) \(move.argument.prefix(40))".trimmingCharacters(in: .whitespaces),
                                hasTyping: move.action == "type"
                            )
                            let stepResult = await self.performWithSafetyGate(
                                cmd,
                                move: move,
                                userRequest: task.request,
                                observed: latestViewForVerify,
                                allowWebAreaTyping: allowWebTyping,
                                receiptSeq: state.actionSeq
                            )
                            let ok = stepResult.ok
                            let receipt = stepResult.receipt
                            state.lastActionSig = "\(move.action):\(move.argument.prefix(64))"
                            state.lastActionFailed = !ok
                            state.lastActionState = StateFingerprint(
                                bundleID: curBID ?? "",
                                windowTitle: latestViewForVerify.title,
                                url: latestViewForVerify.url,
                                focusedRole: latestViewForVerify.focus,
                                screenHash: StateFingerprint.hash(fromGrid: latestViewForVerify.rawGrid)
                            )
                            if !ok, let snap = clickSnapOutcome {
                                ClickAccuracyLog.shared.record(ClickSample(
                                    model: configSnapshot.effectiveModel,
                                    landedOnControl: snap.landedOnControl,
                                    snapped: snap.snapped,
                                    changedNothing: false,
                                    failed: true
                                ))
                            }
                            state.actionReceipts.append(receipt)
                            state.totalDispatchMs += receipt.dispatchMs
                            LiveScreenFeed.shared.noteDispatchLatency(receipt.dispatchMs)
                            LiveScreenFeed.shared.updateRateMetrics(
                                sentFrames: Int(state.lastSentFrameSeq),
                                readyFrames: Int(LiveScreenFeed.shared.latestSequence),
                                controlRttMs: receipt.dispatchMs
                            )
                            state.guardState.noteOwnPointer(CGEvent(source: nil)?.location ?? self.pointer)
                            state.guardState.noteOwnKeyboard()

                            guard token == self.generation, !Task.isCancelled else {
                                state.ledger.finish(number: ledgerNum, stage: .unknown, failureCode: .paused)
                                shouldContinueLoop = false
                                return false
                            }
                            if self.pending != nil || receipt.pausedForConfirm {
                                state.ledger.finish(number: ledgerNum, stage: .notSent, failureCode: .paused, detail: "awaiting confirmation")
                                state.hadApprovalPause = true
                                state.reflexEligible = false
                                shouldContinueLoop = false
                                return false
                            }
                            if receipt.blockedBySafety {
                                state.ledger.finish(number: ledgerNum, stage: .notSent, failureCode: .blockedSafety, detail: receipt.summary)
                                state.hadFailures = true
                                state.reflexEligible = false
                                stepResults.append(receipt.receiptLine)
                                return false
                            }
                            if !ok {
                                state.hadFailures = true
                                state.reflexEligible = false
                                let typedSoFar = self.goal?.partialTypedPrefix ?? ""
                                state.ledger.finish(
                                    number: ledgerNum,
                                    stage: typedSoFar.isEmpty ? .notSent : .partial,
                                    failureCode: .unconfirmed,
                                    detail: receipt.summary,
                                    partialTypedPrefix: typedSoFar.isEmpty ? nil : typedSoFar
                                )
                                let partialHint = !typedSoFar.isEmpty
                                    ? " | Already typed on screen: \"\(typedSoFar)\""
                                    : ""
                                stepResults.append("\(receipt.receiptLine)\(partialHint)")
                                return false
                            }
                            state.ledger.finish(number: ledgerNum, stage: .completed)
                            stepResults.append(receipt.receiptLine)

                            if case .open(let a) = cmd {
                                state.lastOpenedApp = a
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.quietPeriodMs(action: "open"))
                                self.refresh()
                                if let newApp = self.target {
                                    await SemanticGrounder.awaitWindowSettle(
                                        pid: newApp.processIdentifier,
                                        bundleID: newApp.bundleIdentifier,
                                        afterSequence: state.lastInjectedSeq,
                                        maxWaitMs: 900
                                    )
                                }
                                self.refresh()
                                self.windowCache = nil
                                // Keep streaming follow-up semantic steps (`visit`, `click_label`, `type_into`, `menu`) in ONE pass!
                                return true
                            }
                            if case .visit = cmd {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.quietPeriodMs(action: "visit"))
                                self.refresh()
                                if let newApp = self.target {
                                    await SemanticGrounder.awaitWindowSettle(
                                        pid: newApp.processIdentifier,
                                        bundleID: newApp.bundleIdentifier,
                                        afterSequence: state.lastInjectedSeq,
                                        maxWaitMs: 1100
                                    )
                                }
                                self.refresh()
                                self.windowCache = nil
                                // Keep streaming follow-up semantic steps (`await_settle`, `click_label`, `type_into`) in ONE pass!
                                return true
                            }
                            if case .dragXY = cmd {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.quietPeriodMs(action: "drag"))
                                return false
                            }
                            if case .pathXY = cmd {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.quietPeriodMs(action: "drag"))
                                return false
                            }
                            if case .moveXY = cmd {
                                return true
                            }
                            LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: state.cadence.quietPeriodMs(action: move.action))
                            switch cmd {
                            case .clickXY(let pt), .doubleClickXY(let pt), .rightClickXY(let pt):
                                state.lastClickPoint = pt
                                state.lastClickSnapped = clickSnapOutcome?.snapped ?? false
                                state.lastClickOnControl = clickSnapOutcome?.landedOnControl
                                state.didClickThisTick = true
                                state.clickedBeforeFrameSeq = state.lastSentFrameSeq
                            case .open(let appTarget):
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .open, target: appTarget))
                            case .visit(let visitTarget):
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .visit, target: visitTarget.url.absoluteString))
                            case .type(let typed):
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .type, target: typed))
                            case .key(let sc):
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .key, target: sc.name))
                            case .scroll(let dir):
                                state.compiledSkillSteps.append(CompiledSkillStep(kind: .scroll, target: dir < 0 ? "up" : "down"))
                            default:
                                break
                            }
                            if let winEl = curWinForTick {
                                _ = winEl
                            }
                            return true
                        }
                    }

                    // Turn-1 Speculative Draft promotion (0 ms infer when final speech matches buffered partial stream).
                    if tick == 0,
                       !task.pausedQuestionMode,
                       let draft = await SpeculativeEngine.shared.awaitOrConsumeDraft(for: task.request, appPID: curPID) {
                        promptCacheKey = draft.promptCacheKey
                        curFrameForTick = draft.frame
                        if let df = draft.frame {
                            state.lastInjectedSeq = df.sequence
                            state.lastSentFrameSeq = df.sequence
                        }
                        if !draft.controls.isEmpty {
                            self.controls = draft.controls
                        }
                        latestViewForVerify = Observation(
                            app: draft.targetAppName,
                            title: initialTitle,
                            url: initialPage.url?.absoluteString ?? "",
                            labels: draft.controls.map(\.label),
                            controlCoords: draft.controls.map { ($0.normX, $0.normY) },
                            image: draft.outgoingImage,
                            rawImage: draft.frame?.image,
                            text: "",
                            rawGrid: draft.frame?.grid
                        )
                        state.history.append(ModelConfig.LoopMessage(role: "user", text: draft.userPrompt, image: draft.outgoingImage))
                        for item in draft.items {
                            guard token == self.generation, !Task.isCancelled else { return }
                            let keepGoing = await executeLoopItem(item, isReadOnlyQuestion: false)
                            if !keepGoing { break }
                        }
                        if !draft.rawText.isEmpty {
                            state.history.append(ModelConfig.LoopMessage(role: "assistant", text: draft.rawText))
                        }
                        state.rounds += 1
                        if state.userTookOver {
                            self.endGoal(InputFailure.userTakeover.localizedDescription)
                            return
                        }
                        if self.pending != nil {
                            self.busy = false
                            self.resumeVoice()
                            return
                        }
                        if finishedGoal || !shouldContinueLoop {
                            break
                        }
                        if let crop = pendingInspectCrop {
                            state.history.append(ModelConfig.LoopMessage(
                                role: "user",
                                text: "HD crop region (\(crop.region.x),\(crop.region.y),\(crop.region.w)x\(crop.region.h)) — use full-display coordinates when clicking.",
                                image: crop.image
                            ))
                            pendingInspectCrop = nil
                            pendingFeedback = stepResults.joined(separator: "; ")
                        } else {
                            pendingFeedback = stepResults.joined(separator: "; ")
                        }
                        continue
                    }

                    let tObs = ProcessInfo.processInfo.systemUptime
                    let curRoot = AXUIElementCreateApplication(curPID)
                    AXUIElementSetMessagingTimeout(curRoot, 0.10)
                    enableEnhancedAccessibility(curRoot, bundleID: curBID)
                    let curWin = attr(curRoot, "AXFocusedWindow") as AXUIElement?
                    curWinForTick = curWin
                    let cachedControls: [Control]? = (tick == 0) ? self.freshCache(pid: curPID, maxAge: 1.5)?.controls : nil
                    let axScanTask: Task<[Control], Never>? = (cachedControls == nil && curWin != nil)
                        ? Task.detached(priority: .userInitiated) { [w = curWin!] in scan(w) }
                        : nil

                    let isReadOnlyQuestion = task.pausedQuestionMode
                    let foundControls: [Control] = if let cachedControls {
                        cachedControls
                    } else if let axScanTask {
                        await axScanTask.value
                    } else {
                        []
                    }
                    let explicitShotRequested = state.forceScreenshotNextTick || pendingInspectCrop != nil
                    let attachImageForTick = ContinuousLoopConfig.shouldAttachImage(
                        backend: configSnapshot.backend,
                        controlCount: foundControls.count,
                        isContinuous: isContinuousSession,
                        isReadOnlyQuestion: isReadOnlyQuestion,
                        needsDetail: needsVisualDetail,
                        isLocateQuery: Planner.isLocateQuery(task.request),
                        explicitScreenshotRequested: explicitShotRequested,
                        hasRetryCrosshair: state.retryCrosshairPoint != nil,
                        hadFailureOrStall: state.lastActionFailed || state.metacognition.noProgressStreak > 0
                    )
                    if attachImageForTick {
                        state.forceScreenshotNextTick = false
                    }

                    var frame: CapturedFrame? = nil
                    if self.visionEnabled && self.canShareWindow(curApp), let curWinID {
                        LiveScreenFeed.shared.setPrivacyPaused(false)
                        if !LiveScreenFeed.shared.isStreaming {
                            await LiveScreenFeed.shared.start(pid: curPID, bundleID: curBID, maxEdge: activeFrameMaxEdge, fps: ContinuousLoopConfig.liveFrameFPS)
                        }
                        if !attachImageForTick {
                            // Zero-wait non-blocking frame peek for pixel-diff telemetry on DOM-first turns (0 ms stall!).
                            frame = LiveScreenFeed.shared.latestFrame(for: curPID, windowID: curWinID, allowSame: true)
                        } else if tick == 0 {
                            frame = LiveScreenFeed.shared.latestFrame(for: curPID, windowID: curWinID, allowSame: true)
                            if frame == nil {
                                frame = await LiveScreenFeed.shared.awaitSettledFrame(pid: curPID, bundleID: curBID, afterSequence: 0, maxWaitMs: 120, maxEdge: activeFrameMaxEdge)
                            }
                        } else {
                            frame = await LiveScreenFeed.shared.awaitSettledFrame(
                                pid: curPID,
                                bundleID: curBID,
                                afterSequence: state.lastInjectedSeq,
                                maxWaitMs: 160,
                                maxEdge: activeFrameMaxEdge
                            )
                        }
                        if let frame {
                            if frame.sequence > state.lastInjectedSeq && tick > 0 {
                                state.sawPixelChange = true
                            }
                            state.lastInjectedSeq = frame.sequence
                        }
                    } else {
                        LiveScreenFeed.shared.setPrivacyPaused(true)
                    }
                    curFrameForTick = frame

                    // Missed-click red crosshair + automatic 2× close-up crop + ClickAccuracy telemetry.
                    var autoCloseUpCrop: (region: InspectRegion, missedAt: NormalizedPoint, image: CGImage)? = nil
                    if state.didClickThisTick {
                        if let f = frame, f.sequence == state.clickedBeforeFrameSeq, let missedPt = state.lastClickPoint {
                            ClickAccuracyLog.shared.record(ClickSample(
                                model: configSnapshot.effectiveModel,
                                landedOnControl: state.lastClickOnControl,
                                snapped: state.lastClickSnapped,
                                changedNothing: true,
                                failed: false
                            ))
                            state.retryCrosshairPoint = missedPt
                            let closeRegion = ClickGrounder.missedClickCloseUp(around: missedPt)
                            if let cropImg = LiveScreenFeed.crop(image: f.image, region: closeRegion) {
                                autoCloseUpCrop = (closeRegion, missedPt, cropImg)
                            }
                            let hint = "Previous click at (\(missedPt.x),\(missedPt.y)) caused no visible pixel change (marked with red crosshair + 2x close-up attached)."
                            pendingFeedback = pendingFeedback.map { hint + " " + $0 } ?? hint
                        } else if let f = frame, f.sequence > state.clickedBeforeFrameSeq {
                            ClickAccuracyLog.shared.record(ClickSample(
                                model: configSnapshot.effectiveModel,
                                landedOnControl: state.lastClickOnControl,
                                snapped: state.lastClickSnapped,
                                changedNothing: false,
                                failed: false
                            ))
                            state.retryCrosshairPoint = nil
                        }
                        state.didClickThisTick = false
                    }

                    let effectiveAttachImage = attachImageForTick || state.retryCrosshairPoint != nil
                    let skipDuplicateImage = tick > 0
                        && frame != nil
                        && frame!.sequence == state.lastSentFrameSeq
                        && !explicitShotRequested
                        && state.retryCrosshairPoint == nil

                    // Start fast Vision OCR ONLY when attaching an image and AX controls are sparse (or privacy redaction needed).
                    let earlyOCRTask: Task<[ScreenText], Never>? = {
                        guard effectiveAttachImage, let rawFrame = frame, !skipDuplicateImage else { return nil }
                        if foundControls.count >= 4 && self.unleashed { return nil }
                        return Task.detached(priority: .userInitiated) {
                            WindowReader.recognizeWithCoords(rawFrame.image, detailed: false)
                        }
                    }()
                    defer { earlyOCRTask?.cancel() }

                    state.totalObserveMs += Int(((ProcessInfo.processInfo.systemUptime - tObs) * 1000).rounded())

                    let curTitle = curWin.flatMap { attr($0, "AXTitle") as String? } ?? initialTitle
                    let curPage = curWin.map { BrowserContext.inspect(app: curApp, window: $0) } ?? PageInfo(url: nil, host: nil, title: "")
                    let openWindows = DesktopInventory.openWindows(maxCount: 8)
                    let browserTabs: [(title: String, selected: Bool, element: AXUIElement)] = (curWin != nil && BrowserContext.isBrowser(bundleID: curBID, name: self.name))
                        ? BrowserContext.listTabs(in: curWin!, maxTabs: 12)
                        : []

                    // State-graph LoopBreaker: catch repeating 1–4 step cycles and hard-block failed (state, action) repeats.
                    if tick > 0 && !state.lastActionSig.isEmpty {
                        let currentFP = StateFingerprint(
                            bundleID: curBID ?? "",
                            windowTitle: curTitle,
                            url: curPage.url?.absoluteString ?? "",
                            focusedRole: "",
                            screenHash: StateFingerprint.hash(fromGrid: frame?.grid)
                        )
                        let prevFP = state.lastActionState ?? currentFP
                        let stateChanged = !prevFP.matches(currentFP) || (frame != nil && frame!.sequence > state.lastSentFrameSeq)
                        let loopDecision = state.loopBreaker.evaluate(
                            turn: tick,
                            state: prevFP,
                            actionSignature: state.lastActionSig,
                            failed: state.lastActionFailed,
                            stateChanged: stateChanged
                        )
                        state.lastActionSig = ""
                        switch loopDecision {
                        case .ok:
                            break
                        case .blockFailedRepeat(let hint):
                            _ = state.metacognition.recordLoopFriction(detail: "repeated failed action")
                            _ = state.modelEscalation.recordStuck(
                                escalationModel: ThinkingPolicy.escalationModel(
                                    for: configSnapshot.backend,
                                    currentModel: configSnapshot.effectiveModel
                                )
                            )
                            pendingFeedback = pendingFeedback.map { hint + " " + $0 } ?? hint
                        case .escalateCycle(_, _, let hint):
                            _ = state.metacognition.recordLoopFriction(detail: "state cycle detected")
                            _ = state.modelEscalation.recordStuck(
                                escalationModel: ThinkingPolicy.escalationModel(
                                    for: configSnapshot.backend,
                                    currentModel: configSnapshot.effectiveModel
                                )
                            )
                            pendingFeedback = pendingFeedback.map { hint + " " + $0 } ?? hint
                        case .haltAndAskUser(let reply):
                            self.endGoal(reply, badge: .needsAttention)
                            return
                        }
                    }
                    let curBounds = curWin.flatMap { frameOf($0) }
                    let pointerNorm: NormalizedPoint? = curBounds.flatMap { b in
                        let nx = min(1000, max(0, Int(((self.pointer.x - b.minX) / max(1, b.width) * 1000.0).rounded())))
                        let ny = min(1000, max(0, Int(((self.pointer.y - b.minY) / max(1, b.height) * 1000.0).rounded())))
                        return NormalizedPoint(x: nx, y: ny)
                    }

                    var controlsEvidence: String? = nil
                    var ocrHits: [ScreenText] = []
                    if !foundControls.isEmpty {
                        let redactLabels = !self.unleashed
                        controlsEvidence = foundControls.prefix(80).enumerated()
                            .map { idx, item in
                                item.compactLine(index: idx + 1) { redactLabels ? SecretRedactor.redact($0) : $0 }
                            }
                            .joined(separator: "\n")
                    }
                    if let earlyOCRTask, effectiveAttachImage && (foundControls.count < 4 || !self.unleashed) {
                        ocrHits = await earlyOCRTask.value
                        if foundControls.count < 4 && !ocrHits.isEmpty {
                            let ocrStr = ocrHits.prefix(35).map { "\($0.text)@(\($0.normX),\($0.normY))" }.joined(separator: " | ")
                            controlsEvidence = (controlsEvidence.map { $0 + "\nocr: " } ?? "ocr: ") + ocrStr
                        }
                    }

                    let injectionSnippets = self.unleashed ? [] : ocrHits.filter(\.flaggedInjection).map(\.text)
                    let blockedNormRects: [CGRect] = self.unleashed ? [] : ocrHits.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
                    // Annotate a copy with adaptive 100-unit precision grid, vertex anchor pins, live pointer reticle,
                    // red retry crosshair if needed, opaque black secret/injection bars, and Set-of-Mark badges.
                    SpatialAnchorLedger.shared.bindContext(windowID: curWinID, url: curPage.url?.absoluteString ?? self.activeHost)
                    let activeAnchorPins = SpatialAnchorLedger.shared.visualPins()
                    let outgoingImage: CGImage? = (!effectiveAttachImage || skipDuplicateImage ? nil : frame).map { rawFrame in
                        let marks = foundControls.prefix(45).enumerated().map { idx, item in
                            MarkBox(index: idx + 1, minX: item.normBox.minX, minY: item.normBox.minY, width: item.normBox.width, height: item.normBox.height)
                        }
                        return WindowReader.annotate(
                            rawFrame.image,
                            marks: marks,
                            showGrid: true,
                            retryCrosshair: state.retryCrosshairPoint,
                            blockedNormRects: blockedNormRects,
                            pointerNorm: pointerNorm,
                            anchorPins: activeAnchorPins
                        )
                    }
                    if outgoingImage != nil, let seq = frame?.sequence {
                        state.lastSentFrameSeq = seq
                    }

                    latestViewForVerify = Observation(
                        app: self.name,
                        title: curTitle,
                        url: curPage.url?.absoluteString ?? "",
                        labels: foundControls.map { $0.label },
                        controlCoords: foundControls.map { ($0.normX, $0.normY) },
                        screenTexts: ocrHits,
                        image: outgoingImage,
                        rawImage: frame?.image,
                        text: pendingFeedback ?? "",
                        rawGrid: frame?.grid,
                        injectionSnippets: injectionSnippets
                    )
                    if let curWin {
                        self.controls = foundControls
                        self.scannedWindow = curWin
                    }

                    let speechOnsetFrame:CapturedFrame? = (tick == 0)
                        ? LiveScreenFeed.shared.consumeSpeechOnset(for: curPID, windowID: curWinID)
                        : nil

                    let tickASRHint = tick == 0 ? self.lastASRUncertaintyNote : nil
                    if tick == 0 { self.lastASRUncertaintyNote = nil }
                    let drainedSteering = LiveSteeringBus.shared.drain(forGeneration: token)
                    let liveSteerNote = LiveSteeringBus.formatForPrompt(drainedSteering)
                    let userDeltaForTick: String? = {
                        if tick == 0 {
                            if let liveSteerNote { return task.request + "\n" + liveSteerNote }
                            return task.request
                        }
                        return liveSteerNote
                    }()
                    var tickText = ContinuousLoopConfig.buildTickPrompt(
                        tick: tick + 1,
                        appName: self.name,
                        bundleID: curBID,
                        windowTitle: curTitle,
                        browserURL: curPage.url?.absoluteString,
                        frame: frame,
                        controlsEvidence: controlsEvidence,
                        userTextDelta: userDeltaForTick,
                        executionFeedback: pendingFeedback,
                        pointerNorm: pointerNorm,
                        asrUncertainty: tickASRHint
                    )
                    if !openWindows.isEmpty {
                        tickText += "\nopen_windows: [\(openWindows.map { "\"\($0)\"" }.joined(separator: ", "))]"
                    }
                    if !browserTabs.isEmpty {
                        let tabLine = browserTabs.map { $0.selected ? "\"*ACTIVE* \($0.title)\"" : "\"\($0.title)\"" }.joined(separator: ", ")
                        tickText += "\nbrowser_tabs: [\(tabLine)]"
                    }
                    if !effectiveAttachImage {
                        tickText += "\nvision: dom-first (screenshot omitted for speed; emit screenshot action if visual inspection is needed)"
                    } else if skipDuplicateImage {
                        tickText += "\nframe: unchanged (screen pixels visually identical to previous turn)"
                    }
                    if !self.privateSession && !self.isolatedSession {
                        if let episodicSummary = EpisodicRingBuffer.shared.metadataSummary(pid: curPID) {
                            tickText += "\n\(episodicSummary)"
                        }
                        if let avoidedNote = TimeTravelUndoManager.shared.avoidedPromptNote(forBundleID: curBID) {
                            tickText += "\n\(avoidedNote)"
                        }
                    }
                    if let anchorBlock = SpatialAnchorLedger.shared.promptBlock() {
                        tickText += "\n\(anchorBlock)"
                    }
                    let gateSnap = InputAuthorityGate.shared.snapshot()
                    let renderedLedger = state.ledger.render(
                        frameCaptureMs: frame?.enqueuedUptimeMs,
                        heldControls: HoldTracker.shared.heldDescriptions(),
                        blockedReason: gateSnap.blockedReason
                    )
                    state.lastOfferedLedgerVersion = renderedLedger.offeredVersion
                    if !renderedLedger.text.isEmpty {
                        tickText += "\naction_feedback:\n\(renderedLedger.text)"
                    }
                    // Long-session stability: 1-turn stuck-model escalation & ACP rollover memory handoff.
                    let escalationCandidate = ThinkingPolicy.escalationModel(
                        for: configSnapshot.backend,
                        currentModel: configSnapshot.effectiveModel
                    )
                    let (selectedTurnModel, isModelEscalated) = isReadOnlyQuestion
                        ? (configSnapshot.effectiveModel, false)
                        : state.modelEscalation.selectTurnModel(
                            baseModel: configSnapshot.effectiveModel,
                            escalationModel: escalationCandidate
                        )
                    var turnConfig = configSnapshot
                    if isModelEscalated {
                        turnConfig.model = selectedTurnModel
                    }
                    if configSnapshot.backend == .antigravity {
                        let rolledOver = tick > 0 && state.hadWarmACPSession && !HarnessRuntime.shared.isACPSessionWarm
                        if rolledOver || isModelEscalated || state.lastTurnWasModelEscalated {
                            let handoff: String
                            if let precomputed = state.acpHandoffBox.consume(), !precomputed.isEmpty {
                                handoff = precomputed
                            } else {
                                handoff = await ContinuousMemoryCompactor.buildSessionHandoffSummary(
                                    originalTask: task.request,
                                    priorHandoff: state.latestAppliedHandoff,
                                    recentActions: state.executedActionLog,
                                    totalRounds: state.rounds
                                )
                            }
                            state.latestAppliedHandoff = handoff
                            if isModelEscalated {
                                tickText = "[RECOVERY ESCALATION TURN — previous fast turns stalled; inspect carefully and advance the task cleanly]\n\(handoff)\n\n" + tickText
                            } else {
                                tickText = "\(handoff)\n\n" + tickText
                            }
                            if rolledOver { state.hadWarmACPSession = false }
                        }
                    } else if isModelEscalated {
                        tickText = "[RECOVERY ESCALATION TURN — previous fast turns stalled; inspect carefully and advance the task cleanly]\n" + tickText
                    }
                    if let onset = speechOnsetFrame, frame == nil || onset.sequence != frame?.sequence {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: "Past screen near speech onset (resolve 'this'/'that'/pointer references here; act ONLY on the latest frame below).",
                            image: onset.image
                        ))
                    }
                    state.history.append(ModelConfig.LoopMessage(role: "user", text: tickText, image: outgoingImage))
                    if let closeUp = autoCloseUpCrop {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: ClickGrounder.closeUpPromptNote(region: closeUp.region, missedAt: closeUp.missedAt),
                            image: closeUp.image
                        ))
                    }
                    if let recalled = state.pendingRecalledFrame {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: recalled.note,
                            image: recalled.image
                        ))
                        state.pendingRecalledFrame = nil
                    }
                    if !state.compactor.swapIfReady(
                        history: &state.history,
                        currentStep: state.rounds,
                        feedbackPending: state.ledger.hasPendingFeedback
                    ) {
                        state.history = ContinuousLoopConfig.compactImageHistory(state.history)
                    }

                    // Per-command & daily SpendingGuard (local models and CLI subscriptions count as $0).
                    let spendDecision = SpendingGuard.evaluate(
                        commandSpendUSD: state.commandSpendUSD,
                        nextCheckpointUSD: state.nextSpendCheckpointUSD,
                        todaySpendUSD: DailySpendTracker.shared.todaySpend(),
                        dailyLimitUSD: DailySpendTracker.shared.dailyLimitUSD()
                    )
                    switch spendDecision {
                    case .proceed:
                        break
                    case .stopForDailyLimit(let limitUSD):
                        self.endGoal("Daily API spend limit (\(SpendingGuard.formatUSD(limitUSD))) reached. Switch to Codex/Claude/Local ($0) or raise the limit.", badge: .needsAttention)
                        return
                    case .askToContinue(let spentUSD):
                        if self.unleashed || self.headlessCLIMode {
                            state.nextSpendCheckpointUSD = SpendingGuard.nextCheckpoint(after: state.nextSpendCheckpointUSD, spentUSD: spentUSD)
                            break
                        }
                        let spentStr = SpendingGuard.formatUSD(spentUSD)
                        state.nextSpendCheckpointUSD = SpendingGuard.nextCheckpoint(after: state.nextSpendCheckpointUSD, spentUSD: spentUSD)
                        state.hadApprovalPause = true
                        self.pausedGoal = PausedGoalSnapshot(
                            request: task.request,
                            history: self.goal?.history ?? [],
                            taskContextBlock: task.taskContextBlock,
                            appName: self.name,
                            host: self.activeHost,
                            actionsCompleted: state.totalActions,
                            partialTypedPrefix: self.goal?.partialTypedPrefix ?? "",
                            visualHost: self.goal?.visualHost,
                            pausedAt: ProcessInfo.processInfo.systemUptime
                        )
                        self.hasPausedGoal = true
                        _ = self.prepare("This task has used ~\(spentStr) in API credits. Continue?", sensitive: true) { [weak session = self] in
                            session?.resumePausedGoal()
                            return "Continuing task."
                        }
                        self.busy = false
                        self.resumeVoice()
                        return
                    }

                    var tickFirstInferRecorded = false
                    let tInfer = ProcessInfo.processInfo.systemUptime
                    let activeThinkingLevel = state.metacognition.level
                    let escSuffix = isModelEscalated ? " · ESCALATED" : ""
                    let activeEngineBadge = "\(engineLabel) · \(ThinkingPolicy.hudBadge(level: activeThinkingLevel, trigger: state.metacognition.trigger))\(escSuffix)"
                    let tickFailedBefore = state.hadFailures
                    let tickActionsBefore = state.totalActions
                    let tickFrameSeqBefore = state.lastSentFrameSeq
                    let tickEscalationsBefore = state.metacognition.escalationCount
                    state.lastObsMs = Int(((tInfer - tObs) * 1000).rounded())
                    LiveExecutionHUD.shared.update(
                        phase: .thinking,
                        engine: activeEngineBadge,
                        headline: state.lastActionHeadline.isEmpty ? "Thinking…" : "Next move · last: \(state.lastActionHeadline)",
                        detail: isContinuousSession ? "Continuous autopilot · Esc / F10 or touch mouse to take over" : "",
                        step: state.rounds + 1,
                        continuous: isContinuousSession,
                        obsMs: state.lastObsMs,
                        brainMs: state.lastBrainMs > 0 ? state.lastBrainMs : nil,
                        actMs: state.lastActMs > 0 ? state.lastActMs : nil,
                        anchorWindowTopLeft: curBounds
                    )

                    let silentAction = OutputBudget.wantsSilentAction(request: task.request, pausedQuestionMode: isReadOnlyQuestion)
                    let allowedActions = isReadOnlyQuestion ? ["done", "answer"] : FastActionDSL.allLoopActions
                    let continuousPromptAddon = isContinuousSession
                        ? "\nCONTINUOUS LIVE AUTOPILOT MODE: This is an ongoing/turn-based session (e.g. playing a game or live monitoring). After making your move/action for this turn, emit `watch_change` so BlueSki waits locally at $0 cost until the opponent/environment visibly changes, then immediately calls you for the next turn. NEVER emit `done` after a single move—ONLY emit `done game over: <result>` when the entire match/session has ended!"
                        : ""
                    let thinkingDirective = ThinkingPolicy.promptDirective(
                        level: activeThinkingLevel,
                        allowSelfEscalation: state.metacognition.mode == .adaptive && !isReadOnlyQuestion
                    ) + OutputBudget.promptDirective(silentAction: silentAction)
                    let useAntigravityJSON = (configSnapshot.backend == .antigravity)
                    let loopSystemPrompt: String
                    if useAntigravityJSON {
                        // Keep system prompt byte-identical across turns so ACP standby session & prompt cache stay 100% hot!
                        loopSystemPrompt = AntigravityFastKernel.systemPrompt(unleashed: self.unleashed)
                        var perTickDirectives: [String] = []
                        if isReadOnlyQuestion {
                            perTickDirectives.append("READ-ONLY QUESTION MODE: Answer ONLY using {\"steps\":[{\"action\":\"done\",\"argument\":\"<short clear answer>\"}]}. Do NOT perform any desktop actions.")
                        } else if !continuousPromptAddon.isEmpty {
                            perTickDirectives.append(continuousPromptAddon.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        if activeThinkingLevel == .off {
                            perTickDirectives.append(silentAction
                                ? "Act immediately on token 1 with zero chatter; emit empty argument for done."
                                : "Act immediately on token 1 with zero deliberation.")
                        }
                        if !perTickDirectives.isEmpty, let lastMsg = state.history.popLast() {
                            state.history.append(ModelConfig.LoopMessage(
                                role: lastMsg.role,
                                text: lastMsg.text + "\n" + perTickDirectives.joined(separator: "\n"),
                                image: lastMsg.image
                            ))
                        }
                    } else if isReadOnlyQuestion {
                        loopSystemPrompt = FastActionDSL.systemPrompt + thinkingDirective + "\nPAUSED TASK READ-ONLY QUESTION MODE: Answer ONLY using `done <short clear answer>`. Do NOT perform mouse, keyboard, app, or URL actions. Keep paused task intact (\(task.pausedGoalSummary))."
                    } else if allowMotorEscalation && isMotorOverride {
                        let base = self.unleashed
                            ? FastActionDSL.systemPrompt + "\nUNLEASHED MODE: User explicitly granted full unrestricted access. Execute all actions immediately; NEVER pause with `confirm` or refuse shortcuts/tabs/incognito/apps."
                            : FastActionDSL.systemPrompt
                        loopSystemPrompt = base + thinkingDirective + continuousPromptAddon + "\nMOTOR CORTEX MODE: Execute visual GUI actions fast. If the task turns out to need deep reasoning, coding, summarization, or complex planning, emit `escalate <reason>` immediately to hand off to the Reasoning Cortex."
                    } else if self.unleashed {
                        loopSystemPrompt = FastActionDSL.systemPrompt + thinkingDirective + continuousPromptAddon + "\nUNLEASHED MODE: User explicitly granted full unrestricted access. Execute all actions immediately; NEVER pause with `confirm` or refuse shortcuts/tabs/incognito/apps."
                    } else {
                        loopSystemPrompt = FastActionDSL.systemPrompt + thinkingDirective + continuousPromptAddon
                    }

                    let thoughtThrottle = ThoughtHUDThrottle()
                    let hudStep = state.rounds + 1
                    let hudObsMs = state.lastObsMs
                    let hudBrainMs: Int? = state.lastBrainMs > 0 ? state.lastBrainMs : nil
                    let hudActMs: Int? = state.lastActMs > 0 ? state.lastActMs : nil
                    let hudBounds: CGRect? = curBounds
                    let thoughtCallback: (@Sendable (String) -> Void)?
                    if useAntigravityJSON {
                        thoughtCallback = { chunk in
                            guard let snippet = thoughtThrottle.append(chunk) else { return }
                            Task { @MainActor in
                                LiveExecutionHUD.shared.update(
                                    phase: .thinking,
                                    engine: activeEngineBadge,
                                    headline: "Thinking: \(snippet)",
                                    detail: isContinuousSession ? "Continuous autopilot · Esc / F10 or touch mouse to take over" : "",
                                    step: hudStep,
                                    continuous: isContinuousSession,
                                    obsMs: hudObsMs,
                                    brainMs: hudBrainMs,
                                    actMs: hudActMs,
                                    anchorWindowTopLeft: hudBounds
                                )
                            }
                        }
                    } else {
                        thoughtCallback = nil
                    }

                    let result = try await StreamPlanner.streamFastLoop(
                        config: turnConfig,
                        system: loopSystemPrompt,
                        messages: state.history,
                        promptCacheKey: promptCacheKey,
                        allowedActions: allowedActions,
                        thinkingLevel: activeThinkingLevel,
                        silentAction: silentAction,
                        nativeJSON: useAntigravityJSON,
                        onThought: thoughtCallback
                    ) { item in
                        guard token == self.generation, !Task.isCancelled else {
                            shouldContinueLoop = false
                            return false
                        }
                        if !tickFirstInferRecorded {
                            tickFirstInferRecorded = true
                            let bMs = Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                            state.lastBrainMs = bMs
                            state.totalInferMs += bMs
                        }
                        if case .command(let mv) = item {
                            state.lastActionHeadline = "\(mv.action) \(mv.argument.prefix(28))".trimmingCharacters(in: .whitespaces)
                            LiveExecutionHUD.shared.update(
                                phase: .acting,
                                engine: activeEngineBadge,
                                headline: state.lastActionHeadline,
                                step: state.rounds + 1,
                                continuous: isContinuousSession,
                                obsMs: state.lastObsMs,
                                brainMs: state.lastBrainMs,
                                actMs: state.lastActMs > 0 ? state.lastActMs : nil,
                                anchorWindowTopLeft: curBounds
                            )
                        }
                        let tAct = ProcessInfo.processInfo.systemUptime
                        let keep = await executeLoopItem(item, isReadOnlyQuestion: isReadOnlyQuestion)
                        let aMs = Int(((ProcessInfo.processInfo.systemUptime - tAct) * 1000).rounded())
                        if aMs > 0 { state.lastActMs = aMs }
                        return keep
                    }

                    // Metacognitive runtime feedback: auto-escalate to DEEP on friction, auto-cool to 0-THINK once progress flows.
                    let selfEscalatedThisTick = state.metacognition.escalationCount > tickEscalationsBefore
                    if !selfEscalatedThisTick && requestedWatchChangeMs == nil {
                        let tickActed = state.totalActions > tickActionsBefore
                        let tickVisualDelta = (curFrameForTick != nil && curFrameForTick!.sequence > tickFrameSeqBefore)
                        let tickFailedNow = (!tickFailedBefore && state.hadFailures) || state.lastActionFailed
                        let progressed = (tickActed && !tickFailedNow) || tickVisualDelta
                        state.metacognition.recordTickTelemetry(
                            progressed: progressed,
                            failed: tickFailedNow
                        )
                        if progressed && !tickFailedNow {
                            state.modelEscalation.recordProgress()
                        } else if !isReadOnlyQuestion {
                            _ = state.modelEscalation.recordStuck(escalationModel: escalationCandidate)
                        }
                    }
                    state.lastTurnWasModelEscalated = isModelEscalated

                    guard token == self.generation, !Task.isCancelled else { return }
                    let turnCostUSD = SpendingGuard.estimateTurnUSD(
                        backend: turnConfig.backend,
                        model: turnConfig.effectiveModel,
                        inputChars: tickText.count + loopSystemPrompt.count,
                        hasImage: outgoingImage != nil
                    )
                    if turnCostUSD > 0 {
                        state.commandSpendUSD += turnCostUSD
                        DailySpendTracker.shared.addSpend(turnCostUSD)
                    }
                    if !tickFirstInferRecorded {
                        state.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                    }
                    state.rounds += 1
                    if !stepResults.isEmpty {
                        state.executedActionLog.append(contentsOf: stepResults.map { String($0.prefix(120)) })
                        if state.executedActionLog.count > 24 {
                            state.executedActionLog.removeFirst(state.executedActionLog.count - 24)
                        }
                    }
                    if configSnapshot.backend == .antigravity {
                        state.hadWarmACPSession = HarnessRuntime.shared.isACPSessionWarm
                        let acpTurns = HarnessRuntime.shared.acpTurnCount
                        let windowIdx = max(0, (state.rounds - 1) / 10)
                        if acpTurns >= HarnessRuntime.acpPrecompactTriggerTurn && state.lastACPPrecompactWindow != windowIdx {
                            state.lastACPPrecompactWindow = windowIdx
                            let handoffBox = state.acpHandoffBox
                            let taskReq = task.request
                            let priorHandoff = state.latestAppliedHandoff
                            let actionsSnap = state.executedActionLog
                            let roundsSnap = state.rounds
                            Task.detached(priority: .utility) {
                                let summary = await ContinuousMemoryCompactor.buildSessionHandoffSummary(
                                    originalTask: taskReq,
                                    priorHandoff: priorHandoff,
                                    recentActions: actionsSnap,
                                    totalRounds: roundsSnap
                                )
                                handoffBox.store(summary)
                            }
                        }
                    }
                    state.ledger.acknowledge(version: state.lastOfferedLedgerVersion)
                    if !result.rawText.isEmpty {
                        state.history.append(ModelConfig.LoopMessage(role: "assistant", text: result.rawText))
                    }
                    state.compactor.recordRound(
                        step: state.rounds,
                        userSummary: tickText,
                        assistantActions: result.rawText,
                        feedbackSummary: stepResults.joined(separator: "; "),
                        currentHistoryTokens: ContinuousMemoryCompactor.estimateTokens(for: state.history),
                        feedbackPending: state.ledger.hasPendingFeedback
                    )

                    if state.userTookOver {
                        self.endGoal(InputFailure.userTakeover.localizedDescription)
                        return
                    }
                    if self.pending != nil {
                        self.busy = false
                        self.resumeVoice()
                        return
                    }
                    if finishedGoal || !shouldContinueLoop {
                        break
                    }
                    // Event-Driven Reactive Watch-Act wait ($0 LLM cost until opponent/screen visibly changes!)
                    let shouldWatchEvent = requestedWatchChangeMs != nil || (isContinuousSession && tickEmittedCommands == 0)
                    if shouldWatchEvent {
                        let waitCap = requestedWatchChangeMs ?? ReactiveAutopilot.defaultWatchTimeoutMs
                        // Brief settle so our own click/drag animation finishes before sampling baseline.
                        if tickEmittedCommands > 0 {
                            try? await Task.sleep(nanoseconds: 180_000_000)
                        }
                        guard token == self.generation, !Task.isCancelled else { return }
                        let postActionSeq = LiveScreenFeed.shared.latestSequence
                        let baseGrid = curWinID.flatMap {
                            LiveScreenFeed.shared.latestFrame(for: curPID, windowID: $0, allowSame: true)?.grid
                        }
                        enum WatchOrSteer: @unchecked Sendable {
                            case visual(ReactiveWatchOutcome)
                            case steered(SteeringDirective)
                        }
                        let watchDetail = state.lastActionHeadline.isEmpty ? "Waiting for next turn · speak anytime to steer" : "Last: \(state.lastActionHeadline)"
                        let watchStep = state.rounds
                        let watchObsMs = state.lastObsMs
                        let watchBrainMs = state.lastBrainMs
                        let watchActMs = state.lastActMs
                        let watchOrSteer: WatchOrSteer = await withTaskGroup(of: WatchOrSteer?.self) { group in
                            group.addTask {
                                let res = await ReactiveAutopilot.awaitVisualEvent(
                                    pid: curPID,
                                    bundleID: curBID,
                                    windowID: curWinID,
                                    baselineGrid: baseGrid,
                                    afterSequence: postActionSeq,
                                    timeoutMs: waitCap,
                                    maxEdge: activeFrameMaxEdge
                                ) { elapsedSec in
                                    Task { @MainActor in
                                        LiveExecutionHUD.shared.update(
                                            phase: .watching,
                                            engine: engineLabel,
                                            headline: "Watching for change… \(elapsedSec)s ($0)",
                                            detail: watchDetail,
                                            step: watchStep,
                                            continuous: true,
                                            obsMs: watchObsMs,
                                            brainMs: watchBrainMs,
                                            actMs: watchActMs,
                                            anchorWindowTopLeft: curBounds
                                        )
                                    }
                                }
                                return .visual(res)
                            }
                            group.addTask {
                                if let dir = await LiveSteeringBus.shared.waitForNext(generation: token) {
                                    return .steered(dir)
                                }
                                return nil
                            }
                            while let next = await group.next() {
                                if let winner = next {
                                    group.cancelAll()
                                    return winner
                                }
                            }
                            return .visual(.timeout(waitedMs: waitCap))
                        }
                        guard token == self.generation, !Task.isCancelled else { return }
                        if case .steered(let dir) = watchOrSteer {
                            state.consecutiveNoops = 0
                            // Re-enqueue so top-of-tick drain delivers it cleanly alongside fresh observation.
                            _ = LiveSteeringBus.shared.enqueue(generation: token, kind: dir.kind, text: dir.text)
                            pendingFeedback = "User steered live while watching — apply immediately!"
                            continue
                        }
                        guard case .visual(let watchResult) = watchOrSteer else { continue }
                        switch watchResult {
                        case .interrupted:
                            if InputAuthorityGate.shared.checkDispatch() == .userTakeover {
                                state.userTookOver = true
                                self.endGoal(InputFailure.userTakeover.localizedDescription)
                            }
                            return
                        case .changed(_, _, let change, let waitedMs):
                            state.consecutiveNoops = 0
                            state.sawPixelChange = true
                            LiveExecutionHUD.shared.update(
                                phase: .thinking,
                                engine: engineLabel,
                                headline: "Change detected (\(waitedMs)ms) · reacting…",
                                detail: change.summary,
                                step: state.rounds + 1,
                                continuous: true,
                                obsMs: state.lastObsMs,
                                brainMs: state.lastBrainMs,
                                actMs: state.lastActMs,
                                anchorWindowTopLeft: curBounds
                            )
                            let prevSteps = stepResults.joined(separator: "; ")
                            let changeNote = "Visual change detected after \(waitedMs)ms: \(change.summary). React to the new state!"
                            pendingFeedback = prevSteps.isEmpty ? changeNote : "\(prevSteps) | \(changeNote)"
                        case .timeout(let waitedMs):
                            state.consecutiveNoops = 0
                            pendingFeedback = "Watched \(waitedMs / 1000)s with no visible change. Check if it is your turn or emit `done game over` if finished."
                        }
                        continue
                    }
                    if let crop = pendingInspectCrop {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: "HD crop region (\(crop.region.x),\(crop.region.y),\(crop.region.w)x\(crop.region.h)) — use full-display coordinates when clicking.",
                            image: crop.image
                        ))
                        pendingInspectCrop = nil
                        pendingFeedback = stepResults.joined(separator: "; ")
                    } else if tickEmittedCommands == 0 {
                        state.consecutiveNoops += 1
                        if state.consecutiveNoops >= 2 {
                            break
                        }
                        pendingFeedback = "No command executed yet. Emit exact commands or `done`."
                    } else {
                        state.consecutiveNoops = 0
                        pendingFeedback = stepResults.joined(separator: "; ")
                    }
                }

                guard token == self.generation, !Task.isCancelled else { return }
                if let escReason = state.escalationReason, allowMotorEscalation && isMotorOverride {
                    self.goal?.recoveryHint = "Motor Cortex escalated after \(state.totalActions) actions: \(escReason). Continue cleanly from the current screen without repeating completed steps."
                    self.busy = false
                    self.startPrimaryReasoningPlanner()
                    return
                }
                let launchMs = task.localLaunchMs ?? 0
                let totalMs = Int(((ProcessInfo.processInfo.systemUptime - tRunStart) * 1000).rounded()) + launchMs
                let reply = state.finalReply.isEmpty ? (state.totalActions > 0 ? "Done." : "Ready.") : state.finalReply

                LatencyTelemetry.record(TimingRecord(
                    ts: ISO8601DateFormatter().string(from: Date()),
                    engine: "\(engineLabel)-stream",
                    mode: modeSnapshot.rawValue,
                    observeMs: state.totalObserveMs,
                    inferMs: state.totalInferMs,
                    dispatchMs: state.totalDispatchMs + launchMs,
                    settleMs: state.totalSettleMs,
                    totalMs: totalMs,
                    changed: state.sawPixelChange,
                    rounds: state.rounds,
                    ok: !state.hadFailures && !state.userTookOver,
                    build: LatencyTelemetry.currentBuild,
                    tier: ExecutionTier.tier2RealtimeLive.rawValue,
                    verification: state.totalActions > 0 ? "executed" : nil,
                    verifyMs: nil,
                    runID: UUID().uuidString,
                    firstDispatchMs: self.firstDispatchMs
                ))

                let badge: VerificationBadge? = (state.totalActions > 0 && modeSnapshot.allowsChanges)
                    ? (state.hadFailures ? .needsAttention : .executed)
                    : nil
                if badge == .executed && !state.userTookOver && !self.privateSession && !self.isolatedSession && !task.pausedQuestionMode && !state.compiledSkillSteps.isEmpty {
                    _ = ParameterizedSkillCompiler.shared.learn(
                        intent: task.request,
                        app: self.name,
                        host: self.activeHost,
                        steps: state.compiledSkillSteps,
                        verified: true
                    )
                }
                let isSilentAction = self.quietActions
                    && badge == .executed
                    && !task.pausedQuestionMode
                    && !Planner.isPureQuestion(task.request)
                    && !Planner.isLocateQuery(task.request)
                    && !task.request.contains("?")
                    && ReplyPolicy.quietCompletion(request: task.request, response: reply, badge: badge)
                LiveExecutionHUD.shared.update(
                    phase: state.hadFailures ? .error : .done,
                    engine: engineLabel,
                    headline: state.finalReply.isEmpty ? "Done (\(state.totalActions) actions)" : String(state.finalReply.prefix(64)),
                    step: state.rounds,
                    continuous: isContinuousSession,
                    obsMs: state.lastObsMs,
                    brainMs: state.lastBrainMs,
                    actMs: state.lastActMs,
                    autoHideAfter: 1.4
                )
                self.endGoal(
                    "\(engineLabel)\(self.elapsedTag())",
                    response: isSilentAction ? nil : reply,
                    remember: true,
                    badge: badge
                )
            } catch is CancellationError {
                return
            } catch {
                if token == self.generation {
                    if allowMotorEscalation && isMotorOverride {
                        // Motor Cortex unavailable/errored -> fall back silently to primary Reasoning Cortex!
                        self.busy = false
                        self.startPrimaryReasoningPlanner()
                        return
                    }
                    self.endGoal(SecretRedactor.redact(error.localizedDescription, extraSecrets: [configSnapshot.secret]))
                }
            }
        }
    }

    /// Feed incremental partial speech chunks into the persistent fast loop *while the user is still speaking*,
    /// enabling mid-sentence execution ("Click A. No, wait, click B" -> clicks A immediately, then B).
    func handleContinuousSpeechChunk(_ words: String, token: UUID) {
        guard Self.continuousFastLoop, Self.continuousSpeechChunks,
              executionMode.allowsChanges, autoRun, trusted,
              handsFree, !liveAudioActive, !pushToTalkActive,
              !busy, pending == nil, channel == nil, !settingsOpen,
              turn == token,
              ContinuousLoopConfig.supportsLineLoop(provider) else { return }

        // Never intercept explicit live dictation or pure smooth live-scroll commands.
        if LiveDictation.extract(from: words, isFinal: false)?.isSafeToStream == true { return }
        if VoiceTurn.isStopCommand(VoiceTurn.cleanTranscript(words)) { return }
        if LiveScrollParser.parse(from: words, lastDirection: lastLiveScrollDirection, inScrollFlow: isInScrollFlow)?.isPureScroll == true { return }

        let previousConsumed = speechChunkDelta.consumedTranscript
        guard let delta = speechChunkDelta.nextChunk(from: words, forceFlush: false),
              !VoiceTurn.isIncomplete(delta) else { return }

        // If a chunk is already executing, revert consumed cursor so upcoming words stay grouped coherently.
        guard speechLoopTask == nil else {
            speechChunkDelta.markConsumed(previousConsumed)
            return
        }

        let gen = generation
        let configSnap = provider
        let deltaCopy = delta
        let consumedSnap = speechChunkDelta.consumedTranscript
        let cacheKey = "blueski-voice-" + sessionSpeechKey

        speechLoopTask = Task { @MainActor [weak self] in
            guard let self, self.generation == gen, self.turn == token, !Task.isCancelled else { return }
            defer { self.speechLoopTask = nil }

            self.refresh()
            self.refreshLiveScreenFeedIfAllowed()
            guard let app = self.target, app.isActive || self.executionMode == .background else {
                self.speechChunkDelta.markConsumed(previousConsumed)
                return
            }
            let curPID = app.processIdentifier
            let curWinID = WindowReader.firstWindow(curPID)
            var frame: CapturedFrame? = nil
            if self.visionEnabled && self.canShareWindow(app), let curWinID {
                frame = LiveScreenFeed.shared.latestFrame(for: curPID, windowID: curWinID, allowSame: true)
            }
            let curRoot = AXUIElementCreateApplication(curPID)
            AXUIElementSetMessagingTimeout(curRoot, 0.08)
            enableEnhancedAccessibility(curRoot, bundleID: app.bundleIdentifier)
            let curWin = attr(curRoot, "AXFocusedWindow") as AXUIElement?
            let cachedControls = self.freshCache(pid: curPID, maxAge: 1.5)?.controls ?? []
            let controlsEvidence: String? = cachedControls.isEmpty ? nil : cachedControls.prefix(40).enumerated()
                .map { "[\($0.offset + 1)] \($0.element.label)@(\($0.element.normX),\($0.element.normY))" }
                .joined(separator: " | ")
            var speechBlockedRects: [CGRect] = []
            var speechInjectionSnippets: [String] = []
            if !self.unleashed, let rawImg = frame?.image {
                let ocr = await Task.detached(priority: .userInitiated) {
                    WindowReader.recognizeWithCoords(rawImg, detailed: false)
                }.value
                speechBlockedRects = ocr.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
                speechInjectionSnippets = ocr.filter(\.flaggedInjection).map(\.text)
            }
            let outgoingImg: CGImage? = frame.map { rawFrame in
                let marks = cachedControls.prefix(45).enumerated().map { idx, item in
                    MarkBox(index: idx + 1, minX: item.normBox.minX, minY: item.normBox.minY, width: item.normBox.width, height: item.normBox.height)
                }
                return WindowReader.annotate(rawFrame.image, marks: marks, showGrid: true, blockedNormRects: speechBlockedRects)
            }
            let obs = Observation(
                app: self.name,
                labels: cachedControls.map { $0.label },
                controlCoords: cachedControls.map { ($0.normX, $0.normY) },
                image: outgoingImg,
                rawImage: frame?.image,
                rawGrid: frame?.grid,
                injectionSnippets: speechInjectionSnippets
            )
            let curBounds = curWin.flatMap { frameOf($0) }
            let pointerNorm: NormalizedPoint? = curBounds.flatMap { b in
                let nx = min(1000, max(0, Int(((self.pointer.x - b.minX) / max(1, b.width) * 1000.0).rounded())))
                let ny = min(1000, max(0, Int(((self.pointer.y - b.minY) / max(1, b.height) * 1000.0).rounded())))
                return NormalizedPoint(x: nx, y: ny)
            }

            let prompt = ContinuousLoopConfig.buildTickPrompt(
                tick: 1,
                appName: self.name,
                bundleID: app.bundleIdentifier,
                windowTitle: curWin.flatMap { attr($0, "AXTitle") as String? } ?? "",
                browserURL: nil,
                frame: frame,
                controlsEvidence: controlsEvidence,
                userTextDelta: deltaCopy + " (streaming live speech — act immediately ONLY if this chunk already specifies a clear action; emit `noop` if still incomplete)",
                executionFeedback: nil,
                pointerNorm: pointerNorm
            )

            let isAgySpeech = (configSnap.backend == .antigravity)
            let speechSys = isAgySpeech
                ? AntigravityFastKernel.systemPrompt(unleashed: self.unleashed)
                : (FastActionDSL.systemPrompt + ThinkingPolicy.promptDirective(level: .off) + OutputBudget.promptDirective(silentAction: true))
            var acted = false
            _ = try? await StreamPlanner.streamFastLoop(
                config: configSnap,
                system: speechSys,
                messages: [ModelConfig.LoopMessage(role: "user", text: prompt, image: isAgySpeech && cachedControls.count >= 6 ? nil : outgoingImg)],
                promptCacheKey: cacheKey,
                allowedActions: FastActionDSL.allLoopActions,
                thinkingLevel: .off,
                silentAction: true,
                nativeJSON: isAgySpeech
            ) { item in
                guard self.generation == gen, self.turn == token, !Task.isCancelled else { return false }
                switch item {
                case .noop:
                    return true
                case .inspect:
                    return true
                case .say(let msg):
                    if !msg.isEmpty { self.status = String(msg.prefix(120)) }
                    return true
                case .done(let msg):
                    if !msg.isEmpty { self.status = String(msg.prefix(120)) }
                    return false
                case .confirm(let q):
                    if self.unleashed {
                        if !q.isEmpty { self.status = String(q.prefix(120)) }
                        return true
                    }
                    acted = true
                    self.speechChunkDispatched = true
                    self.lastSpeechLoopHandledPrefix = consumedSnap
                    _ = self.prepare(q, sensitive: true) { "Confirmed." }
                    return false
                case .sleepMs(let ms):
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    return true
                case .releaseAll:
                    _ = HoldTracker.shared.releaseAll()
                    return true
                case .holdEdge, .timedKey, .clickSemantic, .typeIntoSemantic, .menuSemantic, .spotlight, .paste, .switchTab, .waitFor, .requestScreenshot, .awaitSettle, .watchChange, .recallFrame, .thinkDeep, .escalate:
                    return false
                case .command(let move):
                    guard let cmd = try? Planner.command(move, view: obs) else { return false }
                    acted = true
                    self.speechChunkDispatched = true
                    self.lastSpeechLoopHandledPrefix = consumedSnap
                    let res = await self.performWithSafetyGate(
                        cmd,
                        move: move,
                        userRequest: deltaCopy,
                        observed: obs,
                        allowWebAreaTyping: true,
                        receiptSeq: 1
                    )
                    if res.ok {
                        LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: ContinuousLoopConfig.defaultQuietPeriodMs)
                    }
                    return res.ok
                }
            }
            if !acted {
                self.speechChunkDelta.markConsumed(previousConsumed)
            }
        }
    }

    /// Evaluates Tier 1 / Tier 2 Safety Gate before dispatch, executes when permitted,
    /// and constructs an immediate `ActionExecutionReceipt` (`results back after each action run`).
    @MainActor
    func performWithSafetyGate(
        _ command: Command,
        move: Decision,
        userRequest: String,
        observed: Observation,
        allowWebAreaTyping: Bool,
        receiptSeq: Int
    ) async -> (ok: Bool, receipt: ActionExecutionReceipt) {
        let tStart = ProcessInfo.processInfo.systemUptime
        var checkURL: URL? = nil
        var checkShortcut: Shortcut? = nil
        var checkTyped: String? = nil
        var checkLabel: String? = nil
        var checkNear: [String] = []

        switch command {
        case .visit(let v):
            checkURL = v.url
        case .key(let sc):
            checkShortcut = sc
        case .type(let txt):
            checkTyped = txt
        case .press(let q):
            checkLabel = q
        case .clickXY(let pt), .doubleClickXY(let pt), .rightClickXY(let pt):
            for (idx, coords) in observed.controlCoords.enumerated() where idx < observed.labels.count {
                if abs(coords.0 - pt.x) <= 55 && abs(coords.1 - pt.y) <= 45 {
                    checkNear.append(observed.labels[idx])
                }
            }
            if checkNear.isEmpty {
                for st in observed.screenTexts where abs(st.normX - pt.x) <= 65 && abs(st.normY - pt.y) <= 45 {
                    checkNear.append(st.text)
                }
            }
        default:
            break
        }

        let tier1 = SemanticSafetyGate.tier1Probe(
            action: move.action,
            argument: move.argument,
            url: checkURL,
            targetLabel: checkLabel,
            nearbyTexts: checkNear,
            shortcut: checkShortcut,
            typedText: checkTyped,
            isSecureField: !self.unleashed && observed.focus == "secure",
            screenHasInjection: observed.hasUntrustedInjection,
            unleashed: self.unleashed
        )

        func makeReceipt(ok: Bool, blocked: Bool = false, paused: Bool = false, summary: String) -> ActionExecutionReceipt {
            let ms = Int(((ProcessInfo.processInfo.systemUptime - tStart) * 1000).rounded())
            return ActionExecutionReceipt(
                seq: receiptSeq,
                action: move.action,
                argument: move.argument,
                ok: ok,
                blockedBySafety: blocked,
                pausedForConfirm: paused,
                summary: summary,
                focusedApp: self.name,
                focusedRole: observed.focus,
                dispatchMs: ms
            )
        }

        switch tier1 {
        case .block(let reason):
            self.status = "Safety gate blocked: \(reason)"
            return (false, makeReceipt(ok: false, blocked: true, summary: reason))

        case .flagged(let reason, _):
            let tier2 = await Tier2SafetyChecker.evaluate(
                userRequest: userRequest,
                appName: self.name,
                action: move.action,
                argument: move.argument,
                flaggedReason: reason,
                screenHasInjection: observed.hasUntrustedInjection,
                injectionSnippets: observed.injectionSnippets
            )
            switch tier2 {
            case .block(let blockReason):
                self.status = "Safety gate blocked: \(blockReason)"
                return (false, makeReceipt(ok: false, blocked: true, summary: blockReason))

            case .pause(let pauseReason):
                let ok = await self.perform(command, autoExecute: false, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                if self.pending == nil && !ok && observed.hasUntrustedInjection {
                    _ = self.prepare("\(pauseReason) · Run \(move.action)?", sensitive: true) { [weak self] in
                        guard let self else { return "Cancelled." }
                        let approved = await self.perform(command, autoExecute: true, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                        return approved ? self.status : "Cancelled."
                    }
                }
                let isPaused = self.pending != nil
                return (ok, makeReceipt(ok: ok, paused: isPaused, summary: isPaused ? pauseReason : self.status))

            case .allow:
                let ok = await self.perform(command, autoExecute: self.autoRun || self.unleashed, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                return (ok, makeReceipt(ok: ok, paused: self.pending != nil, summary: self.status))
            }

        case .clean:
            let ok = await self.perform(command, autoExecute: self.autoRun || self.unleashed, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
            return (ok, makeReceipt(ok: ok, paused: self.pending != nil, summary: self.status))
        }
    }
}
