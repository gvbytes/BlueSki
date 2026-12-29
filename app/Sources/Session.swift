import AppKit
import AVFoundation
import SwiftUI

/// Three-state post-action verification transparency for asynchronous real-time turns.
enum VerificationBadge: String, Equatable, Sendable {
    case executed = "Executed"
    case verified = "Verified"
    case needsAttention = "Needs attention"
}

@MainActor final class Session: ObservableObject {
    @Published var provider = ModelConfig()
    @Published var agents = false
    @Published var settingsOpen = false
    @Published var channel:AgentConnection?
    let socket = AgentSocket()
    var showAgent:(()->Void)?
    var agentTimer:Task<Void,Never>?
    var agentAction:(() async throws -> (String,String?))?
    let speaker = AVSpeechSynthesizer()
    @Published var quietActions = UserDefaults.standard.object(forKey:"quietActions") as? Bool ?? true {
        didSet {UserDefaults.standard.set(quietActions,forKey:"quietActions")}
    }
    @Published var readReplies = false {
        didSet {
            if !readReplies {RealtimeAudio.shared.flushPlayback()}
        }
    }
    @Published var speaking = false
    @Published var text = ""
    @Published var goal:Goal?
    @Published var visionEnabled:Bool = {
        if UserDefaults.standard.object(forKey:"windowVision") != nil {
            return UserDefaults.standard.bool(forKey:"windowVision")
        }
        return CGPreflightScreenCaptureAccess()
    }() {
        didSet {prewarmTask?.cancel(); windowCache = nil; UserDefaults.standard.set(visionEnabled,forKey:"windowVision")}
    }
    @Published var autoRun:Bool = {
        if UserDefaults.standard.object(forKey:"autoRun") != nil {
            return UserDefaults.standard.bool(forKey:"autoRun")
        }
        return true
    }() {
        didSet {UserDefaults.standard.set(autoRun,forKey:"autoRun")}
    }
    @Published var privateSession = false {
        didSet {
            guard oldValue != privateSession else {return}
            if privateSession && liveAudioActive {stopNativeRealtimeVoice()}
            conversation = []
            taskContext.clear()
            prewarmTask?.cancel()
            windowCache = nil
            pendingCameraImage = nil
            capturedPointerAtRelease = nil
            liveBurstUntil = 0
            forget()
            HarnessRuntime.shared.reset()
            GeminiLiveClient.shared.reset()
        }
    }
    @Published var executionMode:ExecutionMode = .drive
    var demoRestoreMode:ExecutionMode? = nil
    @Published var pushToTalkActive = false
    @Published var activeHost = ""
    var conversation:[String] = []
    var taskContext = TaskContext()
    var recentSite = RecentSite()
    var lastSubmitted = ""
    var lastScroll:(direction:Int, amount:Int, at:TimeInterval)?
    var activeReflex:(id:String, intent:String, app:String, host:String)?
    var actionStartTime:TimeInterval = 0
    var firstDispatchMs:Int?
    var conversationMemory = ConversationMemory()
    var openMicWindow = OpenMicWindow()
    var recentSkillSteps: [String] = []
    var earlyPrefetchedApps: Set<String> = []
    var lastASRUncertaintyNote: String? = nil
    struct PausedGoalSnapshot {
        let request:String
        let history:[String]
        let taskContextBlock:String
        let appName:String
        let host:String
        let actionsCompleted:Int
        let partialTypedPrefix:String
        let visualHost:String?
        let pausedAt:TimeInterval
    }
    @Published var hasPausedGoal = false
    var pausedGoal:PausedGoalSnapshot?
    var taskAgendaStack = TaskAgendaStack()
    struct CapturedPointer {
        let point:CGPoint
        let at:TimeInterval
    }
    var capturedPointerAtRelease:CapturedPointer?
    var liveBurstUntil:TimeInterval = 0

    func capturePointerForSpeechEnd(now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        capturedPointerAtRelease = CapturedPointer(point:CGEvent(source:nil)?.location ?? .zero, at:now)
    }

    func consumeEffectivePointer(
        fallback:CGPoint? = nil,
        now:TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxAge:TimeInterval = 3.0
    ) -> CGPoint {
        defer {capturedPointerAtRelease = nil}
        if let cap = capturedPointerAtRelease, now - cap.at <= maxAge {
            return cap.point
        }
        return fallback ?? (CGEvent(source:nil)?.location ?? .zero)
    }

    func markLiveActionBurst(now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        liveBurstUntil = max(liveBurstUntil, now + 2.0)
    }
    struct WindowCache {
        let pid:pid_t
        let windowID:CGWindowID?
        let controls:[Control]
        let ocr:[ScreenText]
        let image:CGImage?
        let page:PageInfo
        let at:TimeInterval
    }
    var windowCache:WindowCache?
    var prewarmTask:Task<Void,Never>?
    var decide:((Goal,Observation) async throws -> Decision)?
    @Published var status = "Describe a task or ask about this window."
    @Published var target = NSWorkspace.shared.frontmostApplication
    @Published var controls:[Control] = []
    @Published var listening = false
    @Published var micLevel:Double = 0
    @Published var submitPulseID = UUID()
    @Published var busy = false
    @Published var expanded = false
    @Published var toastVisible = false
    var toastTask:Task<Void,Never>?
    @Published var approval = ""
    @Published var help = false
    @Published var trusted = AXIsProcessTrusted()
    @Published var focus = UUID()
    @Published var output = ""
    @Published var outputTitle = ""
    @Published var needsScreen = false
    var snapshot = ""
    var snapshotID:CGWindowID?
    func forget() {output = "";snapshot = "";snapshotID = nil;needsScreen = false}
    func inspect(_ command:Command) async -> Bool {
        guard let app = target,app.isActive else {status = "Choose a window first.";return false}
        let pid = app.processIdentifier
        clear();output = "";needsScreen = false
        do {
            if command == .read || snapshot.isEmpty || WindowReader.firstWindow(pid) != snapshotID {
                forget()
                guard CGPreflightScreenCaptureAccess() else {needsScreen = true;throw ScreenIssue.permission}
                status = "Reading the front window of "+name+"…"
                let id = WindowReader.firstWindow(pid)
                let result = try await WindowReader.read(pid)
                try Task.checkCancellation()
                guard app.isActive, id != nil, WindowReader.firstWindow(pid) == id else {throw ScreenIssue.window}
                snapshot = result;snapshotID = id
            }
            outputTitle = "WINDOW TEXT"
            output = snapshot
            switch command {
            case .ask(let q):
                status = "Thinking on device…"
                let result = try await LocalBrain.answer(q,text:snapshot)
                try Task.checkCancellation()
                guard app.isActive, WindowReader.firstWindow(pid) == snapshotID else {forget();throw ScreenIssue.window}
                outputTitle = "LOCAL AI  ·  CHECK IMPORTANT DETAILS"
                output = result
            case .search(let q):
                outputTitle = "MATCHING LINES"
                let lines = snapshot.components(separatedBy:.newlines).filter{$0.localizedCaseInsensitiveContains(q)}
                output = lines.isEmpty ? "No matching text." : lines.joined(separator:"\n")
            default:break
            }
            status = "Using a snapshot of "+name+". Read again to refresh."
            return true
        } catch {
            if !Task.isCancelled {status = error.localizedDescription}
            return false
        }
    }
    let marks = Marks()
    let companion = CompanionOverlay()
    let confirmPill = ConfirmPillController()
    let camera = CameraController()
    var pendingCameraImage:CGImage?
    let voice:SpeechSource
    private var persistUnleash = false
    @Published var unleashed = false {
        didSet {
            if persistUnleash {
                UserDefaults.standard.set(unleashed, forKey:SafetyGuard.unleashKey)
            }
        }
    }
    init(source:SpeechSource? = nil, loadSavedProvider:Bool = false) {
        voice = source ?? CompositeVoice()
        voice.onLevel = { [weak self] level in
            guard let self else {return}
            self.micLevel = AudioLevelNormalizer.smoothed(current:self.micLevel, target:level)
        }
        voice.contextualStringsProvider = { [weak self] in
            guard let self else {
                return DynamicSpeechBias.buildContextualStrings(axLabels: [], windowTitle: nil, browserHost: nil)
            }
            let cached = self.freshCache(pid: self.target?.processIdentifier ?? 0, maxAge: 5.0)
            let menuTitles: [String] = {
                guard let app = self.target, self.trusted else { return [] }
                return OSActionGraph.harvestMenuActions(pid: app.processIdentifier, bundleID: app.bundleIdentifier, unleashed: self.unleashed)
                    .prefix(30).map(\.title)
            }()
            let labels = (cached?.controls ?? self.controls).map(\.label) + menuTitles
            let ocr = (cached?.ocr ?? []).map(\.text)
            let skills = RoutineStore.shared.allRoutines().map(\.name)
            let running = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap(\.localizedName)
            return DynamicSpeechBias.buildContextualStrings(
                axLabels: labels,
                windowTitle: self.target?.localizedName,
                browserHost: self.activeHost.isEmpty ? nil : self.activeHost,
                ocrTexts: ocr,
                skillNames: skills,
                runningApps: running,
                installedApps: DynamicSpeechBias.discoverInstalledAppNames()
            )
        }
        if loadSavedProvider {
            SpeechHesitationGate.shared.registerOnsetHook {
                LiveScreenFeed.shared.captureSpeechOnset()
            }
            persistUnleash = true
            unleashed = SafetyGuard.isUnleashed()
            let saved = ModelConfig.loadSaved()
            provider = saved
            if UserDefaults.standard.string(forKey:"selectedBackend") == nil {
                let hasCodexAuth = FileManager.default.fileExists(atPath:NSHomeDirectory()+"/.codex/auth.json")
                if CLILocator.binary(for:.codexCLI) != nil && hasCodexAuth {
                    provider.backend = .codexCLI
                    provider.model = CLILocator.defaultModel(for:.codexCLI)
                } else if CLILocator.binary(for:.antigravity) != nil {
                    provider.backend = .antigravity
                    provider.model = CLILocator.defaultModel(for:.antigravity)
                }
            }
            let stt = STTEngineKind.selected
            if stt != .apple && LocalSTTConfig.isAvailable(stt) {
                WarmLocalSTTServer.shared.prewarm(engine:stt)
            }
        }
    }
    @Published var handsFree = false

    func setUnleashed(_ on:Bool) {
        guard unleashed != on else {return}
        unleashed = on
        windowCache = nil
        if on {
            autoRun = true
            status = "Unleash ON · full unrestricted access (no confirmations or blocks)."
            refreshLiveScreenFeedIfAllowed()
            if pending != nil {
                confirm()
            }
        } else {
            status = "Unleash OFF · safety confirmations & blocks restored."
            refreshLiveScreenFeedIfAllowed()
        }
    }

    func toggleUnleash() {
        setUnleashed(!unleashed)
    }
    var forceContinuousLoop = false
    var isolatedSession = false
    var headlessCLIMode = false
    var cliMaxSeconds: TimeInterval? = nil
    var cliMaxTicks: Int? = nil
    var onEmergencyStopHook: (() -> Void)? = nil
    @Published var liveAudioActive = false
    @Published var inputPausedByHotkey = false
    var activeFeedbackLedger: ActionFeedbackLedger?
    var onActivateTakeoverTap: ((Bool) -> Void)?
    @Published var verificationState:VerificationBadge?
    @Published var heard = ""
    var voiceTask:Task<Void,Never>?
    var liveVideoTask:Task<Void,Never>?
    var speechLoopTask:Task<Void,Never>?
    var speechChunkDelta = SpeechChunkDelta()
    var speechChunkDispatched = false
    var lastSpeechLoopHandledPrefix = ""
    var liveScrollChain = 0
    var lastLiveScrollDirection:LiveScrollDirection?
    var lastLiveScrollAt:TimeInterval = 0
    var liveScrollStepCount = 0
    var liveScrollPendingSteps:[LiveScrollStep] = []
    var liveScrollTask:Task<Void,Never>?
    var isInScrollFlow:Bool {
        lastLiveScrollAt > 0 && (ProcessInfo.processInfo.systemUptime - lastLiveScrollAt <= 10.0)
    }
    var sessionSpeechKey = UUID().uuidString
    var lastInterruptMs:Int = 0
    var turn = UUID()
    var liveTurnGeneration = UUID()
    var lastCompletedVerifyToken = UUID()

    static var nativeRealtimeVoice:Bool {
        if UserDefaults.standard.object(forKey:"nativeRealtimeVoice") != nil {
            return UserDefaults.standard.bool(forKey:"nativeRealtimeVoice")
        }
        return false
    }

    static var liveMediaConsentAccepted:Bool {
        get { UserDefaults.standard.bool(forKey:"liveMediaConsentAccepted") }
        set { UserDefaults.standard.set(newValue, forKey:"liveMediaConsentAccepted") }
    }
    var liveDictationActive = false
    var liveDictationCommitted = ""
    var liveDictationDesired = ""
    var liveDictationTask:Task<Void,Never>?
    var liveDictationTarget:InputTarget?
    var liveDictationAllowWeb = false
    var liveDictationShiftReturn = false
    var steps:[Command] = []
    var pending:(() async throws -> String)?
    var movePanel:((Bool)->Void)?
    var panelContains:((CGPoint)->Bool)?
    var pointer = CGPoint.zero
    var returning = false
    func restorePanel() {
        if returning {returning = false;movePanel?(false)}
    }
    func updatePermission() {
        let now = AXIsProcessTrusted()
        if now != trusted {
            trusted = now
            status = now ? "Accessibility enabled. Choose your target app." : "Accessibility is off. Enable access to control apps."
        }
    }
    func requestPermission() {
        let options = ["AXTrustedCheckOptionPrompt":true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
    var run:Task<Void,Never>?
    var generation = UUID()
    var scannedWindow:AXUIElement?
    var ownLaunch = false
    var name:String {target?.localizedName ?? "Select an app"}
    func flashToast(duration:TimeInterval = 2.6) {
        toastTask?.cancel()
        toastVisible = true
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds:UInt64(duration * 1_000_000_000))
            guard let self, !Task.isCancelled else {return}
            if !self.busy && self.pending == nil && self.channel == nil {
                self.toastVisible = false
            }
        }
    }
    func clear(keepCompanion:Bool = false) {
        marks.clear()
        if !keepCompanion {companion.hide()}
        confirmPill.dismiss()
        controls = []
        scannedWindow = nil
    }
    func stop(_ message:String = "Stopped.") {
        let tCancel = ProcessInfo.processInfo.systemUptime
        let wasActive = busy || liveAudioActive || goal != nil || run != nil
        if let restore = demoRestoreMode {
            executionMode = restore
            demoRestoreMode = nil
        }
        SpeculativeEngine.shared.cancel()
        onActivateTakeoverTap?(false)
        _ = HoldTracker.shared.releaseAll()
        InputAuthorityGate.shared.revoke()
        inputPausedByHotkey = false
        activeFeedbackLedger = nil
        prewarmTask?.cancel(); prewarmTask = nil
        speechLoopTask?.cancel(); speechLoopTask = nil
        speechChunkDelta.reset()
        speechChunkDispatched = false
        lastSpeechLoopHandledPrefix = ""
        sessionSpeechKey = UUID().uuidString
        liveScrollChain &+= 1
        liveScrollTask?.cancel(); liveScrollTask = nil
        liveScrollPendingSteps.removeAll()
        lastLiveScrollDirection = nil
        lastLiveScrollAt = 0
        liveScrollStepCount = 0
        LiveScreenFeed.shared.stop()
        LocalScreenWatcher.shared.cancel()
        earlyPrefetchedApps.removeAll()
        lastASRUncertaintyNote = nil
        OpenAIResponsesSocket.shared.close()
        stopNativeRealtimeVoice()
        HarnessRuntime.shared.cancelActive()
        GeminiLiveClient.shared.cancelActiveTurn()
        confirmPill.dismiss()
        companion.hide()
        LiveExecutionHUD.shared.hide()
        declineAgent();settingsOpen = false;camera.close();pendingCameraImage = nil
        if speaking {speaker.stopSpeaking(at:.immediate);speaking = false}
        recentSite = RecentSite()
        activeReflex = nil
        verificationState = nil
        lastCompletedVerifyToken = UUID()
        liveTurnGeneration = UUID()
        goal = nil;conversation = [];conversationMemory.clear();clearPausedGoal();taskContext.clear();SpeechHesitationGate.shared.clear();LiveSteeringBus.shared.clear();SpatialAnchorLedger.shared.reset();generation = UUID(); run?.cancel(); run = nil; steps = []; pending = nil; approval = ""
        busy = false; ownLaunch = false; handsFree = false; pushToTalkActive = false; voice.manualEndOfSpeech = false; pauseVoice(); clear(); forget(); restorePanel(); status = message; focus = UUID()
        if wasActive {
            lastInterruptMs = Int(((ProcessInfo.processInfo.systemUptime - tCancel) * 1000).rounded())
        }
        if !expanded {flashToast(duration:1.6)}
    }

    func clearPausedGoal() {
        pausedGoal = nil
        hasPausedGoal = false
        taskAgendaStack.clear()
    }

    func pauseTask(_ reason:String? = nil) {
        guard busy || goal != nil else {
            if !hasPausedGoal { status = "No active task to pause." }
            return
        }
        let keepListening = handsFree
        if let g = goal {
            pausedGoal = PausedGoalSnapshot(
                request: g.request,
                history: g.history,
                taskContextBlock: g.taskContextBlock,
                appName: name,
                host: activeHost,
                actionsCompleted: g.actionsCompleted > 0 ? g.actionsCompleted : g.history.count,
                partialTypedPrefix: g.partialTypedPrefix,
                visualHost: g.visualHost,
                pausedAt: ProcessInfo.processInfo.systemUptime
            )
            hasPausedGoal = true
        }
        SpeechHesitationGate.shared.clear()
        SpeculativeEngine.shared.cancel()
        speechLoopTask?.cancel(); speechLoopTask = nil
        HarnessRuntime.shared.cancelActive()
        GeminiLiveClient.shared.cancelActiveTurn()
        OpenAIResponsesSocket.shared.close()
        confirmPill.dismiss()
        companion.hide()
        LiveExecutionHUD.shared.hide()
        generation = UUID()
        run?.cancel(); run = nil
        steps = []; pending = nil; approval = ""
        goal = nil; busy = false; ownLaunch = false
        clear(); restorePanel()
        let doneCount = pausedGoal?.actionsCompleted ?? 0
        let msg = reason ?? (doneCount > 0 ? "Paused · \(doneCount) actions done. Say “continue” or ask a question." : "Paused · Say “continue” or ask a question.")
        status = msg
        focus = UUID()
        if !expanded {flashToast(duration:2.6)}
        if keepListening && handsFree { resumeVoice() }
    }

    func resumePausedGoal() {
        guard let snap = pausedGoal, !busy else {
            status = "No paused task to resume."
            return
        }
        clearPausedGoal()
        guard provider.ready else {status = AgentError.unavailable.localizedDescription; return}
        help = false; clear(); forget(); text = ""; steps = []
        var resumed = Goal(request: snap.request, previous: privateSession ? [] : conversationMemory.contextItems)
        resumed.history = snap.history
        resumed.actionsCompleted = snap.actionsCompleted
        resumed.taskContextBlock = snap.taskContextBlock
        resumed.visualHost = snap.visualHost
        resumed.partialTypedPrefix = snap.partialTypedPrefix
        resumed.reflexEligible = false
        resumed.recoveryHint = "Resuming paused task after \(snap.actionsCompleted) completed actions. Continue ONLY remaining steps; never replay completed actions."
        if !snap.partialTypedPrefix.isEmpty {
            resumed.recoveryHint += " Partial typed prefix already on screen: \"\(snap.partialTypedPrefix)\"."
        }
        goal = resumed
        if autoRun {expanded = false; toastVisible = true}
        startPlanner()
    }

    func askPausedReadOnlyQuestion(_ questionText:String) {
        guard let snap = pausedGoal, !busy, provider.ready else {return}
        help = false; clear(); text = ""; steps = []
        var askGoal = Goal(request: questionText, previous: privateSession ? [] : conversationMemory.contextItems)
        askGoal.pausedQuestionMode = true
        askGoal.pausedGoalSummary = "\(snap.request) (completed actions: \(snap.actionsCompleted)\(snap.partialTypedPrefix.isEmpty ? "" : ", partial typed: \"\(snap.partialTypedPrefix)\""))"
        askGoal.history = snap.history
        askGoal.reflexEligible = false
        goal = askGoal
        startPlanner()
    }

    func steerPausedGoal(_ updateText:String) {
        guard let snap = pausedGoal, !busy else {
            submit(updateText)
            return
        }
        clearPausedGoal()
        guard provider.ready else {status = AgentError.unavailable.localizedDescription; return}
        let combinedRequest = snap.request + "\nUser update: " + updateText
        help = false; clear(); forget(); text = ""; steps = []
        var steered = Goal(request: combinedRequest, previous: privateSession ? [] : conversationMemory.contextItems)
        steered.history = snap.history
        steered.actionsCompleted = snap.actionsCompleted
        steered.taskContextBlock = snap.taskContextBlock
        steered.visualHost = snap.visualHost
        steered.partialTypedPrefix = snap.partialTypedPrefix
        steered.reflexEligible = false
        steered.recoveryHint = "Apply the user's update from current progress (\(snap.actionsCompleted) completed). Never replay completed steps."
        goal = steered
        if autoRun {expanded = false; toastVisible = true}
        startPlanner()
    }

    /// Mid-Flight Live Steering: handles speech or text arriving while BlueSki is actively executing.
    /// Returns `true` if the active task stays running (so interrupt mic should stay armed), `false` if stopped/paused.
    @discardableResult
    func steerActiveGoal(_ rawText: String) -> Bool {
        guard busy, goal != nil else { return false }
        switch LiveSteeringClassifier.classify(rawText) {
        case .abort:
            stop("Stopped.")
            return false
        case .pause:
            pauseTask()
            return false
        case .status:
            let doneCount = goal?.actionsCompleted ?? goal?.history.count ?? 0
            status = "Working · \(doneCount) actions completed."
            return true
        case .ignore:
            return true
        case .steer(let update):
            LiveSteeringBus.shared.enqueue(generation: generation, kind: .steer, text: update)
            _ = CodexAppServer.shared.steerActiveTurn(text: "LIVE USER STEERING: \(update)")
            if var g = goal {
                let note = "\n[Live steering]: \(update)"
                g.taskContextBlock = String((g.taskContextBlock + note).suffix(1800))
                goal = g
            }
            status = "Steered · \(String(update.prefix(64)))"
            LiveExecutionHUD.shared.update(
                phase: .thinking,
                headline: "Steered: \(String(update.prefix(58)))",
                detail: "Injected live without restarting",
                step: (goal?.actionsCompleted ?? goal?.history.count ?? 0) + 1,
                continuous: true
            )
            if !expanded { flashToast(duration: 2.0) }
            return true
        case .sideQuestion(let question):
            LiveSteeringBus.shared.enqueue(generation: generation, kind: .sideQuestion, text: question)
            _ = CodexAppServer.shared.steerActiveTurn(text: "LIVE SIDE QUESTION (answer briefly without stopping task): \(question)")
            status = "Side question queued · \(String(question.prefix(58)))"
            return true
        case .detour(let detourRequest):
            pushDetourAndRun(detourRequest)
            return true
        }
    }

    /// Pause the active goal onto `taskAgendaStack` and run a temporary detour immediately.
    /// When the detour finishes cleanly, `endGoal` automatically restores the prior app and resumes the paused task.
    func pushDetourAndRun(_ detourRequest: String) {
        if let active = goal, !active.pausedQuestionMode {
            let item = PausedTaskItem(
                request: active.request,
                history: active.history,
                appBundleID: target?.bundleIdentifier,
                appName: name,
                host: activeHost,
                actionsCompleted: active.actionsCompleted > 0 ? active.actionsCompleted : active.history.count,
                pausedAt: ProcessInfo.processInfo.systemUptime
            )
            _ = taskAgendaStack.push(item)
        }
        let keepListening = handsFree
        SpeechHesitationGate.shared.clear()
        SpeculativeEngine.shared.cancel()
        speechLoopTask?.cancel(); speechLoopTask = nil
        HarnessRuntime.shared.cancelActive()
        GeminiLiveClient.shared.cancelActiveTurn()
        OpenAIResponsesSocket.shared.close()
        confirmPill.dismiss()
        companion.hide()
        generation = UUID()
        run?.cancel(); run = nil
        steps = []; pending = nil; approval = ""
        goal = nil; busy = false; ownLaunch = false
        clear(); restorePanel()
        handsFree = keepListening
        status = "Detour · \(String(detourRequest.prefix(56)))"
        LiveExecutionHUD.shared.update(
            phase: .thinking,
            headline: "Detour: \(String(detourRequest.prefix(56)))",
            detail: taskAgendaStack.isEmpty ? "" : "Will auto-resume paused task after",
            continuous: true
        )
        submit(detourRequest)
    }

    /// Auto-resume the most recent fresh paused task from `taskAgendaStack` after a detour completes.
    @discardableResult
    func resumeNextAgendaTaskIfFresh() -> Bool {
        guard !busy, goal == nil,
              let nextTask = taskAgendaStack.popFresh() else { return false }
        guard provider.ready else { return false }
        if let bid = nextTask.appBundleID,
           bid != target?.bundleIdentifier,
           let priorApp = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            priorApp.activate()
        }
        help = false; clear(); forget(); text = ""; steps = []
        var resumed = Goal(request: nextTask.request, previous: privateSession ? [] : conversationMemory.contextItems)
        resumed.history = nextTask.history
        resumed.actionsCompleted = nextTask.actionsCompleted
        resumed.reflexEligible = false
        let doneSummary = nextTask.history.suffix(6).joined(separator: "; ")
        resumed.recoveryHint = "[RESUMED TASK] Returning from detour to \(nextTask.appName). Continue ONLY unfinished work; never repeat completed actions (\(nextTask.actionsCompleted) done\(doneSummary.isEmpty ? "" : ": \(doneSummary)"))."
        goal = resumed
        status = "Resuming · \(String(nextTask.request.prefix(56)))"
        if autoRun { expanded = false; toastVisible = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard let self, self.goal?.request == nextTask.request, !self.busy else { return }
            self.refresh()
            self.startPlanner()
        }
        return true
    }
    /// F8 / Ctrl+Opt+F8: Pause keyboard & mouse control while keeping screen observation + voice running.
    func pauseInputOnly() {
        InputAuthorityGate.shared.pauseInput()
        _ = HoldTracker.shared.releaseAll()
        inputPausedByHotkey = true
        status = "Input paused (F8) · Watching & listening — press F9 to resume."
        LiveExecutionHUD.shared.update(phase: .paused, headline: "Input paused (F8) · Press F9 to resume", continuous: true)
        if !expanded { flashToast(duration: 2.2) }
    }

    /// F9: Resume keyboard & mouse control on a fresh fenced frame.
    func resumeInputOnly() {
        InputAuthorityGate.shared.resumeInput()
        inputPausedByHotkey = false
        activeFeedbackLedger?.noteUserTakeoverEnded()
        if hasPausedGoal && !busy {
            resumePausedGoal()
        } else {
            status = "Input resumed (F9)."
            if !expanded { flashToast(duration: 1.6) }
        }
    }

    /// Physical human input detected by the <1 ms marker tap during autonomous execution.
    func handleLiveTakeoverStart() {
        guard busy || goal != nil else { return }
        status = "Paused · You took control (auto-resumes after 1s quiet or F9)."
        LiveExecutionHUD.shared.update(phase: .paused, headline: "You took control · auto-resumes after 1s quiet", continuous: true)
        if !expanded { flashToast(duration: 2.0) }
    }

    /// Physical human activity settled for >= 1.0 s with zero held keys/buttons.
    func handleLiveTakeoverHandoff() {
        activeFeedbackLedger?.noteUserTakeoverEnded()
        if busy && !inputPausedByHotkey {
            status = "Control handed back · using fresh frame."
        }
    }

    func configureForHeadlessCLI(
        backend: Backend?,
        model: String?,
        thinking: ThinkingMode?,
        unleash: Bool,
        continuous: Bool,
        isolated: Bool,
        maxSeconds: TimeInterval,
        maxTicks: Int
    ) {
        persistUnleash = false
        headlessCLIMode = true
        forceContinuousLoop = continuous
        isolatedSession = isolated
        cliMaxSeconds = maxSeconds
        cliMaxTicks = maxTicks
        autoRun = true
        visionEnabled = CGPreflightScreenCaptureAccess()
        if unleash {
            SafetyGuard.processUnleashOverride = true
            unleashed = true
        }
        if let thinking {
            ThinkingMode.processOverride = thinking
        }
        if let backend {
            provider.backend = backend
            if model == nil || model?.isEmpty == true {
                provider.model = CLILocator.defaultModel(for: backend)
            }
        }
        if let model, !model.isEmpty {
            provider.model = model
        }
        if isolated {
            conversation = []
            taskContext.clear()
            conversationMemory = ConversationMemory()
        }
        LiveExecutionHUD.shared.suppressed = true
    }

    func emergencyStop() {
        InputAuthorityGate.shared.revoke()
        Events.releaseAllModifiers()
        stop("Emergency stop · F10 / Esc ×2")
        onEmergencyStopHook?()
    }
    func elapsedTag() -> String {
        guard actionStartTime > 0 else {return ""}
        let ms = Int(((ProcessInfo.processInfo.systemUptime - actionStartTime) * 1000).rounded())
        return ms >= 0 && ms < 120_000 ? " · \(ms) ms" : ""
    }
    /// Background pre-scan when panel shows or target switches so controls + 26ms OCR are already in RAM (0 ms wait).
    func prewarmWindow() {
        prewarmTask?.cancel()
        guard trusted, let app = target, app.isActive, !busy else {return}
        let pid = app.processIdentifier
        let winID = WindowReader.firstWindow(pid)
        let now = ProcessInfo.processInfo.systemUptime
        if let c = windowCache, c.pid == pid, c.windowID == winID, now - c.at < 1.2 {return}
        let canCapture = visionEnabled && canShareWindow(app) && CGPreflightScreenCaptureAccess()
        prewarmTask = Task { [weak self] in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root,0.12)
            enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
            let window:AXUIElement? = attr(root,"AXFocusedWindow")
            guard !Task.isCancelled, let window else {return}
            let focused:AXUIElement? = attr(root,"AXFocusedUIElement")
            if let focused {
                AXUIElementSetMessagingTimeout(focused, 0.08)
                let fRole:String = attr(focused,"AXRole") ?? ""
                let fSub:String = attr(focused,"AXSubrole") ?? ""
                if fRole == "AXSecureTextField" || fSub == "AXSecureTextField" {return}
            }
            async let foundControls = Task.detached(priority:.utility) {scan(window)}.value
            async let foundPage = Task.detached(priority:.utility) {BrowserContext.inspect(app:app, window:window)}.value
            var foundOCR:[ScreenText] = []
            var foundImage:CGImage? = nil
            if canCapture {
                if Self.continuousFastLoop {
                    LiveScreenFeed.shared.setPrivacyPaused(false)
                    if !LiveScreenFeed.shared.isStreaming {
                        await LiveScreenFeed.shared.start(pid:pid, bundleID:app.bundleIdentifier, maxEdge:ContinuousLoopConfig.liveFrameMaxEdge, fps:ContinuousLoopConfig.liveFrameFPS)
                    }
                    if let wid = winID, let fed = LiveScreenFeed.shared.latestFrame(for:pid, windowID:wid, allowSame:true) {
                        foundImage = fed.image
                    }
                }
                if foundImage == nil {
                    foundImage = try? await WindowReader.capture(pid, maxEdge:1280)
                }
                if let img = foundImage {
                    foundOCR = await Task.detached(priority:.utility) {WindowReader.recognizeWithCoords(img)}.value
                }
            }
            let cList = await foundControls
            let pInfo = await foundPage
            guard let self, !Task.isCancelled, !self.busy,
                  self.target?.processIdentifier == pid,
                  WindowReader.firstWindow(pid) == winID else {return}
            self.windowCache = WindowCache(pid:pid, windowID:winID, controls:cList, ocr:foundOCR, image:foundImage, page:pInfo, at:ProcessInfo.processInfo.systemUptime)
            if let host = pInfo.host {self.activeHost = host}
        }
    }
    func freshCache(pid:pid_t, maxAge:TimeInterval = 2.5) -> WindowCache? {
        guard !WindowReader.excluded(NSRunningApplication(processIdentifier:pid)?.bundleIdentifier), let c = windowCache, c.pid == pid,
              c.windowID == WindowReader.firstWindow(pid),
              ProcessInfo.processInfo.systemUptime - c.at <= maxAge else {return nil}
        return c
    }
    func refresh() {
        updatePermission()
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {return}
        if app.processIdentifier != target?.processIdentifier {
            prewarmTask?.cancel(); prewarmTask = nil
            if !ownLaunch {stop("Target changed. Ready for a new command.")}
            target = app
            windowCache = nil
            if !BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:app.localizedName ?? "") {
                activeHost = ""
            }
        }
    }
    func liveBrowserHost() -> String? {
        guard let app = target, BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:name) else {return nil}
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = freshCache(pid:app.processIdentifier), let host = cached.page.host {
            activeHost = host
            return host
        }
        if trusted {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root,0.08)
            if let window:AXUIElement = attr(root,"AXFocusedWindow") {
                let page = BrowserContext.inspect(app:app, window:window)
                if let u = page.url {
                    recentSite.record(u,pid:app.processIdentifier,now:now)
                    activeHost = page.host ?? ""
                    return page.host
                }
            }
        }
        return recentSite.activeHost(pid:app.processIdentifier, now:now)
    }
    func submit(_ value:String) {
        if busy && goal != nil && pending == nil && channel == nil && !settingsOpen {
            text = ""
            _ = steerActiveGoal(value)
            return
        }
        if handsFree {pauseVoice()}
        defer {resumeVoice()}
        guard !busy && pending == nil && channel == nil && !settingsOpen else {return}
        SpeechHesitationGate.shared.clear()
        // An older verification must never announce itself over the next command.
        lastCompletedVerifyToken = UUID()
        toastTask?.cancel()
        toastVisible = false
        verificationState = nil
        firstDispatchMs = nil
        let live = handsFree
        refresh()
        if live && !handsFree {return}
        if hasPausedGoal {
            let low = value.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
            if VoiceTurn.isStopCommand(low) || ["cancel","cancel task","discard"].contains(low) {
                clearPausedGoal()
                status = "Paused task cancelled."
                return
            }
            if VoiceTurn.isResumeCommand(low) {
                resumePausedGoal()
                return
            }
            if VoiceTurn.isStatusQuestion(low) {
                let doneCount = pausedGoal?.actionsCompleted ?? 0
                status = "Paused · \(doneCount) actions completed. Say “continue” or ask a question."
                return
            }
            if VoiceTurn.isPausedReadOnlyQuestion(low) {
                askPausedReadOnlyQuestion(value)
                return
            }
            if let revised = VoiceTurn.revision(value) {
                steerPausedGoal(revised)
                return
            }
        }
        if TaskAgendaStack.isDiscardPausedCommand(value) {
            taskAgendaStack.clear()
            clearPausedGoal()
            status = "Discarded paused tasks."
            if !expanded { flashToast(duration: 2.0) }
            return
        }
        if let source = LiveIntent.source(value,previewOpen:camera.isOpen,activeApp:name) {
            startLiveTask(value, source:source)
            return
        }
        if let triggerIntent = SoundTriggerParser.parse(value) {
            switch triggerIntent {
            case .add(let soundID, let actionPrompt):
                let rule = SoundTriggerStore.shared.add(soundIdentifier:soundID, actionPrompt:actionPrompt)
                SoundTriggerStore.shared.enabled = true
                SoundTriggerMonitor.shared.attach(session:self)
                SoundTriggerMonitor.shared.start()
                let label = SoundTriggerCatalog.displayName(for:rule.soundIdentifier)
                status = "Added sound trigger: \(label) → \(rule.actionPrompt.prefix(64))"
                if !expanded { flashToast(duration:3.5) }
                return
            case .disable:
                SoundTriggerStore.shared.enabled = false
                SoundTriggerMonitor.shared.stop()
                status = "Sound triggers turned off."
                return
            case .clear:
                SoundTriggerStore.shared.clearAll()
                SoundTriggerStore.shared.enabled = false
                SoundTriggerMonitor.shared.stop()
                status = "Cleared all sound triggers."
                return
            }
        }
        if LocalScreenWatcher.isCancelCommand(value) {
            LocalScreenWatcher.shared.cancel()
            status = "Screen watcher stopped."
            if !expanded { flashToast(duration:2.0) }
            return
        }
        if let spotCmd = SpotlightDriver.parseVoiceCommand(value) {
            guard executionMode.allowsChanges, trusted else {
                status = "Allow Accessibility to control macOS Spotlight."
                expanded = true
                return
            }
            let token = generation
            help = false; text = ""
            if autoRun || unleashed { expanded = false }
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.ownLaunch = true
                let ok = await SpotlightDriver.run(scope: spotCmd.scope, query: spotCmd.query, autoSubmit: spotCmd.autoSubmit)
                if ok && spotCmd.autoSubmit {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                self.ownLaunch = false
                self.refresh()
                self.windowCache = nil
                if ok {
                    let label = spotCmd.query.isEmpty ? "Spotlight (\(spotCmd.scope.rawValue))" : "Spotlight · \(spotCmd.query)"
                    self.status = label + self.elapsedTag()
                    if self.quietActions {
                        self.toastTask?.cancel()
                        self.toastVisible = false
                    } else if !self.expanded {
                        self.flashToast(duration: 1.5)
                    }
                    VoiceCues.shared.play(.done)
                } else {
                    self.status = "Spotlight didn't open — check ⌘ Space shortcut in System Settings."
                    if !self.expanded { self.flashToast(duration: 2.8) }
                }
            }
            return
        }
        if let watchSpec = LocalScreenWatcher.parseCommand(value) {
            guard let app = target else {
                status = "Focus a window first to watch it."
                return
            }
            let pid = app.processIdentifier
            let bid = app.bundleIdentifier
            let appName = app.localizedName ?? name
            LocalScreenWatcher.shared.start(
                watchSpec,
                targetPID: pid,
                targetBundleID: bid,
                targetAppName: appName,
                onStatus: { [weak self] msg in
                    self?.status = msg
                    if let self, !self.expanded { self.flashToast(duration:3.0) }
                },
                onTriggered: { [weak self] triggered in
                    guard let self else { return }
                    VoiceCues.shared.play(.done)
                    self.status = "Watcher triggered: \(triggered.label)"
                    if !self.expanded { self.flashToast(duration:4.5) }
                    if let followUp = triggered.followUpCommand, !followUp.isEmpty {
                        self.submit(followUp)
                    }
                }
            )
            return
        }
        if let skillIntent = VoiceSkillParser.parse(value) {
            switch skillIntent {
            case .list:
                let saved = RoutineStore.shared.allRoutines()
                if saved.isEmpty {
                    status = "No saved skills yet. Say “When I say good morning, open Mail then open Calendar”."
                } else {
                    let names = saved.map(\.name).joined(separator: ", ")
                    outputTitle = "SAVED SKILLS (\(saved.count))"
                    output = saved.map { "• \($0.name): \($0.steps.joined(separator: " → "))" }.joined(separator: "\n")
                    status = "Skills (\(saved.count)): \(names)"
                }
                if !expanded { flashToast(duration:3.5) }
                return
            case .delete(let skillName):
                if RoutineStore.shared.remove(named: skillName) {
                    status = "Deleted skill “\(skillName)”."
                } else {
                    status = "Couldn't find a skill named “\(skillName)”."
                }
                if !expanded { flashToast(duration:2.5) }
                return
            case .define(let skillName, let rawSteps):
                do {
                    let saved = try RoutineStore.shared.save(name: skillName, steps: rawSteps)
                    status = "Saved skill “\(saved.name)” (\(saved.steps.count) steps · $0 local)."
                    if !expanded { flashToast(duration:3.5) }
                } catch {
                    status = error.localizedDescription
                    if !expanded { flashToast(duration:3.5) }
                }
                return
            case .saveRecent(let skillName):
                let candidateSteps = Array(recentSkillSteps.suffix(6))
                guard !candidateSteps.isEmpty else {
                    status = "No recent commands to save as a skill yet."
                    if !expanded { flashToast(duration:2.5) }
                    return
                }
                do {
                    let saved = try RoutineStore.shared.save(name: skillName, steps: candidateSteps)
                    status = "Saved \(saved.steps.count) recent steps as skill “\(saved.name)”."
                    if !expanded { flashToast(duration:3.5) }
                } catch {
                    status = error.localizedDescription
                    if !expanded { flashToast(duration:3.5) }
                }
                return
            }
        }
        pointer = consumeEffectivePointer()
        actionStartTime = ProcessInfo.processInfo.systemUptime
        submitPulseID = UUID()
        lastSubmitted = value
        openMicWindow.recordUse()
        earlyPrefetchedApps.removeAll()
        if !privateSession, !ReflexEngine.containsSensitiveText(value) {
            let trimmedForSkill = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedForSkill.isEmpty {
                let quickCheck = Command.plan(trimmedForSkill, strictInstant: false)
                if !quickCheck.isEmpty && !quickCheck.contains(where: { if case .unknown = $0 { return true } else { return false } }) {
                    recentSkillSteps.append(trimmedForSkill)
                    if recentSkillSteps.count > 6 {
                        recentSkillSteps.removeFirst(recentSkillSteps.count - 6)
                    }
                }
            }
        }
        if let undoSteps = TimeTravelUndoManager.parseCountedUndo(value) {
            actionStartTime = ProcessInfo.processInfo.systemUptime
            help = false; text = ""; output = ""; outputTitle = ""
            Task { @MainActor [weak self] in
                _ = await self?.performTimeTravelUndo(steps: undoSteps)
            }
            return
        }
        ActionJournal.shared.beginTask(command:value, priorBundleID:target?.bundleIdentifier, priorAppName:name)
        TimeTravelUndoManager.shared.beginTask(priorBundleID:target?.bundleIdentifier, priorAppName:name)
        // Check explicit user-authored Saved Routines BEFORE any LLM call (runtime params are never persisted or sent to providers).
        do {
            if let routineMatch = try RoutineStore.shared.resolve(input:value, currentHost:self.liveBrowserHost()) {
                let needsAX = routineMatch.commands.contains { step in
                    switch step {case .siteSearch,.show,.point,.press,.key,.tileWindow,.copyLink,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.dragXY,.pathXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
                }
                if needsAX && !trusted && executionMode.allowsChanges {
                    status = "Desktop access is off. Enable Blueski to run routine “\(routineMatch.routine.name)”."
                    expanded = true
                    return
                }
                help = false; text = ""; steps = routineMatch.commands
                status = "Routine · \(routineMatch.routine.name)"
                if autoRun {expanded = false; toastVisible = true}
                next()
                return
            }
        } catch {
            status = error.localizedDescription
            flashToast(duration:3.0)
            return
        }
        // Avoid a synchronous browser Accessibility scan for context-independent gestures.
        let direct = VoiceTurn.independentGesture(value)
        let currentHost = direct ? nil : liveBrowserHost()
        let hasRecentScroll = lastScroll.map { ProcessInfo.processInfo.systemUptime - $0.at <= 15 } ?? false
        let lastScrollDir = lastScroll?.direction ?? 1
        let hasNumbers = !controls.isEmpty
        let strictPlan = Command.plan(
            value,
            currentHost:currentHost,
            hasRecentScroll:hasRecentScroll,
            lastScrollDirection:lastScrollDir,
            numbersShown:hasNumbers,
            installed:{ appURL($0) != nil },
            strictInstant:true
        )
        let plan:[Command]
        if !strictPlan.isEmpty {
            plan = strictPlan
        } else if !provider.ready {
            plan = Command.plan(
                value,
                currentHost:currentHost,
                hasRecentScroll:hasRecentScroll,
                lastScrollDirection:lastScrollDir,
                numbersShown:hasNumbers,
                installed:{ appURL($0) != nil },
                strictInstant:false
            )
        } else {
            let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !trimmed.isEmpty else {return}
            plan = [.unknown(trimmed)]
        }
        if !direct && currentHost == nil {recentSite = RecentSite()}
        guard !plan.isEmpty else {return}
        guard plan.count <= 6 else {status = "Use six steps or fewer.";return}
        let utterance = value.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        let natural = ["where is ","where's ","where’s ","show me ","can you find ","could you find "].contains(where:utterance.hasPrefix) || plan.contains { step in
            switch step {
            case .unknown:return true
            case .open(let n):return appURL(n) == nil && (n.contains(" ") || n.contains("."))
            case .point(let n),.press(let n):return n.contains(" and ") || n.split(separator:" ").count > 5
            case .ask:return true
            default:return false
            }
        }
        if natural {
            // Check System-1 Frontier-Compiled Reflex Cache FIRST (<50 ms replay, zero LLM!) unless Private Session or context-dependent.
            if !privateSession, !VisualIntent.copyPrompt(value), !Command.isContextDependent(value),
               let reflex = ReflexEngine.shared.match(intent:value, app:name, host:currentHost ?? ""),
               let replaySteps = ReflexEngine.commands(from:reflex) {
                let needsAX = replaySteps.contains { step in
                    switch step {case .siteSearch,.show,.point,.press,.key,.tileWindow,.copyLink,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
                }
                if !needsAX || trusted {
                    help = false; text = ""; activeReflex = (reflex.id, value, name, currentHost ?? ""); steps = replaySteps
                    if autoRun {expanded = false; toastVisible = true}
                    next()
                    return
                }
            }
            // Check Compiled Parameterized Skills (<1 ms slot-bound match -> ~40 ms/step OS-speed replay, $0 tokens!)
            if !privateSession, !VisualIntent.copyPrompt(value), executionMode.allowsChanges,
               let skillMatch = ParameterizedSkillCompiler.shared.match(intent: value, app: name, host: currentHost ?? "") {
                help = false; text = ""; output = ""; outputTitle = ""
                if autoRun { expanded = false; toastVisible = true }
                runCompiledSkill(skillMatch, originalRequest: value)
                return
            }
            // Live OS Semantic Action Graph (<15 ms, $0, zero hardcoding): resolves natural commands
            // like "Create a new tab", "duplicate tab", "export as PDF", "open developer tools" directly
            // against the active app's native AXMenuBar using Apple NLEmbedding before waking any LLM.
            if executionMode.allowsChanges, trusted, let app = target, app.isActive,
               OSActionGraph.isSingleActionCandidate(value) {
                let menuActions = OSActionGraph.harvestMenuActions(
                    pid: app.processIdentifier,
                    bundleID: app.bundleIdentifier,
                    unleashed: unleashed
                )
                if let hit = OSActionGraph.match(request: value, in: menuActions) {
                    if hit.action.requiresConfirmation && !unleashed {
                        _ = prepare("Sensitive menu action · Run “\(hit.action.breadcrumb)” in \(name)?", sensitive: true) { [weak self] in
                            guard OSActionGraph.performMenuAction(hit.action) else {
                                throw ModelFailure(description: "Couldn't trigger “\(hit.action.title)”.")
                            }
                            self?.windowCache = nil
                            return "\(hit.action.title)."
                        }
                        return
                    }
                    if autoRun || unleashed {
                        if OSActionGraph.performMenuAction(hit.action) {
                            help = false; text = ""; output = ""; outputTitle = ""
                            windowCache = nil
                            lastASRUncertaintyNote = nil
                            status = "\(hit.action.title)\(elapsedTag())"
                            if quietActions {
                                expanded = false
                                toastTask?.cancel()
                                toastVisible = false
                            } else if !expanded {
                                flashToast(duration: 1.4)
                            }
                            VoiceCues.shared.play(.done)
                            return
                        }
                    } else {
                        _ = prepare("Run “\(hit.action.breadcrumb)” in \(name)?") { [weak self] in
                            guard OSActionGraph.performMenuAction(hit.action) else {
                                throw ModelFailure(description: "Couldn't trigger “\(hit.action.title)”.")
                            }
                            self?.windowCache = nil
                            return "\(hit.action.title)."
                        }
                        return
                    }
                }
            }
            if VoiceTurn.isGenerativeWrite(value) && autoRun && trusted && (provider.ready || LocalBrain.available) && canStreamWriteIntoActiveField() {
                expanded = false; toastVisible = true
                beginLiveCompose(value)
                return
            }
            if provider.ready {
                let question = value.lowercased().hasPrefix("ask ") ? String(value.dropFirst(4)) : value
                if autoRun && !Planner.isPureQuestion(question) {expanded = false; toastVisible = true}
                let lead = autoRun && executionMode == .drive && decide == nil && !utterance.hasPrefix("ask ")
                    ? Command.navigationLead(question,installed:{appURL($0) != nil},currentHost:currentHost) : nil
                let cached = target.flatMap { freshCache(pid: $0.processIdentifier, maxAge: 3.0) }
                let hasControlsNow = !(cached?.controls ?? controls).isEmpty
                let hasOCRNow = !(cached?.ocr ?? []).isEmpty
                if lead == nil, autoRun, executionMode == .drive, decide == nil, trusted,
                   ModelRouter.shouldTryFastHand(
                       request: question,
                       hasControls: hasControlsNow,
                       hasOCR: hasOCRNow,
                       asrUncertain: lastASRUncertaintyNote != nil,
                       localBrainAvailable: LocalBrain.available,
                       provider: provider
                   ) {
                    beginFastHandOrGoal(question, asrNote: lastASRUncertaintyNote)
                    return
                }
                beginGoal(question,launch:lead);return
            }
        }
        for step in plan {
            if case .unknown = step {status = AgentError.unavailable.localizedDescription;help = true;expanded = true;return}
            if case let .visit(v) = step,let browser = v.browser,appURL(browser) == nil {status = "Couldn’t locate "+browser+". No tab was opened.";flashToast();return}
            if case let .open(n) = step,appURL(n) == nil {status = "Couldn’t locate "+n+" in Applications.";flashToast();return}
        }
        if plan.contains(where:{ switch $0 { case .pointer,.pointerDouble,.pointerRight:return true; default:return false } }),
           let underPanel = panelContains, underPanel(pointer) {
            status = "Move the pointer over your target and say “click” or submit with Return."
            return
        }
        if plan.contains(where:{ step in
            switch step {case .siteSearch,.show,.point,.press,.key,.tileWindow,.copyLink,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.dragXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
        }) && !trusted {
            status = "Desktop access is off. Enable Blueski, switch back to your app and retry."
            expanded = true
            return
        }
        help = false; text = ""; steps = plan
        let showsDrawerOutput = plan.contains { step in
            switch step {case .show,.read,.ask,.search,.point:return true;default:return false}
        }
        if autoRun && !showsDrawerOutput {expanded = false; toastVisible = true}
        next()
    }
    func next() {
        guard !steps.isEmpty else {
            _ = ActionJournal.shared.finishTask()
            let wasReflex = activeReflex != nil
            if wasReflex {
                status = "⚡ Reflex · " + status
                activeReflex = nil
            }
            if actionStartTime > 0 && decide == nil {
                let totalMs = Int(((ProcessInfo.processInfo.systemUptime - actionStartTime) * 1000).rounded())
                if totalMs >= 0 && totalMs < 60_000 {
                    LatencyTelemetry.record(TimingRecord(
                        ts:ISO8601DateFormatter().string(from:Date()),
                        engine:wasReflex ? "Reflex" : "Local",
                        mode:executionMode.rawValue,
                        observeMs:0,
                        inferMs:0,
                        dispatchMs:totalMs,
                        settleMs:0,
                        totalMs:totalMs,
                        changed:true,
                        rounds:0,
                        ok:true,
                        build:LatencyTelemetry.currentBuild,
                        tier:ExecutionTier.tier0Local.rawValue,
                        firstDispatchMs:firstDispatchMs
                    ))
                }
            }
            busy = false;focus = UUID()
            if !expanded {
                if quietActions && executionMode.allowsChanges && output.isEmpty {toastVisible = false}
                else {flashToast()}
            }
            resumeVoice();return
        }
        busy = true
        let command = steps.removeFirst(), token = generation
        run = Task {
            guard token == generation else {return}
            let ok = await perform(command, autoExecute:autoRun, allowWebAreaTyping:InputTarget.prefersWebAreaTyping(bundleID:target?.bundleIdentifier, name:name))
            guard token == generation else {return}
            busy = false
            if !ok {
                if goal != nil {return}
                // Self-healing reflex: if a cached reflex fails (e.g. UI changed), evict the exact matched ID and escalate to the frontier brain!
                // Never evict when paused for Ask-mode approval (pending != nil).
                if pending == nil, let failed = activeReflex {
                    ReflexEngine.shared.forget(id:failed.id)
                    activeReflex = nil
                    steps = []
                    if provider.ready {
                        beginGoal(failed.intent)
                        return
                    }
                }
                if pending == nil {steps = [];focus = UUID()}
                resumeVoice();return
            }
            if !steps.isEmpty {
                busy = true
                // Browser dispatches and launches don't need a fixed animation delay.
                let wait:UInt64
                switch steps.first {
                case .visit,.open:wait = 0
                default:
                    if case .visit = command {wait = 320_000_000} else {wait = 20_000_000}
                }
                if wait > 0 {try? await Task.sleep(nanoseconds:wait)}
                guard token == generation else {return}
            }
            next()
        }
    }
    func confirm() {
        if handsFree {pauseVoice()}
        guard !busy,let action = pending else {return}
        let token = generation
        confirmPill.dismiss()
        pending = nil; approval = ""; busy = true
        clear(); returning = true; movePanel?(true)
        run = Task {
            do {
                try await Task.sleep(nanoseconds:40_000_000)
                try Task.checkCancellation()
                let result = try await action()
                try await Task.sleep(nanoseconds:35_000_000)
                guard generation == token else {return}
                status = result; restorePanel()
                if goal != nil {
                    startPlanner()
                } else {
                    next()
                }
            } catch {
                if generation == token {stop(SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret]))}
            }
        }
    }
    func prepare(_ message:String, targetPoint:CGPoint? = nil, normPoint:NormalizedPoint? = nil, sensitive:Bool = false, action:@escaping () async throws -> String) -> Bool {
        let pid = target?.processIdentifier
        // ALWAYS use an UNANNOTATED raw window capture for VisualPatchGuard — comparing an annotated Set-of-Mark image
        // against a fresh raw capture would falsely detect the cyan badges/grid lines as a target shift!
        let previewFrame:CGImage? = {
            guard let pid, !WindowReader.excluded(target?.bundleIdentifier) else {return nil}
            if let cached = freshCache(pid:pid, maxAge:4.0)?.image {return cached}
            if let raw = goal?.lastBeforeView?.rawImage {return raw}
            if goal?.lastBeforeView?.annotated == false {return goal?.lastBeforeView?.image}
            return nil
        }()
        let cropped = (normPoint != nil && previewFrame != nil)
            ? VisualPatchGuard.crop(image:previewFrame!, normPoint:normPoint!)
            : nil

        // If we captured a visual target patch, re-verify the exact pixels right before clicking so shifted UIs never mis-click (fail-closed).
        let guardedAction:() async throws -> String = { [weak self] in
            if let beforeCrop = cropped?.crop, let pt = normPoint, let pid,
               let self, self.visionEnabled, CGPreflightScreenCaptureAccess(),
               !WindowReader.excluded(self.target?.bundleIdentifier) {
                guard let freshImg = try? await WindowReader.capture(pid, maxEdge:CGFloat(max(previewFrame?.width ?? 800, previewFrame?.height ?? 800))),
                      let afterCrop = VisualPatchGuard.crop(image:freshImg, normPoint:pt)?.crop,
                      VisualPatchGuard.matches(before:beforeCrop, after:afterCrop) else {
                    throw ModelFailure(description:"Target changed or could not be re-verified on screen before click. Cancelled safely.")
                }
            }
            return try await action()
        }

        approval = message; pending = guardedAction
        if let pt = targetPoint {
            companion.fly(to:pt, mood:.hovering, label:sensitive ? "Confirm?" : "Review")
        }
        confirmPill.show(
            ConfirmPillRequest(
                title:sensitive ? "Confirm sensitive action" : "Approve action",
                detail:message,
                targetPoint:targetPoint,
                previewCrop:cropped?.crop,
                previewMarker:cropped?.marker,
                countdownSeconds:25,
                isSensitive:sensitive
            ),
            onApprove:{ [weak self] in self?.confirm() },
            onCancel:{ [weak self] in self?.stop("Cancelled.") }
        )
        if !confirmPill.isVisible {expanded = true}
        return false
    }
    private func executeNow(needsHide:Bool = false, keepCompanion:Bool = false, _ action:() async throws -> String) async -> Bool {
        clear(keepCompanion:keepCompanion)
        if needsHide {
            returning = true; movePanel?(true)
        }
        defer {if needsHide && !Task.isCancelled {restorePanel()}}
        do {
            if needsHide {
                try await Task.sleep(nanoseconds:15_000_000)
                try Task.checkCancellation()
            }
            try await SpeechHesitationGate.shared.awaitIfHesitating()
            let result = try await action()
            if needsHide {
                try await Task.sleep(nanoseconds:15_000_000)
            }
            guard !Task.isCancelled else {return false}
            windowCache = nil
            goal?.actionsCompleted += 1
            status = result + elapsedTag()
            return true
        } catch let partialErr as InterruptedTypingError {
            goal?.partialTypedPrefix += partialErr.result.typedPrefix
            let hint = "INTERRUPTED TYPING RECEIPT: Typed \"\(partialErr.result.typedPrefix)\" (\(partialErr.result.typedCharacters)/\(partialErr.result.fullText.count) chars) before interruption. Remaining: \"\(partialErr.result.remainingSuffix)\"."
            goal?.recoveryHint = hint
            status = partialErr.localizedDescription
            return false
        } catch {
            if !Task.isCancelled {status = SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret])}
            return false
        }
    }
    /// Inspect the Accessibility element + nearby controls/OCR text at a coordinate click target
    /// so coordinate-based clicks enforce the exact same SafetyGuard protections as named button clicks.
    func inspectPointSafety(at screenPt:CGPoint, normPt:NormalizedPoint?, pid:pid_t) -> ActionDecision {
        if unleashed {return .allow}
        var nearby:[String] = []
        var isSecure = false
        var hit:AXUIElement?
        if executionMode == .background {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.12)
            hit = elementOrDeepest(at:screenPt, in:root)
        } else {
            _ = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(screenPt.x), Float(screenPt.y), &hit)
        }
        if let hit {
            let role:String = attr(hit, "AXRole") ?? ""
            let sub:String = attr(hit, "AXSubrole") ?? ""
            if role == "AXSecureTextField" || sub == "AXSecureTextField" {isSecure = true}
            if let lbl = labelOf(hit) {nearby.append(lbl)}
            if let parent:AXUIElement = attr(hit, "AXParent") {
                let pRole:String = attr(parent, "AXRole") ?? ""
                let pSub:String = attr(parent, "AXSubrole") ?? ""
                if pRole == "AXSecureTextField" || pSub == "AXSecureTextField" {isSecure = true}
                if let pLbl = labelOf(parent) {nearby.append(pLbl)}
            }
        }
        if let cached = freshCache(pid:pid, maxAge:3.0) {
            for c in cached.controls where c.frame.insetBy(dx:-8, dy:-8).contains(screenPt) {
                nearby.append(c.label)
            }
            if let normPt {
                for t in cached.ocr where abs(t.normX - normPt.x) <= 65 && abs(t.normY - normPt.y) <= 35 {
                    nearby.append(t.text)
                }
            }
        }
        return SafetyGuard.evaluate(nearbyTexts:nearby, isSecureField:isSecure)
    }

    func current(_ window:AXUIElement) -> Bool {
        guard let app = target, app.isActive, let now:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier),"AXFocusedWindow") else {return false}
        return CFEqual(now,window)
    }
    func isMutatingCommand(_ command:Command) -> Bool {
        switch command {
        case .read,.ask,.search,.show,.point,.wait,.stop,.annotateBox,.annotateCircle,.annotateLine,.annotateLabel,.unknown:
            return false
        default:
            return true
        }
    }

    /// Re-read the current document locally before sending any model-selected
    /// passage. Never retry uncertain input or rely on a stale tab screenshot.
    private func typeVisible(_ proposed:String, targetInput input:InputTarget, app:NSRunningApplication) async throws -> String {
        let token = generation
        let pid = app.processIdentifier
        guard executionMode == .drive, visionEnabled, canShareWindow(app),
              BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name),
              let id = WindowReader.firstWindow(pid), let task = goal, !task.typingUncertain else {
            throw ModelFailure(description:"Visible typing needs Drive, Vision and a focused browser page. Check any previous input before continuing.")
        }
        let document = try input.focusedDocument()
        let expected = Visit.requestedBrowser(in:task.request)
        if let expected, Visit.browserName(name) != expected {throw AgentError.changed}
        let page = BrowserContext.inspect(app:app,window:input.window)
        guard let url = page.url, let host = page.host, task.visualHost.map({VisualIntent.sameSite($0,host)}) ?? true else {
            throw ModelFailure(description:"The requested page is not active yet. Wait and inspect the page again.")
        }
        func validate() throws {
            try Task.checkCancellation()
            guard token == generation, executionMode == .drive, visionEnabled, canShareWindow(app),
                  id == WindowReader.firstWindow(pid), CFEqual(try input.focusedDocument(),document),
                  BrowserContext.inspect(app:app,window:input.window).url == url else {throw AgentError.changed}
        }
        let fresh = try await WindowReader.capture(pid,maxEdge:1600)
        let lines = await Task.detached(priority:.userInitiated) {
            WindowReader.recognizeWithCoords(fresh,detailed:true)
        }.value
        try validate()
        guard let passage = VisiblePassage.match(proposed,in:lines), let grid = FrameGate.sample(fresh) else {
            throw ModelFailure(description:"Could not match the text to one current line. Inspect the visible passage and choose 2–6 exact words.")
        }
        let key = passage.value.trimmingCharacters(in:.whitespaces)
        guard !task.sentPassages.contains(key) else {throw AgentError.repeated}
        goal?.sentPassages.insert(key)
        goal?.typingUncertain = true
        let oldValue:String? = input.field.flatMap {attr($0,"AXValue")}
        try await input.typeCharacters(passage.value,document:document)
        for delay in [45,95,180] {
            try await Task.sleep(nanoseconds:UInt64(delay)*1_000_000)
            try validate()
            let current:String? = input.field.flatMap {attr($0,"AXValue")}
            if let current, current != oldValue, current.contains(key) {
                goal?.typingUncertain = false
                return "The field contains the typed words. Inspect the next prompt before continuing."
            }
            let frame = try await WindowReader.capture(pid,maxEdge:1600)
            try validate()
            if let after = FrameGate.sample(frame), passage.reacted(before:grid,after:after) {
                goal?.typingUncertain = false
                return "The prompt row changed after typing. Inspect it for accuracy before continuing."
            }
        }
        throw InputFailure.uncertain
    }

    private func waitForPlanner(seconds:Int, view:Observation?) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
        let token = generation
        if let task = goal, !SceneSettle.userTimed(task.request), let grid = view?.rawGrid,
           let window = view?.captureID, let app = target, visionEnabled, canShareWindow(app) {
            var settle = SceneSettle(reference:grid)
            while ProcessInfo.processInfo.systemUptime + 0.08 < deadline {
                do {try await Task.sleep(for:.milliseconds(60))} catch {return false}
                guard generation == token, app.isActive, window == WindowReader.firstWindow(app.processIdentifier)
                else {status = "Window changed during the wait."; return false}
                guard visionEnabled, canShareWindow(app),
                      let img = try? await WindowReader.capture(app.processIdentifier,maxEdge:800),
                      let sample = FrameGate.sample(img) else {break}
                guard generation == token, !Task.isCancelled, app.isActive, canShareWindow(app) else {return false}
                if settle.ready(sample) {
                    status = "The view changed and settled. Inspect it before acting."
                    return true
                }
            }
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining > 0 {try? await Task.sleep(for:.seconds(remaining))}
        return generation == token && !Task.isCancelled
    }

    func perform(_ command:Command, autoExecute:Bool = false, allowWebAreaTyping:Bool = false, observed:Observation? = nil) async -> Bool {
        if command == .stop {stop();return false}
        // Submission to first desktop dispatch, independent of final provider latency.
        // This marks an attempt, not OS acceptance or completed execution.
        if firstDispatchMs == nil, actionStartTime > 0, executionMode.allowsChanges, isMutatingCommand(command) {
            firstDispatchMs = Int((ProcessInfo.processInfo.systemUptime-actionStartTime)*1000)
        }
        if goal?.typingUncertain == true, isMutatingCommand(command) {
            status = InputFailure.uncertain.localizedDescription
            return false
        }
        if executionMode == .guide && isMutatingCommand(command) {
            status = "Guide mode only explains & annotates (never clicks or types). Switch mode to act."
            return false
        }
        if executionMode == .dryRun && isMutatingCommand(command) {
            status = "Dry-run · would perform \(command) in \(name)." + elapsedTag()
            if case .clickXY(let pt) = command, let app = target,
               let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
               let bounds = frameOf(win) {
                marks.drawCircle(normX:pt.x, normY:pt.y, normR:32, text:"Dry-run click", in:bounds)
                companion.fly(to:pt.screenPoint(in:bounds), mood:.hovering, label:"Dry-run click", autoHideAfter:3.0)
            } else if case .moveXY(let pt) = command, let app = target,
                      let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                      let bounds = frameOf(win) {
                marks.drawCircle(normX:pt.x, normY:pt.y, normR:24, text:"Dry-run move", in:bounds)
                companion.fly(to:pt.screenPoint(in:bounds), mood:.hovering, label:"Dry-run move", autoHideAfter:2.0)
            } else if case .dragXY(let p1, let p2, _) = command, let app = target,
                      let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                      let bounds = frameOf(win) {
                marks.drawLine(x1:p1.x, y1:p1.y, x2:p2.x, y2:p2.y, text:"Dry-run drag", in:bounds)
                companion.fly(to:p2.screenPoint(in:bounds), mood:.hovering, label:"Dry-run drag", autoHideAfter:3.0)
            } else if case .pathXY(let pts, _) = command, let first = pts.first, let last = pts.last, let app = target,
                      let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                      let bounds = frameOf(win) {
                marks.drawLine(x1:first.x, y1:first.y, x2:last.x, y2:last.y, text:"Dry-run path (\(pts.count) pts)", in:bounds)
                companion.fly(to:last.screenPoint(in:bounds), mood:.hovering, label:"Dry-run path", autoHideAfter:3.0)
            }
            return true
        }
        switch command {
        case .read,.ask,.search:return await inspect(command)
        case let .screenshot(windowOnly, destination):
            clear()
            status = windowOnly ? "Capturing active window…" : "Taking screenshot…"
            do {
                let res = try await MacTools.takeScreenshot(windowOnly:windowOnly, targetPID:target?.processIdentifier, destination:destination, copyToClipboard:true)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {
                if case MacToolError.screenPermission = error {needsScreen = true}
                status = error.localizedDescription
                return false
            }
        case let .copyLatestScreenshot(dest):
            clear()
            do {
                let res = try MacTools.copyOrMove(move:false, source:"latest_screenshot", destination:dest)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .moveLatestScreenshot(dest):
            clear()
            do {
                let res = try MacTools.copyOrMove(move:true, source:"latest_screenshot", destination:dest)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .createFolder(folderName, parent):
            clear()
            let base = (parent?.isEmpty == false) ? parent! : "Desktop"
            let full = base.hasSuffix("/") ? base + folderName : base + "/" + folderName
            do {
                let res = try MacTools.makeDirectory(full)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .openFolder(dir):
            clear()
            ownLaunch = true
            defer {ownLaunch = false}
            do {
                let res = try MacTools.openOrReveal(dir, reveal:false)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case .cameraOpen:
            clear()
            expanded = false
            do {
                try await camera.openPreviewOnly()
                status = "Camera open · Hold up notes or click Capture."
                return true
            } catch {
                status = error.localizedDescription
                if !expanded {flashToast(duration:3.0)}
                return false
            }
        case .cameraTask(let request):
            clear()
            beginCameraGoal(request)
            return false
        case .recordScreen(let seconds):
            clear()
            status = "Recording screen (\(seconds)s)…"
            do {
                let res = try await MacTools.recordScreen(seconds:seconds)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {
                if case MacToolError.screenPermission = error {needsScreen = true}
                status = error.localizedDescription
                return false
            }
        case .openScreenRecorder:
            clear()
            expanded = false
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.screenshot.launcher") {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at:appURL, configuration:cfg) { [weak self] _, err in
                    guard let err else {return}
                    Task { @MainActor [weak self] in
                        guard let self else {return}
                        self.status = "Couldn't open Screen Recording controls: \(err.localizedDescription)"
                        if !self.expanded {self.flashToast(duration:3.0)}
                    }
                }
                status = "Opened Screen Recording controls (click Record to start). Or say “record screen for 10 seconds”."
                return true
            }
            status = "Screen Recording utility unavailable. Say “record screen for 10 seconds” or press ⌘⇧5."
            return false
        case .scrollMore:
            guard let prev = lastScroll, ProcessInfo.processInfo.systemUptime - prev.at <= 15 else {
                status = "Scroll up or down first, then say “a little more”."
                return false
            }
            return await perform(.pixels(prev.direction * 200), autoExecute:autoExecute, allowWebAreaTyping:allowWebAreaTyping)
        case .scrollMoreScaled(let scale):
            guard let prev = lastScroll, ProcessInfo.processInfo.systemUptime - prev.at <= 15 else {
                status = "Scroll up or down first."
                return false
            }
            let base = max(120, abs(prev.amount))
            let dist = max(40, Int((Double(base) * scale).rounded()))
            return await perform(.pixels(prev.direction * dist), autoExecute:autoExecute, allowWebAreaTyping:allowWebAreaTyping)
        default:forget()
        }
        if case let .wait(seconds) = command {
            status = "Waiting \(seconds)s…"
            return await waitForPlanner(seconds:seconds,view:observed)
        }
        if case let .mediaKey(keyType, repeatCount, label) = command {
            clear()
            Events.postMediaKey(keyType, repeatCount:repeatCount)
            status = label + "." + elapsedTag()
            return true
        }
        if case .rewind = command {
            return await performRewind()
        }
        if case let .visit(visit) = command {
            clear()
            let urlPolicy = SafetyGuard.evaluate(url:visit.url, unleashed:unleashed)
            let performVisit:@MainActor () async throws -> String = { [weak self] in
                guard let self else {throw CancellationError()}
                let requested = visit.browser ?? self.goal.flatMap { Visit.requestedBrowser(in:$0.request) } ?? Visit.browserName(self.name) ?? "browser"
                guard let application = appURL(requested) else {
                    throw ModelFailure(description:"Couldn’t find "+requested+".")
                }
                self.ownLaunch = true
                defer {self.ownLaunch = false}
                let host = visit.url.host ?? "website"
                self.status = "Opening "+host+"…"
                try Task.checkCancellation()
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                let app = try await NSWorkspace.shared.open([visit.url],withApplicationAt:application,configuration:config)
                guard !Task.isCancelled else {throw CancellationError()}
                self.target = app
                self.activeHost = host
                self.windowCache = nil
                self.goal?.visualHost = host.lowercased()
                self.recentSite.record(visit.url,pid:app.processIdentifier,now:ProcessInfo.processInfo.systemUptime)
                ActionJournal.shared.record(.openedURL(url:visit.url.absoluteString))
                TimeTravelUndoManager.shared.record(
                    actionSignature: "visit \(host)",
                    appBundleID: app.bundleIdentifier,
                    kind: .openedURL(url: visit.url.absoluteString, bundleID: app.bundleIdentifier)
                )
                if self.goal == nil && !self.privateSession {
                    self.conversation.append("Opened \(visit.url.absoluteString) in \(self.name)")
                    self.conversation = Array(self.conversation.suffix(3))
                }
                if !self.steps.isEmpty || self.goal != nil {
                    for _ in 0..<40 where !app.isActive {try await Task.sleep(nanoseconds:50_000_000)}
                    guard app.isActive else {throw ModelFailure(description:"The browser didn’t come forward. Stopped the next step.")}
                    if let task = self.goal, VisualIntent.needsDetail(task.request) || task.launchInProgress {
                        let root = AXUIElementCreateApplication(app.processIdentifier)
                        enableEnhancedAccessibility(root,bundleID:app.bundleIdentifier)
                        for _ in 0..<12 {
                            try Task.checkCancellation()
                            guard app.isActive else {throw AgentError.changed}
                            let win:AXUIElement? = attr(root,"AXFocusedWindow")
                            let page = BrowserContext.inspect(app:app,window:win)
                            if let observed = page.host, VisualIntent.sameSite(observed,host) {break}
                            try await Task.sleep(nanoseconds:80_000_000)
                        }
                    }
                }
                return "Sent "+host+" to "+self.name+"." + self.elapsedTag()
            }
            if !unleashed, case .confirm(let reason) = urlPolicy {
                return prepare("\(reason) · Open \(visit.url.absoluteString)?", sensitive:true) {
                    try await performVisit()
                }
            }
            if !(autoExecute || unleashed) {
                return prepare("Open \(visit.url.absoluteString)?", sensitive:false) {
                    try await performVisit()
                }
            }
            do {
                status = try await performVisit()
                return true
            } catch {
                if !Task.isCancelled {status = error.localizedDescription}
                return false
            }
        }
        if case let .open(n) = command {
            if let url = appURL(n) {
                clear(); ownLaunch = true; defer {ownLaunch = false}
                do {
                    let app = try await NSWorkspace.shared.openApplication(at:url,configuration:.init())
                    for _ in 0..<20 where !app.isActive {try await Task.sleep(nanoseconds:100_000_000)}
                    guard !Task.isCancelled else {return false}
                    guard app.isActive else {status = "Opened the app but it did not come forward.";return false}
                    target = app
                    windowCache = nil
                    if !BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:name) {activeHost = ""}
                    if goal == nil && !privateSession {
                        conversation.append("Opened "+name)
                        conversation = Array(conversation.suffix(3))
                    }
                    status = "Opened "+name+"." + elapsedTag();return true
                } catch {if !Task.isCancelled {status = error.localizedDescription};return false}
            } else if trusted && (autoExecute || unleashed) {
                // Native macOS Spotlight fallback for apps/settings/nicknames not matched by filename.
                clear(); ownLaunch = true; defer {ownLaunch = false}
                let ok = await SpotlightDriver.run(scope: .applications, query: n, autoSubmit: true)
                if ok {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    refresh()
                    windowCache = nil
                    status = "Opened \(n) via Spotlight." + elapsedTag()
                    return true
                }
            }
        }
        trusted = AXIsProcessTrusted()
        guard trusted else {status = "Allow Accessibility to control other apps.";return false}
        let isBg = executionMode == .background
        guard let app = target, (isBg || app.isActive) else {status = "Switch to the app you want to control.";return false}
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.3)
        enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
        var discovered:AXUIElement? = attr(root,"AXFocusedWindow")
        if discovered == nil && isBg {
            if let wins:[AXUIElement] = attr(root, "AXWindows") {discovered = wins.first}
        }
        for _ in 0..<12 where discovered == nil {
            try? await Task.sleep(nanoseconds:100_000_000)
            guard !Task.isCancelled, (isBg || app.isActive) else {return false}
            discovered = attr(root,"AXFocusedWindow") ?? (isBg ? (attr(root,"AXWindows") as [AXUIElement]?)?.first : nil)
        }
        guard let window = discovered else {status = "No focused window in "+name+". Select a window and retry.";return false}
        let targetInput = InputTarget(pid:app.processIdentifier, window:window, background:isBg)
        if !unleashed, let task = goal, VisualIntent.copyPrompt(task.request) {
            if case .key(let key) = command, !["tab","shift+tab","escape","up","down"].contains(key.name) {
                status = "Use the visible words with type. Shortcuts and submission are disabled for this request."
                return false
            }
        }
        let origin = pointer
        switch command {
        case .show,.point,.press:
            let query:String?
            switch command {case let .point(q), let .press(q):query = q;default:query = nil}
            let numbered = query.map { Int($0) != nil || ["it","that","that one","one","two","three","four","five","six","seven","eight","nine","ten"].contains($0.lowercased()) } ?? false
            // Ultra-fast path (<25 ms): early-exit AX search or pre-scanned cache for direct press queries.
            if let q = query, !numbered, case .press = command {
                if let cached = freshCache(pid:app.processIdentifier), !cached.controls.isEmpty {
                    let cachedIDs = matches(q, in:cached.controls.map{$0.label})
                    if cachedIDs.count == 1 {
                        let c = cached.controls[cachedIDs[0]]
                        if (autoExecute || unleashed) && (unleashed || !SafetyGuard.isRiskyLabel(c.label, unleashed:false)) {
                            let pt = CGPoint(x:c.frame.midX,y:c.frame.midY)
                            let hide = panelContains?(pt) ?? false
                            let ok = await executeNow(needsHide:hide) {try targetInput.press(c)}
                            if ok {
                                marks.flash(at:pt)
                                companion.fly(to:pt, mood:.working, label:c.label, autoHideAfter:1.2)
                            }
                            return ok
                        }
                    }
                } else {
                    let fastHit = await Task.detached(priority:.userInitiated) {findControlFast(window, matching:q)}.value
                    if let fastHit {
                        guard !Task.isCancelled, current(window) else {return false}
                        if (autoExecute || unleashed) && (unleashed || !SafetyGuard.isRiskyLabel(fastHit.label, unleashed:false)) {
                            marks.flash(at:CGPoint(x:fastHit.frame.midX,y:fastHit.frame.midY))
                            let hide = panelContains?(CGPoint(x:fastHit.frame.midX,y:fastHit.frame.midY)) ?? false
                            return await executeNow(needsHide:hide) {try targetInput.press(fastHit)}
                        }
                    }
                }
            }
            let reuse = numbered && !controls.isEmpty && scannedWindow.map{CFEqual($0,window)} == true
            if !reuse {
                clear()
                if numbered {status = "Show controls first.";return false}
                if let cached = freshCache(pid:app.processIdentifier), !cached.controls.isEmpty {
                    controls = cached.controls; scannedWindow = window
                } else {
                    status = "Reading controls in "+name+"…"
                    let found = await Task.detached {scan(window)}.value
                    guard !Task.isCancelled, current(window) else {if !Task.isCancelled {status = "Window changed. Try again."};return false}
                    controls = found; scannedWindow = window
                }
            }
            if controls.isEmpty {
                if let q = query, goal == nil, !numbered, case .press = command, canShareWindow(app), CGPreflightScreenCaptureAccess() {
                    let ocrHits:[ScreenText]
                    if let cached = freshCache(pid:app.processIdentifier), !cached.ocr.isEmpty {
                        ocrHits = cached.ocr
                    } else if let captured = try? await WindowReader.capture(app.processIdentifier, maxEdge:960) {
                        ocrHits = await Task.detached {WindowReader.recognizeWithCoords(captured)}.value
                    } else {ocrHits = []}
                    guard !Task.isCancelled, current(window) else {return false}
                    let ocrMatches = matches(q, in:ocrHits.map{$0.text})
                    if ocrMatches.count == 1, let hit = ocrHits[safe:ocrMatches[0]],
                       let pt = NormalizedPoint(x:hit.normX, y:hit.normY),
                       let bounds = frameOf(window) {
                        let screenPt = pt.screenPoint(in:bounds)
                        let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
                        if !unleashed, case .deny(let reason) = policy {status = reason; return false}
                        let risky = !unleashed && (SafetyGuard.isRiskyLabel(hit.text, unleashed:false) || policy != .allow)
                        let action:() async throws -> String = { [weak self] in
                            let actual = try targetInput.clickNormalized(pt)
                            await MainActor.run {self?.marks.flash(at:actual)}
                            return "Clicked “\(hit.text)” (OCR)"
                        }
                        if (autoExecute || unleashed) && !risky {
                            return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
                        }
                        marks.flash(at:screenPt)
                        let prefix = risky ? "Sensitive action · Click “" : "Click “"
                        return prepare("\(prefix)\(hit.text)” in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:risky, action:action)
                    }
                }
                if goal == nil && query != nil && !numbered && provider.ready && visionEnabled {
                    beginGoal(lastSubmitted)
                    return false
                }
                status = "No named controls. Try “click” with the pointer over your target.";return false
            }
            if let q = query {
                let ids = matches(q,in:controls.map{$0.label})
                if ids.isEmpty {
                    // Fast (<120 ms) on-device OCR click fallback when AX doesn't list a visible text label.
                    if goal == nil, !numbered, case .press = command, canShareWindow(app), CGPreflightScreenCaptureAccess() {
                        let ocrHits:[ScreenText]
                        if let cached = freshCache(pid:app.processIdentifier), !cached.ocr.isEmpty {
                            ocrHits = cached.ocr
                        } else if let captured = try? await WindowReader.capture(app.processIdentifier, maxEdge:960) {
                            ocrHits = await Task.detached {WindowReader.recognizeWithCoords(captured)}.value
                        } else {ocrHits = []}
                        guard !Task.isCancelled, current(window) else {return false}
                        let ocrMatches = matches(q, in:ocrHits.map{$0.text})
                        if ocrMatches.count == 1, let hit = ocrHits[safe:ocrMatches[0]],
                           let pt = NormalizedPoint(x:hit.normX, y:hit.normY),
                           let bounds = frameOf(window) {
                            let screenPt = pt.screenPoint(in:bounds)
                            let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
                            if !unleashed, case .deny(let reason) = policy {status = reason; return false}
                            let risky = !unleashed && (SafetyGuard.isRiskyLabel(hit.text, unleashed:false) || policy != .allow)
                            let action:() async throws -> String = { [weak self] in
                                let actual = try targetInput.clickNormalized(pt)
                                await MainActor.run {self?.marks.flash(at:actual)}
                                return "Clicked “\(hit.text)” (OCR)"
                            }
                            if (autoExecute || unleashed) && !risky {
                                return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
                            }
                            marks.flash(at:screenPt)
                            let prefix = risky ? "Sensitive action · Click “" : "Click “"
                            return prepare("\(prefix)\(hit.text)” in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:risky, action:action)
                        }
                    }
                    if goal == nil && !numbered && provider.ready && visionEnabled {
                        beginGoal(lastSubmitted)
                        return false
                    }
                    status = "No match. Choose a number or use “click” at the pointer.";return false
                }
                controls = ids.map{controls[$0]}
                if controls.count == 1, case .press = command {
                    let c = controls[0]
                    if autoExecute && !SafetyGuard.isRiskyLabel(c.label) {
                        let center = CGPoint(x:c.frame.midX,y:c.frame.midY)
                        let ok = await executeNow(needsHide:panelContains?(center) ?? false) {try targetInput.press(c)}
                        if ok {
                            marks.flash(at:center)
                            companion.fly(to:center, mood:.working, label:c.label, autoHideAfter:1.2)
                        }
                        return ok
                    }
                    marks.draw(controls)
                    let center = CGPoint(x:c.frame.midX, y:c.frame.midY)
                    let risky = SafetyGuard.isRiskyLabel(c.label)
                    let prefix = risky ? "Sensitive action · Press “" : "Press “"
                    return prepare(prefix+c.label+"” in "+name+"?", targetPoint:center, normPoint:NormalizedPoint(x:c.normX, y:c.normY), sensitive:risky) {try targetInput.press(c)}
                }
            }
            marks.draw(controls)
            status = controls.count == 1 ? "Found it. Say “click it” or select below." : "\(controls.count) controls · choose a number"
            return query == nil || controls.count == 1
        case .moveXY(let pt):
            clear()
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            let screenPt = pt.screenPoint(in:bounds)
            guard bounds.contains(screenPt) else {status = InputFailure.outside.localizedDescription; return false}
            let action:() async throws -> String = { [weak self] in
                let actual = try await targetInput.moveNormalizedSmooth(pt, from:origin, speed:.fast)
                await MainActor.run {
                    self?.pointer = actual
                    self?.companion.fly(to:actual, mood:.hovering, label:"Pointer", autoHideAfter:1.3)
                }
                return "Moved pointer to (\(pt.formatted)) in \(self?.name ?? "app")."
            }
            if autoExecute || unleashed {
                return await executeNow(needsHide:panelContains?(screenPt) ?? false, keepCompanion:true, action)
            }
            marks.flash(at:screenPt)
            return prepare("Move pointer to (\(pt.formatted)) in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:false, action:action)
        case .moveRel(let rel):
            clear()
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            let curNormX = min(1000, max(0, Int(((origin.x - bounds.minX) / max(1, bounds.width) * 1000.0).rounded())))
            let curNormY = min(1000, max(0, Int(((origin.y - bounds.minY) / max(1, bounds.height) * 1000.0).rounded())))
            let targetNP = NormalizedPoint(x:curNormX, y:curNormY)!.applying(rel)
            let screenPt = targetNP.screenPoint(in:bounds)
            let action:() async throws -> String = { [weak self] in
                let actual = try await targetInput.moveNormalizedSmooth(targetNP, from:origin, speed:.fast)
                await MainActor.run {
                    self?.pointer = actual
                    self?.companion.fly(to:actual, mood:.hovering, label:"Pointer", autoHideAfter:1.3)
                }
                return "Moved pointer to (\(targetNP.formatted)) in \(self?.name ?? "app")."
            }
            if autoExecute || unleashed {
                return await executeNow(needsHide:panelContains?(screenPt) ?? false, keepCompanion:true, action)
            }
            marks.flash(at:screenPt)
            return prepare("Move pointer to (\(targetNP.formatted)) in \(name)?", targetPoint:screenPt, normPoint:targetNP, sensitive:false, action:action)
        case .clickXY(let pt), .doubleClickXY(let pt), .rightClickXY(let pt):
            clear()
            let button:MouseButtonKind
            let clicks:Int
            let verb:String
            switch command {
            case .doubleClickXY:button = .left; clicks = 2; verb = "Double-click"
            case .rightClickXY:button = .right; clicks = 1; verb = "Right-click"
            default:button = .left; clicks = 1; verb = "Click"
            }
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription;return false}
            let screenPt = pt.screenPoint(in:bounds)
            guard bounds.contains(screenPt) else {status = InputFailure.outside.localizedDescription;return false}
            let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = { [weak self] in
                let actual = try targetInput.clickNormalized(pt, button:button, clicks:clicks)
                await MainActor.run {
                    self?.companion.fly(to:actual, mood:.working, label:verb, autoHideAfter:1.1)
                    self?.marks.flash(at:actual)
                }
                return "\(verb)ed (\(pt.formatted)) in \(self?.name ?? "app")."
            }
            if !unleashed, case .confirm(let reason) = policy {
                marks.flash(at:screenPt)
                return prepare("\(reason) · \(verb) at (\(pt.formatted)) in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:true, action:action)
            }
            if autoExecute || unleashed {
                return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
            }
            marks.flash(at:screenPt)
            return prepare("\(verb) at (\(pt.formatted)) in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:false, action:action)
        case .pointer,.pointerDouble,.pointerRight:
            clear()
            guard let bounds = frameOf(window), bounds.contains(origin) else {status = InputFailure.outside.localizedDescription;return false}
            let button:MouseButtonKind = command == .pointerRight ? .right : .left
            let clicks:Int = command == .pointerDouble ? 2 : 1
            let verb:String = command == .pointerRight ? "Right-click" : (command == .pointerDouble ? "Double-click" : "Click")
            let normX = min(1000, max(0, Int(((origin.x - bounds.minX) / max(1, bounds.width) * 1000.0).rounded())))
            let normY = min(1000, max(0, Int(((origin.y - bounds.minY) / max(1, bounds.height) * 1000.0).rounded())))
            let normPt = NormalizedPoint(x:normX, y:normY)
            let policy = inspectPointSafety(at:origin, normPt:normPt, pid:app.processIdentifier)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = { [weak self] in
                try targetInput.click(origin, button:button, clicks:clicks)
                await MainActor.run {self?.marks.flash(at:origin)}
                return "\(verb)ed."
            }
            if !unleashed, case .confirm(let reason) = policy {
                marks.flash(at:origin)
                return prepare("\(reason) · \(verb) at (\(Int(origin.x)), \(Int(origin.y))) in \(name)?", targetPoint:origin, normPoint:normPt, sensitive:true, action:action)
            }
            if autoExecute || unleashed {return await executeNow(needsHide:panelContains?(origin) ?? false, action)}
            return prepare("\(verb) the saved pointer position in "+name+" at (\(Int(origin.x)), \(Int(origin.y)))?", targetPoint:origin, normPoint:normPt, sensitive:false, action:action)
        case let .dragXY(fromPt, toPt, mods):
            clear()
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            let p1 = fromPt.screenPoint(in:bounds), p2 = toPt.screenPoint(in:bounds)
            guard bounds.contains(p1), bounds.contains(p2) else {status = InputFailure.outside.localizedDescription; return false}
            let p1Policy = inspectPointSafety(at:p1, normPt:fromPt, pid:app.processIdentifier)
            let p2Policy = inspectPointSafety(at:p2, normPt:toPt, pid:app.processIdentifier)
            if case .deny(let reason) = p1Policy {status = reason; return false}
            if case .deny(let reason) = p2Policy {status = reason; return false}
            let modTag = mods.isEmpty ? "" : " (\(mods.joined(separator:"+")))"
            let winID = WindowReader.firstWindow(app.processIdentifier)
            let curURL = activeHost
            let action:() async throws -> String = { [weak self] in
                _ = try await targetInput.dragNormalized(from:fromPt, to:toPt, modifiers:mods)
                SpatialAnchorLedger.shared.recordDrag(from:fromPt, to:toPt, windowID:winID, url:curURL)
                await MainActor.run {
                    self?.pointer = p2
                    self?.companion.fly(to:p2, mood:.done, label:"Dragged\(modTag)", autoHideAfter:1.2)
                    self?.marks.flash(at:p2)
                }
                return "Dragged\(modTag) (\(fromPt.formatted)) → (\(toPt.formatted)) in \(self?.name ?? "app")."
            }
            if !unleashed, case .confirm(let reason) = p1Policy {
                marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
                return prepare("\(reason) · Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:true, action:action)
            }
            if !unleashed, case .confirm(let reason) = p2Policy {
                marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
                return prepare("\(reason) · Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:true, action:action)
            }
            if autoExecute || unleashed {return await executeNow(needsHide:panelContains?(p1) ?? false, action)}
            marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
            return prepare("Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:false, action:action)
        case let .pathXY(pts, mods):
            clear()
            guard pts.count >= 2, let firstNP = pts.first, let lastNP = pts.last,
                  let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            let screenPts = pts.map { $0.screenPoint(in: bounds) }
            for sp in screenPts {
                guard bounds.contains(sp) else {status = InputFailure.outside.localizedDescription; return false}
            }
            let p1 = screenPts[0], pLast = screenPts[screenPts.count - 1]
            let p1Policy = inspectPointSafety(at:p1, normPt:firstNP, pid:app.processIdentifier)
            let p2Policy = inspectPointSafety(at:pLast, normPt:lastNP, pid:app.processIdentifier)
            if case .deny(let reason) = p1Policy {status = reason; return false}
            if case .deny(let reason) = p2Policy {status = reason; return false}
            let modTag = mods.isEmpty ? "" : " (\(mods.joined(separator:"+")))"
            let winID = WindowReader.firstWindow(app.processIdentifier)
            let curURL = activeHost
            let action:() async throws -> String = { [weak self] in
                _ = try await targetInput.dragPathNormalized(points:pts, modifiers:mods)
                SpatialAnchorLedger.shared.recordPath(points:pts, windowID:winID, url:curURL)
                await MainActor.run {
                    self?.pointer = pLast
                    self?.companion.fly(to:pLast, mood:.done, label:"Drew path\(modTag)", autoHideAfter:1.2)
                    self?.marks.flash(at:pLast)
                }
                return "Drew \(pts.count)-point path\(modTag) (\(firstNP.formatted) → \(lastNP.formatted)) in \(self?.name ?? "app")."
            }
            if !unleashed, case .confirm(let reason) = p1Policy {
                marks.drawLine(x1:firstNP.x, y1:firstNP.y, x2:lastNP.x, y2:lastNP.y, text:"Path\(modTag)", in:bounds)
                return prepare("\(reason) · Draw \(pts.count)-point path\(modTag) in \(name)?", targetPoint:p1, normPoint:firstNP, sensitive:true, action:action)
            }
            if autoExecute || unleashed {return await executeNow(needsHide:panelContains?(p1) ?? false, action)}
            marks.drawLine(x1:firstNP.x, y1:firstNP.y, x2:lastNP.x, y2:lastNP.y, text:"Path\(modTag)", in:bounds)
            return prepare("Draw \(pts.count)-point path\(modTag) in \(name)?", targetPoint:p1, normPoint:firstNP, sensitive:false, action:action)
        case .key(let key):
            clear()
            let focusedLbl = targetInput.field.flatMap {labelOf($0)}
            let policy = SafetyGuard.evaluate(label:focusedLbl, shortcut:key,
                isSecureField:targetInput.field.map(targetInput.isSecure) ?? false, unleashed:unleashed)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = {
                try targetInput.shortcut(key)
                if key.name == "cmd+w" {
                    TimeTravelUndoManager.shared.record(
                        actionSignature: "key cmd+w",
                        appBundleID: app.bundleIdentifier,
                        kind: .closedTab(bundleID: app.bundleIdentifier)
                    )
                }
                if key.isPlainArrow {
                    self.lastScroll = nil
                    return "Sent "+key.name.capitalized+" Arrow."
                }
                return "Sent "+key.name+"."
            }
            if case .confirm(let reason) = policy {
                return prepare("\(reason) · Press \(key.name) in \(name)?", sensitive:true, action:action)
            }
            if autoExecute || unleashed {return await executeNow(needsHide:false, action)}
            return prepare("Press "+key.name+" in "+name+"?", action:action)
        case let .type(value):
            clear()
            let policy = SafetyGuard.evaluate(typedText:value, unleashed:unleashed)
            if case .deny(let reason) = policy {status = reason; return false}
            let shiftReturn = InputTarget.usesShiftReturnForNewline(bundleID:app.bundleIdentifier, name:name)
            do {_ = try targetInput.editable(allowWebArea:allowWebAreaTyping, unleashed:unleashed)} catch {status = error.localizedDescription;return false}
            let readPrompt = !unleashed && (goal.map { VisualIntent.copyPrompt($0.request) } ?? false)
            let action:() async throws -> String = { [weak self] in
                let msg:String
                if readPrompt {
                    guard let self else {throw CancellationError()}
                    msg = try await self.typeVisible(value,targetInput:targetInput,app:app)
                } else {
                    msg = try await targetInput.type(value, allowWebArea:allowWebAreaTyping, useShiftReturn:shiftReturn)
                }
                ActionJournal.shared.record(.typedText(charCount:value.count, bundleID:app.bundleIdentifier))
                TimeTravelUndoManager.shared.record(
                    actionSignature: "type \(String(value.prefix(32)))",
                    appBundleID: app.bundleIdentifier,
                    kind: .typedText(charCount: value.count, bundleID: app.bundleIdentifier)
                )
                return msg
            }
            if case .confirm(let reason) = policy {
                return prepare("\(reason) · Insert text in \(name)?", action:action)
            }
            if autoExecute || unleashed {return await executeNow(needsHide:false, action)}
            return prepare("Insert “"+value+"” at the selection in "+name+"?", action:action)
        case let .annotateBox(x, y, w, h, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawBox(normX:x, normY:y, normW:w, normH:h, text:text, in:bounds, autoClearAfter:6.0)
            status = "Highlighted region." + elapsedTag()
            return true
        case let .annotateCircle(x, y, r, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawCircle(normX:x, normY:y, normR:r, text:text, in:bounds, autoClearAfter:6.0)
            if let pt = NormalizedPoint(x:x, y:y) {companion.fly(to:pt.screenPoint(in:bounds), mood:.hovering, label:text ?? "Look here", autoHideAfter:2.6)}
            status = "Circled target." + elapsedTag()
            return true
        case let .annotateLine(x1, y1, x2, y2, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawLine(x1:x1, y1:y1, x2:x2, y2:y2, text:text, in:bounds, autoClearAfter:6.0)
            status = "Drew arrow annotation." + elapsedTag()
            return true
        case let .annotateLabel(x, y, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawLabel(normX:x, normY:y, text:text, in:bounds, autoClearAfter:6.0)
            status = "Added label “\(text)”." + elapsedTag()
            return true
        case .siteSearch(let query,let host):
            clear()
            guard BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name),
                  unleashed || SafetyGuard.evaluate(typedText:query, unleashed:false) == .allow else {
                status = "Cannot safely search this page."; return false
            }
            let action:() async throws -> String = {
                try await targetInput.searchPage(query,host:host,app:app)
                return "Submitted search on \(host)."
            }
            if autoExecute || unleashed {return await executeNow(action)}
            return prepare("Search \(host) for “\(query)” in this tab?",action:action)
        case let .tileWindow(layout):
            clear()
            let action:() async throws -> String = { [weak self] in
                guard let self else {throw CancellationError()}
                let screens = InputTarget.screenFramesTopLeft()
                let winFrame = frameOf(window)
                let visible = winFrame.flatMap { wf in
                    screens.first(where:{ $0.frame.contains(CGPoint(x:wf.midX, y:wf.midY)) })?.visible
                } ?? screens.first?.visible
                guard let visible else {throw InputFailure.unavailable}
                guard arrangeFrontmostWindow(layout, visibleBoundsTopLeft:visible, app:app) else {
                    throw ModelFailure(description:"Couldn’t resize \(self.name)’s window.")
                }
                self.windowCache = nil
                let label = layout == .leftHalf ? "left half" : (layout == .rightHalf ? "right half" : "maximized")
                return "Tiled \(self.name) (\(label))."
            }
            if autoExecute || unleashed {return await executeNow(needsHide:false, action)}
            return prepare("Tile \(name) window?", action:action)
        case .copyLink:
            clear()
            let appName = name
            let action:() async throws -> String = {
                if let pageURL = BrowserContext.inspect(app:app, window:window).url {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(pageURL.absoluteString, forType:.string)
                    return "Copied link to clipboard."
                }
                guard BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:appName),
                      let cmdL = Shortcut.parse("cmd+l"),
                      let cmdC = Shortcut.parse("cmd+c"),
                      let esc = Shortcut.parse("escape") else {
                    throw ModelFailure(description:"Switch to a browser window to copy the page link.")
                }
                try targetInput.shortcut(cmdL)
                try await Task.sleep(for:.milliseconds(55))
                try targetInput.shortcut(cmdC)
                try await Task.sleep(for:.milliseconds(35))
                try targetInput.shortcut(esc)
                return "Copied link to clipboard."
            }
            if autoExecute || unleashed {return await executeNow(needsHide:false, action)}
            return prepare("Copy page link from \(name)?", action:action)
        case .scroll,.pixels,.pageScroll:
            clear()
            do {
                let browser = BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name)
                guard let bounds = frameOf(window) else {throw InputFailure.changed}
                let webBounds = browser ? targetInput.webViewport() : nil
                let refRect = (webBounds.map { bounds.intersection($0) }.flatMap { $0.isEmpty ? nil : $0 }) ?? bounds
                let viewportHeight = max(120.0, Double(refRect.height))
                let amount:Int
                let smoothSteps:Int
                switch command {
                case .pixels(let n):
                    amount = n
                    smoothSteps = abs(n) <= 220 ? 5 : (abs(n) >= 700 ? 8 : 6)
                case .scroll(let dir):
                    amount = 360 * dir
                    smoothSteps = 6
                case .pageScroll(let pages):
                    amount = Int((viewportHeight * 0.85 * pages).rounded())
                    smoothSteps = 8
                default: return false
                }
                let point = PageInteraction.scrollPoint(window:bounds,pointer:origin,browser:browser,
                    webBounds:webBounds)
                try await targetInput.scrollSmooth(totalPixelsY:amount, steps:smoothSteps, at:point, browser:browser)
                companion.fly(to:point, mood:.working, label:amount >= 0 ? "↓ Scroll" : "↑ Scroll", autoHideAfter:0.65)
                let now = ProcessInfo.processInfo.systemUptime
                lastScroll = (amount >= 0 ? 1 : -1, abs(amount), now)
                lastLiveScrollDirection = amount >= 0 ? .down : .up
                lastLiveScrollAt = now
                windowCache = nil
                status = "Sent scroll to "+name+"." + elapsedTag()
                return true
            } catch {if !Task.isCancelled {status = error.localizedDescription};return false}
        default:return false
        }
    }

    @discardableResult
    func processLiveScrollPartial(_ rawTranscript:String, token:UUID) -> Bool {
        guard turn == token, executionMode.allowsChanges, trusted, !busy, goal == nil, pending == nil else {
            return false
        }
        guard let parsed = LiveScrollParser.parse(
            from:rawTranscript,
            lastDirection:lastLiveScrollDirection,
            inScrollFlow:isInScrollFlow
        ), parsed.isPureScroll else {
            return false
        }
        if parsed.steps.count > liveScrollStepCount {
            let newSteps = Array(parsed.steps[liveScrollStepCount...])
            liveScrollStepCount = parsed.steps.count
            enqueueLiveScroll(newSteps, chain:liveScrollChain)
        }
        return true
    }

    func enqueueLiveScroll(_ steps:[LiveScrollStep], chain:Int? = nil) {
        guard !steps.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = steps.last {
            lastLiveScrollDirection = last.direction
            lastLiveScrollAt = now
        }
        liveScrollPendingSteps.append(contentsOf:steps)
        guard liveScrollTask == nil else { return }
        let expectedChain = chain ?? liveScrollChain
        liveScrollTask = Task { @MainActor [weak self] in
            while let self,
                  !Task.isCancelled,
                  expectedChain == self.liveScrollChain,
                  self.trusted,
                  self.executionMode.allowsChanges,
                  !self.liveScrollPendingSteps.isEmpty {
                let step = self.liveScrollPendingSteps.removeFirst()
                await self.performLiveScroll(step)
            }
            if let self { self.liveScrollTask = nil }
        }
    }

    func performLiveScroll(_ step:LiveScrollStep) async {
        let isBg = executionMode == .background
        let front = NSWorkspace.shared.frontmostApplication
        let app = isBg ? target : (front?.bundleIdentifier == Bundle.main.bundleIdentifier ? target : (front ?? target))
        guard let app, isBg || app.isActive else { return }
        guard unleashed || !WindowReader.excluded(app.bundleIdentifier) else { return }
        let dir = (step.direction == .down ? 1 : -1)
        let amount = dir * step.magnitude.totalPixels
        let cursor = CGEvent(source:nil)?.location ?? pointer
        let isBrowser = BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:app.localizedName ?? "")
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        let win:AXUIElement? = attr(root, "AXFocusedWindow") ?? (isBg ? (attr(root, "AXWindows") as [AXUIElement]?)?.first : nil)
        do {
            if let win {
                let targetInput = InputTarget(pid:app.processIdentifier, window:win, background:isBg)
                try await targetInput.scrollSmooth(totalPixelsY:amount, steps:step.magnitude.steps, at:cursor, browser:isBrowser)
            } else {
                let fallback = InputTarget.resolveFallbackScrollPoint(cursor:cursor, windowFrame:nil, isBrowser:isBrowser) ?? cursor
                try await Events.scrollSmooth(totalPixelsY:amount, steps:step.magnitude.steps, at:fallback, preserveCursor:true) { ev in
                    if isBg { ev.postToPid(app.processIdentifier) } else { ev.post(tap:.cghidEventTap) }
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            lastScroll = (dir, step.magnitude.totalPixels, now)
            lastLiveScrollDirection = step.direction
            lastLiveScrollAt = now
            windowCache = nil
            status = step.direction == .down ? "Scrolled down." : "Scrolled up."
        } catch {
            // Keep smooth live scroll resilient to transient cancellation.
        }
    }

    /// Execute a slot-bound `CompiledSkill` locally at OS speed (~40 ms/step, $0 tokens).
    /// Self-heals cleanly: if any semantic target fails to ground, demotes the skill and hands off to the AI brain.
    func runCompiledSkill(_ match: SkillMatch, originalRequest: String) {
        let token = generation
        busy = true
        status = "Running compiled skill (\(match.instantiatedSteps.count) steps · $0)…"
        run = Task { @MainActor [weak self] in
            guard let self else { return }
            var completedCount = 0
            for (idx, step) in match.instantiatedSteps.enumerated() {
                guard token == self.generation, !Task.isCancelled else { return }
                let ok: Bool
                switch step.kind {
                case .open:
                    self.ownLaunch = true
                    if let url = appURL(step.target) {
                        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
                        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                        try? await Task.sleep(nanoseconds: 180_000_000)
                        self.refresh()
                        ok = true
                    } else {
                        ok = await SpotlightDriver.run(scope: .applications, query: step.target, autoSubmit: true)
                        try? await Task.sleep(nanoseconds: 220_000_000)
                        self.refresh()
                    }
                    self.ownLaunch = false

                case .visit:
                    if let url = Visit.validateHTTPS(step.target), !SafetyGuard.isRiskyURL(url) {
                        ok = await self.perform(.visit(Visit(browser: nil, url: url)), autoExecute: true)
                    } else {
                        ok = false
                    }

                case .spotlight:
                    let scope = SpotlightScope(rawValue: step.target) ?? .all
                    ok = await SpotlightDriver.run(scope: scope, query: step.value, autoSubmit: !step.value.isEmpty)
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    self.refresh()

                case .awaitSettle:
                    let ms = Int(step.target) ?? 900
                    if let app = self.target {
                        await SemanticGrounder.awaitWindowSettle(
                            pid: app.processIdentifier,
                            bundleID: app.bundleIdentifier,
                            afterSequence: LiveScreenFeed.shared.latestSequence,
                            maxWaitMs: min(2000, max(200, ms))
                        )
                    }
                    ok = true

                case .menu:
                    if let app = self.target, self.trusted {
                        let menus = OSActionGraph.harvestMenuActions(pid: app.processIdentifier, bundleID: app.bundleIdentifier, unleashed: self.unleashed)
                        if let hit = OSActionGraph.match(request: step.target, in: menus), (!hit.action.requiresConfirmation || self.unleashed) {
                            ok = OSActionGraph.performMenuAction(hit.action)
                        } else {
                            ok = false
                        }
                    } else {
                        ok = false
                    }

                case .clickLabel:
                    if let app = self.target, self.trusted {
                        let root = AXUIElementCreateApplication(app.processIdentifier)
                        AXUIElementSetMessagingTimeout(root, 0.14)
                        let win = attr(root, "AXFocusedWindow") as AXUIElement?
                        let ctrls = win.map { scan($0) } ?? []
                        let menus = OSActionGraph.harvestMenuActions(pid: app.processIdentifier, bundleID: app.bundleIdentifier, unleashed: self.unleashed)
                        var resolved = SemanticGrounder.resolve(query: step.target, controls: ctrls, ocr: [], menuActions: menus, unleashed: self.unleashed)
                        if resolved == nil, self.visionEnabled, self.canShareWindow(app), CGPreflightScreenCaptureAccess(),
                           let img = try? await WindowReader.capture(app.processIdentifier, maxEdge: 960) {
                            let ocr = WindowReader.recognizeWithCoords(img, detailed: false)
                            resolved = SemanticGrounder.resolve(query: step.target, controls: ctrls, ocr: ocr, menuActions: menus, unleashed: self.unleashed)
                        }
                        switch resolved {
                        case .menu(let m, _):
                            ok = (!m.requiresConfirmation || self.unleashed) && OSActionGraph.performMenuAction(m)
                        case .control(let c, _):
                            if let np = NormalizedPoint(x: c.normX, y: c.normY) {
                                ok = await self.perform(.clickXY(np), autoExecute: true)
                            } else { ok = false }
                        case .ocr(_, let np, _):
                            ok = await self.perform(.clickXY(np), autoExecute: true)
                        case nil:
                            ok = false
                        }
                    } else {
                        ok = false
                    }

                case .typeInto:
                    if let app = self.target, self.trusted {
                        let root = AXUIElementCreateApplication(app.processIdentifier)
                        AXUIElementSetMessagingTimeout(root, 0.14)
                        let win = attr(root, "AXFocusedWindow") as AXUIElement?
                        let ctrls = win.map { scan($0) } ?? []
                        let resolved = SemanticGrounder.resolve(query: step.target, controls: ctrls, ocr: [], menuActions: [], preferEditable: true, unleashed: self.unleashed)
                        let pt: NormalizedPoint? = {
                            switch resolved {
                            case .control(let c, _): return NormalizedPoint(x: c.normX, y: c.normY)
                            case .ocr(_, let np, _): return np
                            default: return nil
                            }
                        }()
                        if let pt, await self.perform(.clickXY(pt), autoExecute: true) {
                            try? await Task.sleep(nanoseconds: 55_000_000)
                            ok = await self.perform(.type(step.value), autoExecute: true, allowWebAreaTyping: true)
                        } else {
                            ok = false
                        }
                    } else {
                        ok = false
                    }

                case .type:
                    ok = await self.perform(.type(step.target), autoExecute: true, allowWebAreaTyping: true)

                case .key:
                    if let sc = Shortcut.parse(step.target) {
                        ok = await self.perform(.key(sc), autoExecute: true)
                    } else {
                        ok = false
                    }

                case .scroll:
                    ok = await self.perform(.scroll(step.target.lowercased().hasPrefix("up") ? -1 : 1), autoExecute: true)
                }

                if !ok {
                    ParameterizedSkillCompiler.shared.recordFailure(id: match.skill.id)
                    self.busy = false
                    if completedCount == 0 {
                        // Nothing mutated yet — seamlessly hand off to the AI brain with zero wasted state!
                        self.beginGoal(originalRequest)
                    } else {
                        self.status = "Compiled skill stopped at step \(idx + 1) — handing off…"
                        self.beginGoal(originalRequest)
                    }
                    return
                }
                completedCount += 1
                if idx + 1 < match.instantiatedSteps.count {
                    try? await Task.sleep(nanoseconds: 45_000_000)
                }
            }
            guard token == self.generation, !Task.isCancelled else { return }
            self.windowCache = nil
            self.busy = false
            self.status = "Skill replayed (\(completedCount) steps · $0)\(self.elapsedTag())"
            if self.quietActions {
                self.expanded = false
                self.toastTask?.cancel()
                self.toastVisible = false
                VoiceCues.shared.play(.done)
            } else if !self.expanded {
                self.flashToast(duration: 1.6)
            }
            self.resumeVoice()
        }
    }

    private func performRewind() async -> Bool {
        if await performTimeTravelUndo(steps: nil) {
            _ = ActionJournal.shared.takeLastCompletedEntries()
            return true
        }
        clear()
        let entries = ActionJournal.shared.takeLastCompletedEntries()
        guard !entries.isEmpty else {
            status = "Nothing recent to rewind."
            return false
        }
        let summary = ActionJournal.summarize(entries:entries)
        var restoreBundleID:String? = nil
        var hadMutatingError = false
        for entry in entries.reversed() {
            switch entry {
            case .switchedFromApp(let bid, _):
                restoreBundleID = bid
            case .openedURL:
                if AXIsProcessTrusted(),
                   let app = target ?? NSWorkspace.shared.frontmostApplication,
                   app.bundleIdentifier != Bundle.main.bundleIdentifier,
                   let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                   let cmdW = Shortcut.parse("cmd+w") {
                    let ti = InputTarget(pid:app.processIdentifier, window:win, background:executionMode == .background)
                    do {
                        try ti.shortcut(cmdW)
                        try? await Task.sleep(for:.milliseconds(60))
                    } catch { hadMutatingError = true }
                }
            case .typedText(_, let bid):
                if let bid, let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier:bid).first, !targetApp.isActive {
                    _ = targetApp.activate()
                    try? await Task.sleep(for:.milliseconds(70))
                }
                if AXIsProcessTrusted(),
                   let app = (bid.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier:$0).first }) ?? target ?? NSWorkspace.shared.frontmostApplication,
                   app.bundleIdentifier != Bundle.main.bundleIdentifier,
                   let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                   let cmdZ = Shortcut.parse("cmd+z") {
                    let ti = InputTarget(pid:app.processIdentifier, window:win, background:executionMode == .background)
                    do {
                        try ti.shortcut(cmdZ)
                        try? await Task.sleep(for:.milliseconds(60))
                    } catch { hadMutatingError = true }
                }
            }
        }
        if let bid = restoreBundleID,
           bid != Bundle.main.bundleIdentifier,
           let priorApp = NSRunningApplication.runningApplications(withBundleIdentifier:bid).first,
           !priorApp.isActive {
            _ = priorApp.activate()
        }
        windowCache = nil
        status = (hadMutatingError ? "Partially rewound \(summary)." : "Rewound \(summary).") + elapsedTag()
        return !hadMutatingError
    }

    /// Time-Travel Multi-Step Undo: rolls back `steps` reversible checkpoints (or the entire latest task when `steps == nil`),
    /// restoring files/clipboard/tabs/edits and teaching Negative Memory not to repeat rolled-back actions.
    @discardableResult
    func performTimeTravelUndo(steps: Int?) async -> Bool {
        clear()
        let plan = TimeTravelUndoManager.shared.takeRewindPlan(steps: steps)
        guard !plan.instructions.isEmpty else {
            if let steps {
                status = "Nothing recent to undo (\(steps) step\(steps == 1 ? "" : "s"))."
                if !expanded { flashToast(duration: 2.0) }
            }
            return false
        }
        var hadError = false
        func sendKey(_ chordStr: String, toBundleID bid: String?) async {
            if let bid, let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first, !targetApp.isActive {
                _ = targetApp.activate()
                try? await Task.sleep(for: .milliseconds(70))
            }
            guard AXIsProcessTrusted(),
                  let app = (bid.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }) ?? target ?? NSWorkspace.shared.frontmostApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  let win: AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                  let sc = Shortcut.parse(chordStr) else {
                hadError = true
                return
            }
            let ti = InputTarget(pid: app.processIdentifier, window: win, background: executionMode == .background)
            do {
                try ti.shortcut(sc)
                try? await Task.sleep(for: .milliseconds(65))
            } catch {
                hadError = true
            }
        }

        for inst in plan.instructions {
            switch inst {
            case .sendUndo(let bid):
                await sendKey("cmd+z", toBundleID: bid)
            case .closeTab(let bid, _):
                await sendKey("cmd+w", toBundleID: bid)
            case .reopenTab(let bid):
                await sendKey("cmd+shift+t", toBundleID: bid)
            case .restoreClipboard(let prev):
                NSPasteboard.general.clearContents()
                if let prev { NSPasteboard.general.setString(prev, forType: .string) }
            case .restoreFile(let path, let data):
                do {
                    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
                } catch {
                    hadError = true
                }
            case .trashFile(let path):
                let url = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: path) {
                    do {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    } catch {
                        hadError = true
                    }
                }
            case .activateApp(let bid):
                if bid != Bundle.main.bundleIdentifier,
                   let prior = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first,
                   !prior.isActive {
                    _ = prior.activate()
                }
            }
        }
        windowCache = nil
        let msg = (hadError ? "Partially rolled back \(plan.summary)." : "Rolled back \(plan.summary).") + elapsedTag()
        status = msg
        LiveExecutionHUD.shared.update(phase: .done, headline: msg, autoHideAfter: 2.0)
        if !expanded { flashToast(duration: 2.2) }
        return !hadError
    }
}

private extension Array {
    subscript(safe index:Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}


extension InputTarget {
    func webViewport() -> CGRect? {
        var node = field
        for _ in 0..<24 {
            guard let item = node else {break}
            if attr(item,"AXRole") as String? == "AXWebArea" {return frameOf(item)}
            node = attr(item,"AXParent")
        }
        return nil
    }

    @MainActor func searchPage(_ query:String,host:String,app:NSRunningApplication) async throws {
        func validatePage() throws {
            try Task.checkCancellation()
            try validate()
            guard let active:AXUIElement = attr(root,"AXFocusedWindow"), CFEqual(window,active),
                  let live = BrowserContext.inspect(app:app,window:window).host,
                  VisualIntent.sameSite(live,host) else {throw InputFailure.changed}
        }
        try validatePage()
        var matches:[Control] = []
        for attempt in 0..<3 {
            matches = scan(window).filter { c in
                guard c.inWebArea else {return false}
                return PageInteraction.isSearchInput(web:c.inWebArea,role:attr(c.item,"AXRole") ?? "",
                    subrole:attr(c.item,"AXSubrole") ?? "",label:c.label)
            }
            if !matches.isEmpty || attempt == 2 {break}
            try await Task.sleep(for:.milliseconds(100))
        }
        guard let match = PageInteraction.unique(matches) else {
            throw ModelFailure(description:"I couldn’t identify one visible search field on this page. No search was sent.")
        }
        let input = match.item
        try validatePage()
        guard SafetyGuard.isUnleashed() || (!isSecure(input) && !SafetyGuard.isRiskyLabel(match.label, unleashed:false)) else {throw InputFailure.secure}
        if AXUIElementSetAttributeValue(input,"AXFocused" as CFString,kCFBooleanTrue) != .success {
            let current:AXUIElement? = attr(root,"AXFocusedUIElement")
            if current.map({CFEqual($0,input)}) != true {
                guard AXUIElementPerformAction(input,"AXPress" as CFString) == .success else {throw InputFailure.changed}
            }
        }
        for _ in 0..<10 {
            if let active:AXUIElement = attr(root,"AXFocusedUIElement"), CFEqual(active,input) {break}
            try await Task.sleep(for:.milliseconds(25))
        }
        let focused = InputTarget(pid:pid,window:window,background:background)
        guard let field = focused.field, CFEqual(input,field) else {throw InputFailure.changed}
        try validatePage()
        if let old:String = attr(input,"AXValue"), !old.isEmpty {
            try focused.shortcut(Shortcut.parse("cmd+a")!)
            try await Task.sleep(for:.milliseconds(45))
            guard let selected:String = attr(input,"AXSelectedText"), selected == old else {throw InputFailure.uncertain}
        }
        _ = try await focused.type(query)
        for _ in 0..<12 {
            try Task.checkCancellation()
            if attr(input,"AXValue") as String? == query {break}
            try await Task.sleep(for:.milliseconds(25))
        }
        try validatePage()
        guard attr(input,"AXValue") as String? == query else {throw InputFailure.uncertain}
        try focused.shortcut(Shortcut.parse("enter")!)
    }
}
