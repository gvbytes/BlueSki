import ApplicationServices
import CoreGraphics
import Foundation

@main
enum RuntimeFeatureTests {
    static var passed = 0
    static var failed = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL: \(name)\n", stderr)
        }
    }

    static func main() async {
        testLocalScreenWatcherParser()
        testScreenEntitySnapper()
        testVoiceSkillsAndRoutineStore()
        testClickGrounderAndAccuracyLog()
        testLoopBreakerAndFingerprints()
        testOpenMicWindow()
        testSpendingGuard()
        testEarlyAppPrefetch()
        testDynamicSpeechBiasAndLattice()
        testFastHandAndSpeculativeDraftEquivalence()
        testOSActionGraphSemanticResolution()
        testPlanOnceSemanticExecution()
        testDualCortexRouter()
        testSpotlightIndexAndDriver()
        testReactiveAutopilotAndHUD()
        await testAdaptiveThinkingPolicy()
        await testLiveSteering()
        testParameterizedSkillCompiler()
        testEpisodicRingBuffer()
        testTimeTravelUndo()
        testSpatialPrecisionVisionAndPath()
        testOutputBudgetAndEarlyCutoff()
        testAntigravityEngineUpgrades()
        await testRound2VoiceSafetyStabilityAndDetour()

        print("Runtime feature tests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }

    // MARK: - 1. Zero-Token Local Screen Watcher
    static func testLocalScreenWatcherParser() {
        check(LocalScreenWatcher.isCancelCommand("cancel watchers"), "Cancel watchers phrase")
        check(LocalScreenWatcher.isCancelCommand("Stop watching."), "Stop watching with punctuation")
        check(!LocalScreenWatcher.isCancelCommand("watch a video on youtube"), "Does not mis-cancel regular speech")

        let buildWatch = LocalScreenWatcher.parseCommand("Tell me when this build finishes")
        check(buildWatch?.trigger == .visuallyFinished, "Build finish uses visuallyFinished trigger")
        check(buildWatch?.followUpCommand == nil, "Build finish has no auto-action")

        let ocrWatch = LocalScreenWatcher.parseCommand("Alert me when the page says \"Deployed\"")
        check(ocrWatch?.trigger == .ocrKeyword("Deployed"), "Quoted OCR keyword parsed cleanly")

        let actionWatch = LocalScreenWatcher.parseCommand("click Join when the host starts")
        check(actionWatch?.trigger == .ocrKeyword("Join"), "Action-when-condition extracts OCR keyword")
        check(actionWatch?.followUpCommand == "click Join", "Action-when-condition preserves follow-up command")

        check(LocalScreenWatcher.parseCommand("if someone tells me when it finishes") == nil, "Ignores third-person hypothetical chatter")
    }

    // MARK: - 2. Post-ASR Screen Entity Snapper (<2 ms)
    static func testScreenEntitySnapper() {
        let entities = ScreenEntitySnapper.extractEntities(
            axLabels: ["Supabase", "Antigravity", "Playwright", "GitHub", "Linear", "open", "password123"],
            windowTitle: "Dashboard — Vercel | Settings"
        )
        check(entities.contains("Supabase"), "Extracts distinctive app/UI labels")
        check(entities.contains("Vercel"), "Extracts distinctive window title segments")
        check(!entities.contains("open"), "Never extracts protected verbs")

        let res1 = ScreenEntitySnapper.snap("open super base", entities: entities)
        check(res1.didSnap && res1.text == "open Supabase", "Snaps joined phonetic 2-word mis-split 'super base' -> 'Supabase'")

        let res2 = ScreenEntitySnapper.snap("click linier", entities: entities)
        check(res2.didSnap && res2.text == "click Linear", "Snaps 1-word phonetic typo 'linier' -> 'Linear'")

        let res3 = ScreenEntitySnapper.snap("open tab and scroll down", entities: entities)
        check(!res3.didSnap && res3.text == "open tab and scroll down", "Protected words shield prevents mutating normal commands")

        let res4 = ScreenEntitySnapper.snap("click play wright", entities: entities)
        check(res4.didSnap && res4.text == "click Playwright", "Snaps 'play wright' -> 'Playwright'")

        let res5 = ScreenEntitySnapper.snap("open get hub", entities: entities)
        check(res5.didSnap && res5.text == "open GitHub", "Snaps 'get hub' -> 'GitHub'")

        // Latency sanity check: 20 snaps over 40 entities should complete rapidly even on shared CI VMs.
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<20 {
            _ = ScreenEntitySnapper.snap("open super base and click linier", entities: entities)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        check(elapsedMs < 250.0, "ScreenEntitySnapper stays fast per utterance (\(elapsedMs) ms for 20 runs)")
    }

    // MARK: - 3. Voice-Taught Skills + RoutineStore Integration
    static func testVoiceSkillsAndRoutineStore() {
        check(VoiceSkillParser.parse("list my skills") == .list, "Parses list skills")
        check(VoiceSkillParser.parse("delete skill morning setup") == .delete(name: "morning setup"), "Parses delete skill")
        check(VoiceSkillParser.parse("save that as a skill called quick check") == .saveRecent(name: "quick check"), "Parses save recent skill")

        let def1 = VoiceSkillParser.parse("When I say good morning, open Mail then open Calendar")
        check(def1 == .define(name: "good morning", steps: ["open Mail", "open Calendar"]), "Parses 'when I say X, Y then Z'")

        let def2 = VoiceSkillParser.parse("make a skill called daily brief: open Notes and then scroll down")
        check(def2 == .define(name: "daily brief", steps: ["open Notes", "scroll down"]), "Parses 'make a skill called X: ...'")

        // Verify RoutineStore end-to-end save, "run skill" resolve, and remove(named:).
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("blueski-skill-test-\(UUID().uuidString)")
        let storeURL = tmpDir.appendingPathComponent("routines.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = RoutineStore(storageURL: storeURL)
        do {
            _ = try store.save(name: "good morning", steps: ["open Mail", "open Calendar"])
            let m1 = try store.resolve(input: "good morning")
            check(m1?.routine.name == "good morning" && m1?.commands.count == 2, "Resolves skill by exact voice trigger")
            let m2 = try store.resolve(input: "run skill good morning")
            check(m2?.routine.name == "good morning", "Resolves skill with 'run skill' prefix")
            let m3 = try store.resolve(input: "skill good morning")
            check(m3?.routine.name == "good morning", "Resolves skill with 'skill' prefix")
            check(store.remove(named: "Good Morning"), "Case-insensitive remove(named:) deletes skill")
            let m4 = try store.resolve(input: "good morning")
            check(m4 == nil, "Deleted skill no longer matches")
        } catch {
            check(false, "RoutineStore skill lifecycle threw unexpected error: \(error)")
        }
    }

    // MARK: - 4. 10-pt Magnetic Click Snap + 2× Close-Up + Accuracy Telemetry
    static func testClickGrounderAndAccuracyLog() {
        let win = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let dummyAX = AXUIElementCreateSystemWide()
        let btn = Control(
            item: dummyAX,
            label: "Send",
            frame: CGRect(x: 480, y: 485, width: 60, height: 30), // normBox: (480, 485, 60, 30), center: (510, 500)
            windowBounds: win
        )

        // Direct hit inside button should NOT snap
        let direct = ClickGrounder.magneticSnap(point: NormalizedPoint(x: 505, y: 500)!, controls: [btn], windowBounds: win)
        check(direct.landedOnControl && !direct.snapped && direct.point == NormalizedPoint(x: 505, y: 500)!, "Direct inside-box click stays exact")

        // 6 pt outside right edge (546 vs maxX=540) -> magnetically snaps to button center (510, 500)
        let nearMiss = ClickGrounder.magneticSnap(point: NormalizedPoint(x: 546, y: 500)!, controls: [btn], windowBounds: win)
        check(nearMiss.snapped && nearMiss.landedOnControl && nearMiss.matchedLabel == "Send", "6-pt near miss snaps onto Send button")
        check(nearMiss.point == NormalizedPoint(x: 510, y: 500)!, "Snapped coordinate lands cleanly on control center")

        // 40 pt away -> outside 10-pt magnetic radius, left untouched
        let farMiss = ClickGrounder.magneticSnap(point: NormalizedPoint(x: 580, y: 500)!, controls: [btn], windowBounds: win)
        check(!farMiss.snapped && !farMiss.landedOnControl, "40-pt far click is never falsely snapped")

        // 2× Close-Up crop near top-left corner clamps cleanly inside 0...1000
        let cornerCrop = ClickGrounder.missedClickCloseUp(around: NormalizedPoint(x: 20, y: 15)!)
        check(cornerCrop.x == 0 && cornerCrop.y == 0 && cornerCrop.w == 360 && cornerCrop.h == 360, "Close-up crop clamps at top-left edge")
        let bottomRightCrop = ClickGrounder.missedClickCloseUp(around: NormalizedPoint(x: 990, y: 995)!)
        check(bottomRightCrop.x == 640 && bottomRightCrop.y == 640, "Close-up crop clamps at bottom-right edge")

        // ClickAccuracyLog summary math
        let log = ClickAccuracyLog()
        log.record(ClickSample(model: "test-m", landedOnControl: true, snapped: false, changedNothing: false, failed: false))
        log.record(ClickSample(model: "test-m", landedOnControl: true, snapped: true, changedNothing: false, failed: false))
        log.record(ClickSample(model: "test-m", landedOnControl: false, snapped: false, changedNothing: true, failed: false))
        let sum = log.summarize()["test-m"]
        check(sum?.clicks == 3 && sum?.onControl == 1 && sum?.offControl == 2 && sum?.snapped == 1 && sum?.changedNothing == 1, "ClickAccuracyLog aggregates cleanly")
    }

    // MARK: - 5. StateFingerprint & State-Graph LoopBreaker
    static func testLoopBreakerAndFingerprints() {
        let sA = StateFingerprint(bundleID: "com.apple.Safari", windowTitle: "Inbox", url: "https://mail.example.com/inbox/", screenHash: 0b1111_0000)
        let sAJitter = StateFingerprint(bundleID: "com.apple.Safari", windowTitle: "Inbox", url: "https://mail.example.com/inbox", screenHash: 0b1111_0011)
        let sB = StateFingerprint(bundleID: "com.apple.Safari", windowTitle: "Settings", url: "https://mail.example.com/settings", screenHash: 0b0000_1111)
        check(sA.matches(sAJitter), "StateFingerprint tolerates <=2-bit visual jitter and trailing URL slash")
        check(!sA.matches(sB), "Distinct window/URL states do not match")

        // Failed repeat hard-blocking
        var lb1 = LoopBreaker()
        check(lb1.evaluate(turn: 1, state: sA, actionSignature: "click:500,500", failed: true, stateChanged: false) == .ok, "First failure recorded")
        if case .blockFailedRepeat = lb1.evaluate(turn: 2, state: sAJitter, actionSignature: "click:500,500", failed: false, stateChanged: false) {
            check(true, "Hard-blocks repeating exact failed (state, action)")
        } else {
            check(false, "Expected blockFailedRepeat for repeated failed action")
        }

        // 2-step cycle detection (A -> B -> A -> B) + halt after maxStagnantRecoveries
        var lb2 = LoopBreaker()
        check(lb2.evaluate(turn: 1, state: sA, actionSignature: "click:tabB", failed: false, stateChanged: true) == .ok, "Cycle step 1")
        check(lb2.evaluate(turn: 2, state: sB, actionSignature: "click:tabA", failed: false, stateChanged: true) == .ok, "Cycle step 2")
        check(lb2.evaluate(turn: 3, state: sA, actionSignature: "click:tabB", failed: false, stateChanged: true) == .ok, "Cycle step 3")
        if case .escalateCycle(let len, _, _) = lb2.evaluate(turn: 4, state: sB, actionSignature: "click:tabA", failed: false, stateChanged: true) {
            check(len == 2, "Detects 2-step UI ping-pong cycle")
        } else {
            check(false, "Expected 2-step cycle escalation")
        }

        // 1-step stagnant repeat escalation -> halt
        var lb3 = LoopBreaker()
        _ = lb3.evaluate(turn: 1, state: sA, actionSignature: "click:100,100", failed: false, stateChanged: false)
        _ = lb3.evaluate(turn: 2, state: sA, actionSignature: "click:100,100", failed: false, stateChanged: false)
        let d3 = lb3.evaluate(turn: 3, state: sA, actionSignature: "click:100,100", failed: false, stateChanged: false)
        if case .escalateCycle(1, 1, _) = d3 { check(true, "Escalates after 3 stagnant repeats") } else { check(false, "Expected 1-step escalation") }
        _ = lb3.evaluate(turn: 4, state: sA, actionSignature: "click:100,100", failed: false, stateChanged: false)
        let d5 = lb3.evaluate(turn: 5, state: sA, actionSignature: "click:100,100", failed: false, stateChanged: false)
        if case .haltAndAskUser = d5 { check(true, "Halts and asks user after repeated stagnant recoveries") } else { check(false, "Expected haltAndAskUser") }
    }

    // MARK: - 6. Smart Open-Mic Window
    static func testOpenMicWindow() {
        check(OpenMicWindow.isSleepCommand("sleep"), "Recognizes 'sleep'")
        check(OpenMicWindow.isSleepCommand("go to sleep."), "Recognizes 'go to sleep.'")
        check(!OpenMicWindow.isSleepCommand("sleep 200ms"), "Does not confuse DSL sleep with standby command")

        var win = OpenMicWindow(startedAt: 100.0)
        check(win.ending(at: 200.0, windowMinutes: 5) == nil, "Active within 5-minute window")
        check(win.ending(at: 400.0, windowMinutes: 5) == .silence, "Ends due to silence after 5 minutes")

        // 3 consecutive side-talk utterances past 60 s idle -> conversation auto-standby
        win.recordUse(at: 500.0)
        win.recordSideTalk()
        win.recordSideTalk()
        check(win.ending(at: 570.0, windowMinutes: 5) == nil, "2 side-talk utterances do not trigger standby yet")
        win.recordSideTalk()
        check(win.ending(at: 530.0, windowMinutes: 5) == nil, "3 side-talk utterances before 60 s do not trigger standby")
        check(win.ending(at: 565.0, windowMinutes: 5) == .conversation, "3 side-talk utterances past 60 s trigger conversation standby")
    }

    // MARK: - 7. SpendingGuard ($0 Local & CLI Subscriptions, Doubling Checkpoints for Cloud APIs)
    static func testSpendingGuard() {
        check(SpendingGuard.estimateTurnUSD(backend: .local, model: "qwen", inputChars: 4000, hasImage: true) == 0.0, "Local Ollama costs $0")
        check(SpendingGuard.estimateTurnUSD(backend: .codexCLI, model: "codex", inputChars: 4000, hasImage: true) == 0.0, "Codex CLI subscription costs $0")
        check(SpendingGuard.estimateTurnUSD(backend: .claudeCode, model: "claude", inputChars: 4000, hasImage: true) == 0.0, "Claude Code subscription costs $0")
        check(SpendingGuard.estimateTurnUSD(backend: .antigravity, model: "gemini", inputChars: 4000, hasImage: true) == 0.0, "Antigravity CLI subscription costs $0")

        let cloudCost = SpendingGuard.estimateTurnUSD(backend: .openAI, model: "gpt-5.4", inputChars: 4000, hasImage: true)
        check(cloudCost > 0.0 && cloudCost < 0.05, "Paid cloud API turn has realistic positive USD estimate")

        check(SpendingGuard.evaluate(commandSpendUSD: 0.10, nextCheckpointUSD: 0.25, todaySpendUSD: 1.0, dailyLimitUSD: 5.0) == .proceed, "Below checkpoints proceeds")
        check(SpendingGuard.evaluate(commandSpendUSD: 0.26, nextCheckpointUSD: 0.25, todaySpendUSD: 1.0, dailyLimitUSD: 5.0) == .askToContinue(spentUSD: 0.26), "Crossing command checkpoint pauses to ask")
        check(SpendingGuard.nextCheckpoint(after: 0.25, spentUSD: 0.26) == 0.52, "Checkpoint doubles cleanly")
        check(SpendingGuard.evaluate(commandSpendUSD: 0.05, nextCheckpointUSD: 0.25, todaySpendUSD: 5.00, dailyLimitUSD: 5.0) == .stopForDailyLimit(limitUSD: 5.0), "Daily limit stops cleanly")
    }

    // MARK: - 8. "Starts Before You Finish" Speculative App Prefetch
    static func testEarlyAppPrefetch() {
        let installedApps: Set<String> = ["safari", "google chrome", "notes", "slack"]
        let isInstalled: (String) -> Bool = { installedApps.contains($0.lowercased()) }

        // Do NOT prefetch while user is still saying app name ("open Google" might become "Google Chrome")
        check(EarlyAppPrefetch.detectAppToPrefetch(partialTranscript: "open Safari", installed: isInstalled) == nil, "Waits for boundary word before prefetching")
        check(EarlyAppPrefetch.detectAppToPrefetch(partialTranscript: "open Google", installed: isInstalled) == nil, "Waits on partial multi-word app name")

        // Prefetch as soon as boundary word appears
        check(EarlyAppPrefetch.detectAppToPrefetch(partialTranscript: "open Safari and go to", installed: isInstalled) == "Safari", "Prefetches Safari mid-sentence")
        check(EarlyAppPrefetch.detectAppToPrefetch(partialTranscript: "switch to Google Chrome and check", installed: isInstalled) == "Google Chrome", "Prefetches multi-word Google Chrome mid-sentence")
        check(EarlyAppPrefetch.detectAppToPrefetch(partialTranscript: "open FakeApp and search", installed: isInstalled) == nil, "Ignores uninstalled apps")
    }

    // MARK: - 9. Dynamic Live Speech Bias + Self-Correction + N-Best & Word Lattice Repair
    static func testDynamicSpeechBiasAndLattice() {
        // Dynamic contextual strings redact secrets and prioritize live screen controls + host + skills + apps
        let syntheticToken = "sk-" + "0000000000" + "aaaaaaaaaaaaaaa"
        let ctx = DynamicSpeechBias.buildContextualStrings(
            axLabels: ["Merge pull request", "Sign in", syntheticToken],
            windowTitle: "Pull Requests — BlueSki",
            browserHost: "www.example-dev.org",
            ocrTexts: ["Deployed", "This is a very long sentence that should not be biased"],
            skillNames: ["morning setup"],
            runningApps: ["Xcode", "Notes"],
            installedApps: ["Linear"]
        )
        check(ctx.contains("Merge pull request"), "Biases Apple Speech with live AX buttons")
        check(ctx.contains("example-dev.org"), "Biases Apple Speech with active browser host")
        check(ctx.contains("morning setup"), "Biases Apple Speech with saved voice skills")
        check(ctx.contains("Xcode") && ctx.contains("Linear"), "Biases Apple Speech with running/installed apps")
        check(!ctx.contains(where: { $0.contains(syntheticToken) }), "Never leaks secrets into speech contextualStrings")

        // Mid-sentence spoken self-corrections & hesitations
        let c1 = SpeechLatticeResolver.collapseSelfCorrections("open Safari, wait no, Chrome")
        check(c1.changed && c1.text == "open Chrome", "Preserves leading verb on single-noun self-correction ('open Safari, wait no, Chrome' -> 'open Chrome')")

        let c2 = SpeechLatticeResolver.collapseSelfCorrections("click Settings, no wait, click Profile")
        check(c2.changed && c2.text == "click Profile", "Replaces full clause after 'no wait' pivot")

        let c3 = SpeechLatticeResolver.collapseSelfCorrections("uh um click click Save")
        check(c3.changed && c3.text == "click Save", "Strips hesitation fillers and doubled stutter")

        let c4 = SpeechLatticeResolver.collapseSelfCorrections("type uh hello there")
        check(!c4.changed && c4.text == "type uh hello there", "Never strips fillers inside verbatim dictation")

        // N-best hypothesis reranking against installed apps & live controls
        let installed: (String) -> Bool = { ["claude", "safari", "notes"].contains($0.lowercased()) }
        let nbestBundle = SpeechCaptureBundle(
            primary: "open cloud",
            alternatives: ["open Claude"],
            segments: []
        )
        let r1 = SpeechLatticeResolver.resolve(bundle: nbestBundle, entities: ["Claude"], installed: installed)
        check(r1.text == "open Claude" && r1.didRepair, "N-best reranker promotes installed/visible app hypothesis ('open cloud' -> 'open Claude')")

        // Per-word low-confidence lattice repair ("new tap" with alt "tab" -> "new tab" via live AXMenuBar entity!)
        let latticeBundle = SpeechCaptureBundle(
            primary: "new tap",
            alternatives: [],
            segments: [
                SpeechWordLattice(substring: "new", confidence: 0.95, alternatives: []),
                SpeechWordLattice(substring: "tap", confidence: 0.44, alternatives: ["tab", "top"])
            ]
        )
        let r2 = SpeechLatticeResolver.resolve(bundle: latticeBundle, entities: ["New Tab", "Close Tab"], installed: installed)
        check(r2.text == "new tab" && r2.didRepair, "Per-word low-confidence lattice repairs 'new tap' -> 'new tab' against live menu entities")

        // Uncertain word preserved as compact acoustic hint for the AI brain when no local match wins
        let ambiguousBundle = SpeechCaptureBundle(
            primary: "check the pool",
            alternatives: ["check the pull"],
            segments: [
                SpeechWordLattice(substring: "pool", confidence: 0.52, alternatives: ["pull", "poll"])
            ]
        )
        let r3 = SpeechLatticeResolver.resolve(bundle: ambiguousBundle, entities: [], installed: installed)
        check(r3.uncertaintyNote?.contains("pull") == true, "Preserves low-confidence acoustic alternatives as compact AI hint")
    }

    // MARK: - 10. System-1 Fast Hand Parser, Router & Relaxed Speculative Draft Promotion
    static func testFastHandAndSpeculativeDraftEquivalence() {
        check(FastHandRouter.parseResponse("click 4") == .action(Decision(action: "click", argument: "4")), "FastHand parses numbered control click")
        check(FastHandRouter.parseResponse("click 420,180") == .escalate, "FastHand blocks blind ungrounded pixel coordinates from 3B text model")
        check(FastHandRouter.parseResponse("REWRITE open Notes and write a list") == .rewrite("open Notes and write a list"), "FastHand parses clarified intent rewrite")
        check(FastHandRouter.parseResponse("ESCALATE") == .escalate, "FastHand parses explicit escalation")
        check(FastHandRouter.parseResponse("```text\nkey cmd+t\n```") == .action(Decision(action: "key", argument: "cmd+t")), "FastHand strips code fences cleanly")

        let agyCfg = ModelConfig(backend: .antigravity, model: "gemini-4-hydrogen-low")
        check(
            ModelRouter.shouldTryFastHand(request: "click sign in", hasControls: true, hasOCR: false, asrUncertain: false, localBrainAvailable: true, provider: agyCfg),
            "System-1 Fast Hand activates for single-step browser/native clicks when Antigravity is selected"
        )
        check(
            !ModelRouter.shouldTryFastHand(request: "open Mail and then summarize all my unread threads", hasControls: true, hasOCR: true, asrUncertain: false, localBrainAvailable: true, provider: agyCfg),
            "System-1 Fast Hand skips complex multi-step requests and goes straight to Antigravity"
        )
        check(
            !ModelRouter.shouldTryFastHand(request: "what is on this page?", hasControls: true, hasOCR: true, asrUncertain: false, localBrainAvailable: true, provider: agyCfg),
            "System-1 Fast Hand skips pure read-only questions"
        )

        // Relaxed speculative draft matching avoids throwing away pre-computed Turn-1 thinking on polite/filler tweaks
        check(SpeculativeEngine.draftsEquivalent("click the submit button", "uh click the submit button please"), "Speculative draft survives filler/politeness additions")
        check(SpeculativeEngine.draftsEquivalent("open the latest pull request", "open the latest pull requests"), "Speculative draft survives minor 1-word trailing refinement")
        check(!SpeculativeEngine.draftsEquivalent("click submit", "click cancel"), "Speculative draft rejects genuinely different targets")

        // Tick prompt includes asr_hints when uncertainty is present
        let prompt = ContinuousLoopConfig.buildTickPrompt(
            tick: 1,
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "PRs",
            browserURL: nil,
            frame: nil,
            controlsEvidence: nil,
            userTextDelta: "merge the pool",
            executionFeedback: nil,
            pointerNorm: nil,
            asrUncertainty: "uncertain words: \"pool\" [alt: pull|poll]"
        )
        check(prompt.contains("asr_hints: uncertain words: \"pool\" [alt: pull|poll]"), "Tick prompt passes acoustic alternatives to deep brain")
    }

    // MARK: - 11. Live OS Semantic Action Graph (Zero-Hardcoding AXMenuBar + Apple NLEmbedding)
    static func testOSActionGraphSemanticResolution() {
        let browserMenus: [OSMenuAction] = [
            OSMenuAction(title: "New Tab", breadcrumb: "File › New Tab", shortcutChar: "T", shortcutModifiers: 0),
            OSMenuAction(title: "New Window", breadcrumb: "File › New Window", shortcutChar: "N", shortcutModifiers: 0),
            OSMenuAction(title: "New Incognito Window", breadcrumb: "File › New Incognito Window", shortcutChar: "N", shortcutModifiers: 1),
            OSMenuAction(title: "Reopen Closed Tab", breadcrumb: "History › Reopen Closed Tab", shortcutChar: "T", shortcutModifiers: 1),
            OSMenuAction(title: "Duplicate Tab", breadcrumb: "Tab › Duplicate Tab"),
            OSMenuAction(title: "Export as PDF…", breadcrumb: "File › Export as PDF…"),
            OSMenuAction(title: "Developer Tools", breadcrumb: "View › Developer › Developer Tools", shortcutChar: "I", shortcutModifiers: 2),
            OSMenuAction(title: "Clear Browsing Data…", breadcrumb: "Chrome › Clear Browsing Data…", requiresConfirmation: true),
            OSMenuAction(title: "Quit Google Chrome", breadcrumb: "Chrome › Quit Google Chrome", shortcutChar: "Q", shortcutModifiers: 0, requiresConfirmation: true),
            OSMenuAction(title: "Copy", breadcrumb: "Edit › Copy", shortcutChar: "C", shortcutModifiers: 0),
            OSMenuAction(title: "Undo", breadcrumb: "Edit › Undo", shortcutChar: "Z", shortcutModifiers: 0)
        ]

        let spotifyMenus: [OSMenuAction] = [
            OSMenuAction(title: "Search", breadcrumb: "Edit › Search", shortcutChar: "L", shortcutModifiers: 0),
            OSMenuAction(title: "Play", breadcrumb: "Playback › Play"),
            OSMenuAction(title: "Next", breadcrumb: "Playback › Next"),
            OSMenuAction(title: "Shuffle", breadcrumb: "Playback › Shuffle"),
            OSMenuAction(title: "Settings…", breadcrumb: "Spotify › Settings…", shortcutChar: ",", shortcutModifiers: 0)
        ]

        // Warm up lazy Apple NLEmbedding assets before timing warm lookup latency (avoids cold-VM flake in CI).
        _ = OSActionGraph.match(request: "Create a new tab", in: browserMenus)
        // Exact user bug: "Create a new tab" MUST hit File › New Tab in browser (<5 ms warm) and NEVER hit Spotify Search!
        let t0 = DispatchTime.now().uptimeNanoseconds
        let m1 = OSActionGraph.match(request: "Create a new tab", in: browserMenus)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        check(m1?.action.title == "New Tab", "Resolves 'Create a new tab' -> File › New Tab dynamically")
        check(elapsedMs < 150.0, "OSActionGraph warm lookup resolves fast (\(elapsedMs) ms)")

        let mSpotify = OSActionGraph.match(request: "Create a new tab", in: spotifyMenus)
        check(mSpotify == nil, "Anti-hallucination gate: 'Create a new tab' NEVER matches Spotify Search")

        // Additional natural phrasings across any macOS app with zero hardcoding
        check(OSActionGraph.match(request: "duplicate this tab", in: browserMenus)?.action.title == "Duplicate Tab", "Resolves 'duplicate this tab' -> Duplicate Tab")
        check(OSActionGraph.match(request: "export pdf", in: browserMenus)?.action.title == "Export as PDF…", "Resolves 'export pdf' -> Export as PDF…")
        check(OSActionGraph.match(request: "open developer tools", in: browserMenus)?.action.title == "Developer Tools", "Resolves 'open developer tools' -> Developer Tools")
        check(OSActionGraph.match(request: "open incognito window", in: browserMenus)?.action.title == "New Incognito Window", "Resolves 'open incognito window' -> New Incognito Window dynamically")
        let privMatch = OSActionGraph.match(request: "open private window", in: browserMenus)
        check(privMatch == nil || privMatch?.action.title == "New Incognito Window", "Never falsely matches 'open private window' onto plain 'New Window'")
        check(OSActionGraph.match(request: "reopen closed tab", in: browserMenus)?.action.title == "Reopen Closed Tab", "Resolves 'reopen closed tab'")
        check(OSActionGraph.match(request: "copy", in: browserMenus)?.action.title == "Copy", "Resolves exact 1-word menu item 'copy' -> Edit › Copy")
        check(OSActionGraph.match(request: "undo", in: browserMenus)?.action.title == "Undo", "Resolves exact 1-word menu item 'undo' -> Edit › Undo")
        check(OSActionGraph.match(request: "hello", in: browserMenus) == nil, "Rejects unrelated 1-word utterance cleanly")

        // Destructive menu items carry confirmation requirement
        let mClear = OSActionGraph.match(request: "clear browsing data", in: browserMenus)
        check(mClear?.action.title == "Clear Browsing Data…" && mClear?.action.requiresConfirmation == true, "Destructive menu action enforces confirmation")

        // Compound multi-step requests are skipped cleanly so multi-step planner runs all steps
        check(OSActionGraph.match(request: "create a new tab and search for cats", in: browserMenus) == nil, "Multi-step command skips single-action OSActionGraph")

        // Anti-hallucination control grounding guard blocks 3B model from clicking unrelated Spotify controls
        check(!OSActionGraph.isControlGrounded(request: "Create a new tab", controlLabel: "Search"), "Blocks ungrounded click on Spotify 'Search' for 'Create a new tab'")
        check(OSActionGraph.isControlGrounded(request: "click the new tab button", controlLabel: "New Tab"), "Allows genuinely grounded click on 'New Tab'")

        // Native macOS AXMenuItem shortcut decoding (cmd+shift+n from char "N" + mods 1)
        let incogSC = OSActionGraph.nativeShortcut(for: browserMenus[2])
        check(incogSC?.name == "cmd+shift+n", "Decodes AXMenuItemCmdChar + AXMenuItemCmdModifiers into native shortcut")
    }

    // MARK: - 12. Plan-Once, Ground-Locally Semantic Execution Engine
    static func testPlanOnceSemanticExecution() {
        // DSL parsing for all Plan-Once semantic primitives
        check(FastActionDSL.parseLine("click_label Pull requests") == .clickSemantic(label: "Pull requests"), "Parses click_label")
        check(FastActionDSL.parseLine("click_semantic \"New Issue\"") == .clickSemantic(label: "New Issue"), "Parses quoted click_semantic")
        check(FastActionDSL.parseLine("type_into Search repositories | blueski") == .typeIntoSemantic(field: "Search repositories", text: "blueski"), "Parses type_into field | text")
        check(FastActionDSL.parseLine("fill Email | dev@example.com") == .typeIntoSemantic(field: "Email", text: "dev@example.com"), "Parses fill alias")
        check(FastActionDSL.parseLine("menu Export as PDF") == .menuSemantic(query: "Export as PDF"), "Parses menu semantic command")
        check(FastActionDSL.parseLine("await_settle 1200") == .awaitSettle(timeoutMs: 1200), "Parses await_settle timeout")
        check(FastActionDSL.parseLine("wait_load") == .awaitSettle(timeoutMs: 1400), "Parses wait_load default timeout")
        check(FastActionDSL.parseLine("escalate needs code review") == .escalate(reason: "needs code review"), "Parses Motor Cortex escalation")

        // SemanticGrounder resolves across AX controls, OCR, and live AXMenuBar with strict anti-hallucination gate
        let win = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let dummyAX = AXUIElementCreateSystemWide()
        let ctrls = [
            Control(item: dummyAX, label: "Pull requests 3", frame: CGRect(x: 240, y: 80, width: 120, height: 32), windowBounds: win),
            Control(item: dummyAX, label: "Search or jump to…", frame: CGRect(x: 500, y: 24, width: 280, height: 32), windowBounds: win),
            Control(item: dummyAX, label: "Issues 1", frame: CGRect(x: 120, y: 80, width: 80, height: 32), windowBounds: win)
        ]
        let syntheticOcrSecret = "sk-" + "0000000000" + "aaaaaaaaaaaaaaa"
        let ocr = [
            ScreenText(text: "Deploy to Production", normX: 760, normY: 420, confidence: 0.94),
            ScreenText(text: syntheticOcrSecret, normX: 200, normY: 600, confidence: 0.99, redactedSecret: true)
        ]
        let menus = [
            OSMenuAction(title: "Export as PDF…", breadcrumb: "File › Export as PDF…")
        ]

        let hit1 = SemanticGrounder.resolve(query: "Pull requests", controls: ctrls, ocr: ocr, menuActions: menus)
        if case .control(let c, _) = hit1 {
            check(c.label == "Pull requests 3", "SemanticGrounder matches AX control even with dynamic counter suffix")
        } else {
            check(false, "Expected AX control match for 'Pull requests'")
        }

        let hit2 = SemanticGrounder.resolve(query: "Search", controls: ctrls, ocr: ocr, preferEditable: true)
        if case .control(let c, _) = hit2 {
            check(c.label.contains("Search"), "SemanticGrounder matches editable search control for type_into")
        } else {
            check(false, "Expected editable search control match")
        }

        let hit3 = SemanticGrounder.resolve(query: "Deploy to Production", controls: ctrls, ocr: ocr, menuActions: menus)
        if case .ocr(_, let pt, _) = hit3 {
            check(pt == NormalizedPoint(x: 760, y: 420)!, "SemanticGrounder falls back cleanly to Apple Vision OCR when AX lacks label")
        } else {
            check(false, "Expected OCR match for 'Deploy to Production'")
        }

        let hit4 = SemanticGrounder.resolve(query: "export pdf", controls: ctrls, ocr: ocr, menuActions: menus)
        if case .menu(let m, _) = hit4 {
            check(m.title == "Export as PDF…", "SemanticGrounder falls back cleanly to live AXMenuBar")
        } else {
            check(false, "Expected menu match for 'export pdf'")
        }

        // Security & anti-hallucination: never clicks redacted secrets or unrelated labels
        let badSecret = SemanticGrounder.resolve(query: syntheticOcrSecret, controls: ctrls, ocr: ocr, unleashed: false)
        check(badSecret == nil, "SemanticGrounder never clicks redacted secret OCR lines")
        let missing = SemanticGrounder.resolve(query: "Quantum Flux Capacitor", controls: ctrls, ocr: ocr, menuActions: menus)
        check(missing == nil, "SemanticGrounder returns nil cleanly when target is absent (triggers self-healing replan)")
    }

    // MARK: - 13. Dual-Cortex Brain Split (Fast Motor Hands + Deep Reasoning Brain)
    static func testDualCortexRouter() {
        check(DualCortexRouter.classify(request: "click the second video and maximize") == .motorGUI, "Classifies direct visual GUI task as motorGUI")
        check(DualCortexRouter.classify(request: "fill the search box with Swift docs") == .motorGUI, "Classifies form interaction as motorGUI")
        check(DualCortexRouter.classify(request: "summarize all my unread emails and draft replies") == .deepReasoning, "Classifies synthesis/drafting as deepReasoning")
        check(DualCortexRouter.classify(request: "review this pull request and explain the bug?") == .deepReasoning, "Classifies code review & questions as deepReasoning")

        let agyPrimary = ModelConfig(backend: .antigravity, model: "gemini-4-hydrogen-low")
        let fakeKeys: (Backend) -> String? = { b in b == .gemini ? "test-gemini-key" : nil }

        // Auto mode with saved Gemini key -> uses Gemini 2.5 Flash (0-think) for motorGUI, Antigravity for deepReasoning!
        let motorDecision = DualCortexRouter.route(request: "click the sign in button", primary: agyPrimary, mode: .auto, keyLookup: fakeKeys)
        check(motorDecision.usingMotorOverride && motorDecision.activeConfig.backend == .gemini && motorDecision.activeConfig.effectiveModel == "gemini-2.5-flash" && !motorDecision.activeConfig.geminiLive, "Dual-Cortex routes GUI click to 0-think Gemini Flash Motor Cortex")

        let deepDecision = DualCortexRouter.route(request: "summarize my latest github commits and write an X post", primary: agyPrimary, mode: .auto, keyLookup: fakeKeys)
        check(!deepDecision.usingMotorOverride && deepDecision.activeConfig.backend == .antigravity, "Dual-Cortex keeps deep reasoning on Antigravity")

        // Single Brain mode disables Motor Cortex override cleanly
        let offDecision = DualCortexRouter.route(request: "click the sign in button", primary: agyPrimary, mode: .off, keyLookup: fakeKeys)
        check(!offDecision.usingMotorOverride && offDecision.activeConfig.backend == .antigravity, "Single Brain mode respects user preference")

        // Local MLX / Ollama VLM mode works offline with zero cloud API keys
        let localDecision = DualCortexRouter.route(
            request: "click the play button",
            primary: agyPrimary,
            mode: .localVLM,
            keyLookup: { _ in nil },
            localPort: "11434",
            localModel: "qwen2.5vl:7b"
        )
        check(localDecision.usingMotorOverride && localDecision.activeConfig.backend == .local && localDecision.activeConfig.port == "11434" && localDecision.activeConfig.model == "qwen2.5vl:7b", "Local VLM Motor Cortex routes offline GUI clicks to localhost MLX/Ollama")

        // Without any API key in Auto mode -> gracefully stays on Antigravity (+ Plan-Once + OSActionGraph) with zero errors
        let noKeyDecision = DualCortexRouter.route(request: "click the sign in button", primary: agyPrimary, mode: .auto, keyLookup: { _ in nil })
        check(!noKeyDecision.usingMotorOverride && noKeyDecision.activeConfig.backend == .antigravity, "Auto mode falls back cleanly when no Motor API key is saved")
    }

    // MARK: - 14. Native macOS Spotlight App Index (MDQuery) & Tahoe Spotlight Driver (⌘1-⌘4)
    static func testSpotlightIndexAndDriver() {
        let syntheticApps: [SpotlightAppEntry] = [
            SpotlightAppEntry(displayName: "Google Chrome", fsName: "Google Chrome", path: "/Applications/Google Chrome.app", alternateNames: [], keywords: ["browser"]),
            SpotlightAppEntry(displayName: "Visual Studio Code", fsName: "Visual Studio Code", path: "/Applications/Visual Studio Code.app", alternateNames: [], keywords: ["editor"]),
            SpotlightAppEntry(displayName: "System Settings", fsName: "System Settings", path: "/System/Applications/System Settings.app", alternateNames: ["System Preferences"], keywords: ["preferences"]),
            SpotlightAppEntry(displayName: "TextEdit", fsName: "TextEdit", path: "/System/Applications/TextEdit.app", alternateNames: [], keywords: []),
            SpotlightAppEntry(displayName: "Activity Monitor", fsName: "Activity Monitor", path: "/System/Applications/Utilities/Activity Monitor.app", alternateNames: [], keywords: []),
            SpotlightAppEntry(displayName: "Safari", fsName: "Safari", path: "/Applications/Safari.app", alternateNames: [], keywords: [])
        ]

        // Zero hardcoded alias map — all resolved purely via dynamic Spotlight metadata + token/acronym rules
        check(SpotlightIndex.match(query: "Chrome", in: syntheticApps)?.displayName == "Google Chrome", "SpotlightIndex dynamically resolves 'Chrome' -> 'Google Chrome'")
        check(SpotlightIndex.match(query: "VS Code", in: syntheticApps)?.displayName == "Visual Studio Code", "SpotlightIndex dynamically resolves 'VS Code' -> 'Visual Studio Code'")
        check(SpotlightIndex.match(query: "vscode", in: syntheticApps)?.displayName == "Visual Studio Code", "SpotlightIndex dynamically resolves 'vscode' -> 'Visual Studio Code'")
        check(SpotlightIndex.match(query: "Settings", in: syntheticApps)?.displayName == "System Settings", "SpotlightIndex dynamically resolves 'Settings' -> 'System Settings'")
        check(SpotlightIndex.match(query: "System Preferences", in: syntheticApps)?.displayName == "System Settings", "SpotlightIndex resolves OS alternate name 'System Preferences'")
        check(SpotlightIndex.match(query: "Text Edit", in: syntheticApps)?.displayName == "TextEdit", "SpotlightIndex resolves compact spacing 'Text Edit' -> 'TextEdit'")
        check(SpotlightIndex.match(query: "Activity Monitor", in: syntheticApps)?.displayName == "Activity Monitor", "SpotlightIndex resolves Utilities app")
        check(SpotlightIndex.match(query: "NonexistentWidget", in: syntheticApps) == nil, "SpotlightIndex returns nil for nonexistent app")

        // Tahoe Spotlight scopes (⌘1..⌘4) + voice parser + FastActionDSL
        check(SpotlightScope.applications.modeShortcut == "cmd+1", "Spotlight Applications uses ⌘1")
        check(SpotlightScope.files.modeShortcut == "cmd+2", "Spotlight Files uses ⌘2")
        check(SpotlightScope.actions.modeShortcut == "cmd+3", "Spotlight Actions uses ⌘3")
        check(SpotlightScope.clipboard.modeShortcut == "cmd+4", "Spotlight Clipboard uses ⌘4")

        check(SpotlightDriver.parseVoiceCommand("open clipboard") == SpotlightDriver.ParsedVoiceCommand(scope: .clipboard, query: "", autoSubmit: false), "Parses open clipboard -> ⌘4")
        check(SpotlightDriver.parseVoiceCommand("spotlight files resume") == SpotlightDriver.ParsedVoiceCommand(scope: .files, query: "resume", autoSubmit: false), "Parses spotlight files -> ⌘2")
        check(SpotlightDriver.parseVoiceCommand("spotlight actions timer") == SpotlightDriver.ParsedVoiceCommand(scope: .actions, query: "timer", autoSubmit: false), "Parses spotlight actions -> ⌘3")
        check(SpotlightDriver.parseVoiceCommand("spotlight apps Spotify") == SpotlightDriver.ParsedVoiceCommand(scope: .applications, query: "Spotify", autoSubmit: true), "Parses spotlight apps -> ⌘1 with submit")

        check(FastActionDSL.parseLine("spotlight_apps Spotify") == .spotlight(scope: .applications, query: "Spotify", autoSubmit: true), "DSL parses spotlight_apps")
        check(FastActionDSL.parseLine("spotlight_files invoice") == .spotlight(scope: .files, query: "invoice", autoSubmit: false), "DSL parses spotlight_files")
        check(FastActionDSL.parseLine("spotlight_actions dark mode") == .spotlight(scope: .actions, query: "dark mode", autoSubmit: false), "DSL parses spotlight_actions")
        check(FastActionDSL.parseLine("spotlight_clipboard") == .spotlight(scope: .clipboard, query: "", autoSubmit: false), "DSL parses spotlight_clipboard")
    }

    // MARK: - 15. Event-Driven Reactive Autopilot & Real-Time Live HUD
    static func testReactiveAutopilotAndHUD() {
        check(ReactiveAutopilot.isContinuousTask("play chess against the bot"), "Detects ongoing game task as continuous")
        check(ReactiveAutopilot.isContinuousTask("keep playing until checkmate"), "Detects 'keep playing until...' as continuous")
        check(ReactiveAutopilot.isContinuousTask("watch and fix errors every time the build fails"), "Detects 'watch and ... every time' as continuous")
        check(!ReactiveAutopilot.isContinuousTask("play music"), "Does NOT confuse media playback 'play music' with continuous autopilot")
        check(!ReactiveAutopilot.isContinuousTask("play this video"), "Does NOT confuse 'play this video' with continuous autopilot")
        check(!ReactiveAutopilot.isContinuousTask("click submit"), "Does NOT mark 1-shot click as continuous")

        // Prevents halting after move #1 when the model reflexively emits bare `done` or a move note
        check(!ReactiveAutopilot.isTerminalCompletion(""), "Bare done does not prematurely terminate continuous game")
        check(!ReactiveAutopilot.isTerminalCompletion("Moved pawn to e4"), "Single-move note does not terminate continuous game")
        check(ReactiveAutopilot.isTerminalCompletion("game over — checkmate!"), "Explicit game over / checkmate terminates cleanly")
        check(ReactiveAutopilot.isTerminalCompletion("We won the match"), "Explicit win terminates cleanly")

        // Significant visual change gate (filters tiny blinking cursor/clock noise, catches board/UI changes)
        let tinyClockBlink = FrameChange(normX: 900, normY: 10, normW: 12, normH: 14, changedFraction: 0.0005)
        let pieceMoved = FrameChange(normX: 320, normY: 280, normW: 90, normH: 160, changedFraction: 0.012)
        check(!ReactiveAutopilot.isSignificantChange(tinyClockBlink), "Ignores tiny clock/caret blink")
        check(ReactiveAutopilot.isSignificantChange(pieceMoved), "Detects real board/UI visual change immediately")

        // DSL parsing for watch_change & aliases
        check(FastActionDSL.parseLine("watch_change") == .watchChange(timeoutMs: ReactiveAutopilot.defaultWatchTimeoutMs), "DSL parses default watch_change")
        check(FastActionDSL.parseLine("watch_change 15000") == .watchChange(timeoutMs: 15000), "DSL parses timed watch_change")
        check(FastActionDSL.parseLine("wait_opponent") == .watchChange(timeoutMs: ReactiveAutopilot.defaultWatchTimeoutMs), "DSL parses wait_opponent alias")
        check(FastActionDSL.parseLine("await_change 8000ms") == .watchChange(timeoutMs: 8000), "DSL parses await_change ms")
    }

    // MARK: - 16. Zero-Hardcoding Metacognitive Thinking Engine
    static func testAdaptiveThinkingPolicy() async {
        // 1) Zero hardcoded keyword bias: without neural model, adaptive starts speculatively in 0-THINK (.off)
        let baseline = ThinkingPolicy.initialBaseline(mode: .adaptive)
        check(baseline.level == .off && baseline.trigger == .speculativeFast, "Adaptive baseline starts speculatively in 0-THINK with zero keywords")

        let neverMode = await ThinkingPolicy.resolveInitial(request: "anything at all", mode: .never) { _ in .deep }
        check(neverMode.level == .off && neverMode.trigger == .userForcedFast, "Always 0-Think ignores neural gate and stays .off")

        let deepMode = await ThinkingPolicy.resolveInitial(request: "anything at all", mode: .deep) { _ in .off }
        check(deepMode.level == .deep && deepMode.trigger == .userForcedDeep, "Always Deep stays .deep")

        // 2) On-device neural complexity gate (mocked cleanly offline — zero hardcoded word rules!)
        let neuralDeep = await ThinkingPolicy.resolveInitial(request: "open-ended novel problem", mode: .adaptive) { _ in .deep }
        check(neuralDeep.level == .deep && neuralDeep.trigger == .neuralGate, "On-device neural gate unlocks DEEP cleanly")
        check(ThinkingPolicy.hudBadge(level: neuralDeep.level, trigger: neuralDeep.trigger) == "DEEP · NEURAL", "HUD badge distinguishes neural gate unlock")

        let neuralFast = await ThinkingPolicy.resolveInitial(request: "direct action", mode: .adaptive) { _ in .off }
        check(neuralFast.level == .off && neuralFast.trigger == .speculativeFast, "On-device neural gate keeps routine tasks in 0-THINK")

        // 3) Strict latency budget: slow neural gate times out fast and never stalls 0-THINK execution
        let t0 = ProcessInfo.processInfo.systemUptime
        let timedOut = await ThinkingPolicy.resolveInitial(request: "any request", mode: .adaptive, timeoutMs: 40) { _ in
            try? await Task.sleep(nanoseconds: 500_000_000)
            return .deep
        }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        check(timedOut.level == .off && elapsedMs < 420, "Neural gate timeout falls through fast to speculative 0-THINK without stalling (\(elapsedMs) ms)")

        // 4) Model self-escalation (`think_deep`) + automatic cooldown back to 0-THINK
        check(FastActionDSL.parseLine("think_deep non-trivial protocol state machine") == .thinkDeep(reason: "non-trivial protocol state machine"), "DSL parses think_deep self-escalation")
        check(FastActionDSL.parseLine("deep_think") == .thinkDeep(reason: ""), "DSL parses bare deep_think alias")

        var meta = MetacognitiveThinkingState(mode: .adaptive)
        check(meta.level == .off, "Metacognitive state begins in 0-THINK")
        check(meta.recordModelSelfEscalation(reason: "tricky state"), "Self-escalation flips .off -> .deep")
        check(meta.level == .deep && meta.trigger == .selfEscalated && meta.escalationCount == 1, "Tracks self-escalated DEEP state")
        check(ThinkingPolicy.hudBadge(level: meta.level, trigger: meta.trigger) == "DEEP · AUTO", "HUD badge shows DEEP · AUTO on self-escalation")
        meta.recordTickTelemetry(progressed: true, failed: false)
        check(meta.level == .deep, "Stays DEEP after 1 progress tick")
        meta.recordTickTelemetry(progressed: true, failed: false)
        check(meta.level == .off && meta.trigger == .speculativeFast, "Automatically cools back to 0-THINK after 2 clean progress ticks")

        // 5) Runtime friction escalation (zero keywords: 2 stalled ticks or LoopBreaker cycle wakes DEEP)
        var frictionMeta = MetacognitiveThinkingState(mode: .adaptive)
        frictionMeta.recordTickTelemetry(progressed: false, failed: false)
        check(frictionMeta.level == .off, "Single no-progress tick does not prematurely escalate")
        frictionMeta.recordTickTelemetry(progressed: false, failed: false)
        check(frictionMeta.level == .deep && frictionMeta.trigger == .frictionEscalated, "2 consecutive stalled ticks auto-escalate to DEEP")
        check(ThinkingPolicy.hudBadge(level: frictionMeta.level, trigger: frictionMeta.trigger) == "DEEP · RETRY", "HUD badge shows DEEP · RETRY on friction")

        var cycleMeta = MetacognitiveThinkingState(mode: .adaptive)
        check(cycleMeta.recordLoopFriction(detail: "cycle"), "LoopBreaker cycle wakes DEEP immediately")
        check(cycleMeta.level == .deep && cycleMeta.trigger == .frictionEscalated, "Loop friction sets .frictionEscalated")

        // Neural-gated deep goals stay deep across progress ticks (don't prematurely cool down mid-engineering)
        var neuralMeta = MetacognitiveThinkingState(mode: .adaptive, initial: neuralDeep)
        neuralMeta.recordTickTelemetry(progressed: true, failed: false)
        neuralMeta.recordTickTelemetry(progressed: true, failed: false)
        check(neuralMeta.level == .deep, "Neural-gated deep goals remain deep until completion")

        // Always 0-Think ignores all runtime escalations
        var forcedFastMeta = MetacognitiveThinkingState(mode: .never)
        check(!forcedFastMeta.recordModelSelfEscalation(reason: "hard"), "Always 0-Think blocks self-escalation")
        check(!forcedFastMeta.recordLoopFriction(detail: "cycle"), "Always 0-Think blocks loop escalation")
        forcedFastMeta.recordTickTelemetry(progressed: false, failed: true)
        forcedFastMeta.recordTickTelemetry(progressed: false, failed: true)
        check(forcedFastMeta.level == .off, "Always 0-Think stays .off under friction")

        // 6) Antigravity model slug & ACP mode/thought mapping
        check(ThinkingPolicy.antigravityModel(base: "gemini-4-hydrogen-low", level: .deep) == "gemini-4-hydrogen-high", "Antigravity swaps -low -> -high on deep")
        check(ThinkingPolicy.antigravityModel(base: "gemini-4-neon-high", level: .off) == "gemini-4-neon-low", "Antigravity swaps -high -> -low on 0-think")
        check(ThinkingPolicy.antigravityModel(base: "gemini-pro-orchestrator", level: .deep) == "gemini-pro-orchestrator", "Antigravity keeps bare model slug intact")
        check(ThinkingPolicy.agyACPMode(level: .off) == "default", "ACP skips slow plan mode on 0-think")
        check(ThinkingPolicy.agyACPMode(level: .deep) == "plan", "ACP enables plan mode on deep")
        check(ThinkingPolicy.codexEffort(fastestEffort: "minimal", level: .off) == "minimal", "Codex uses fastest advertised effort on 0-think")
        check(ThinkingPolicy.codexEffort(fastestEffort: "low", level: .deep) == "high", "Codex unlocks high effort on deep")

        // 7) CLI argument wiring across Antigravity, Claude Code & Codex
        let agyNone = HarnessRuntime.agyArguments(model: "gemini-pro-orchestrator", visionDir: "/tmp/v", thinkingLevel: .off)
        let agyDeep = HarnessRuntime.agyArguments(model: "gemini-pro-orchestrator", visionDir: "/tmp/v", thinkingLevel: .deep)
        check(agyNone.contains("--effort=none"), "agyArguments passes --effort=none for 0-think")
        check(agyDeep.contains("--effort=high"), "agyArguments passes --effort=high for deep")

        let claudeNone = HarnessRuntime.claudeArguments(model: "sonnet", thinkingLevel: .off)
        let claudeDeep = HarnessRuntime.claudeArguments(model: "sonnet", thinkingLevel: .deep)
        if let i1 = claudeNone.firstIndex(of: "--effort"), i1 + 1 < claudeNone.count {
            check(claudeNone[i1 + 1] == "low", "claudeArguments uses --effort low on 0-think")
        } else {
            check(false, "claudeArguments missing --effort on 0-think")
        }
        if let i2 = claudeDeep.firstIndex(of: "--effort"), i2 + 1 < claudeDeep.count {
            check(claudeDeep[i2 + 1] == "high", "claudeArguments uses --effort high on deep")
        } else {
            check(false, "claudeArguments missing --effort on deep")
        }

        let codexNone = HarnessRuntime.codexExecArguments(model: "gpt-6", schemaPath: "/tmp/s", outPath: "/tmp/o", imagePath: nil, thinkingLevel: .off)
        let codexDeep = HarnessRuntime.codexExecArguments(model: "gpt-6", schemaPath: "/tmp/s", outPath: "/tmp/o", imagePath: nil, thinkingLevel: .deep)
        check(codexNone.contains("model_reasoning_effort=\"low\""), "codexExecArguments uses low effort on 0-think")
        check(codexDeep.contains("model_reasoning_effort=\"high\""), "codexExecArguments uses high effort on deep")

        // 8) Direct API + Local Ollama/MLX JSON body verification (zero network calls)
        let sampleMsgs = [ModelConfig.LoopMessage(role: "user", text: "click Play")]
        func jsonBody(_ req: URLRequest) -> [String: Any] {
            guard let d = req.httpBody, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
            return obj
        }

        let gemCfg = ModelConfig(backend: .gemini, model: "gemini-2.5-flash", secret: "test-key")
        if let r0 = try? gemCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off),
           let r1 = try? gemCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .deep) {
            let tc0 = ((jsonBody(r0)["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingBudget"] as? Int
            let tc1 = ((jsonBody(r1)["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingBudget"] as? Int
            check(tc0 == 0, "Gemini 0-think sets thinkingBudget = 0")
            check((tc1 ?? 0) > 0, "Gemini deep sets positive thinkingBudget")
        } else {
            check(false, "Gemini payload construction failed")
        }

        let oaiCfg = ModelConfig(backend: .openAI, model: "gpt-5.4-mini", secret: "test-key")
        if let r0 = try? oaiCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off),
           let r1 = try? oaiCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .deep) {
            let e0 = (jsonBody(r0)["reasoning"] as? [String: Any])?["effort"] as? String
            let e1 = (jsonBody(r1)["reasoning"] as? [String: Any])?["effort"] as? String
            check(e0 == "none", "OpenAI 0-think sets reasoning.effort = none")
            check(e1 == "high", "OpenAI deep sets reasoning.effort = high")
        } else {
            check(false, "OpenAI payload construction failed")
        }

        let orCfg = ModelConfig(backend: .openRouter, model: "google/gemini-2.5-flash", secret: "test-key")
        if let r0 = try? orCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off),
           let r1 = try? orCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .deep) {
            let reason0 = jsonBody(r0)["reasoning"] as? [String: Any]
            let reason1 = jsonBody(r1)["reasoning"] as? [String: Any]
            check(reason0?["effort"] as? String == "none" && reason0?["exclude"] as? Bool == true, "OpenRouter 0-think excludes reasoning")
            check(reason1?["effort"] as? String == "high", "OpenRouter deep sets reasoning.effort = high")
        } else {
            check(false, "OpenRouter payload construction failed")
        }

        let locCfg = ModelConfig(backend: .local, model: "qwen3:8b", secret: "", port: "11434")
        if let r0 = try? locCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off),
           let r1 = try? locCfg.conversationPayload(system: "sys", messages: sampleMsgs, actions: ["click"], thinkingLevel: .deep) {
            check(jsonBody(r0)["think"] as? Bool == false, "Local Ollama/MLX 0-think sets think = false")
            check(jsonBody(r1)["think"] as? Bool == true, "Local Ollama/MLX deep sets think = true")
        } else {
            check(false, "Local payload construction failed")
        }

        // 9) Prompt directives advertise self-escalation when enabled
        check(ThinkingPolicy.promptDirective(level: .off, allowSelfEscalation: true).contains("think_deep"), "Self-escalation directive exposes think_deep")
        check(ThinkingPolicy.promptDirective(level: .deep, allowSelfEscalation: true).isEmpty, "Deep mode keeps full reasoning unrestricted")
    }

    // MARK: - 17. Mid-Flight Live Steering Engine
    static func testLiveSteering() async {
        check(LiveSteeringClassifier.classify("stop") == .abort, "LiveSteering routes stop -> abort")
        check(LiveSteeringClassifier.classify("pause") == .pause, "LiveSteering routes pause -> pause")
        check(LiveSteeringClassifier.classify("uh") == .ignore, "LiveSteering ignores ambient filler")
        check(LiveSteeringClassifier.classify("move the knight instead") == .steer("move the knight instead"), "LiveSteering captures direct mid-flight course correction")
        check(LiveSteeringClassifier.classify("actually pick dark mode") == .steer("pick dark mode"), "LiveSteering unwraps 'actually' revision cleanly")
        check(LiveSteeringClassifier.classify("what is on the right panel?") == .sideQuestion("what is on the right panel?"), "LiveSteering classifies read-only side question")

        let bus = LiveSteeringBus()
        let gen1 = UUID()
        let gen2 = UUID()

        _ = bus.enqueue(generation: gen1, kind: .steer, text: "use the second option")
        _ = bus.enqueue(generation: gen1, kind: .sideQuestion, text: "what is the total?")
        check(bus.hasPending(forGeneration: gen1), "LiveSteeringBus tracks pending directives for generation")
        check(!bus.hasPending(forGeneration: gen2), "LiveSteeringBus isolates generations")

        let drained = bus.drain(forGeneration: gen1)
        check(drained.count == 2 && drained[0].text == "use the second option" && drained[1].kind == .sideQuestion, "LiveSteeringBus drains in FIFO order")
        check(!bus.hasPending(forGeneration: gen1), "LiveSteeringBus empties after drain")

        let formatted = LiveSteeringBus.formatForPrompt(drained) ?? ""
        check(formatted.contains("LIVE USER STEERING") && formatted.contains("LIVE USER SIDE-QUESTION"), "LiveSteeringBus formats steering & side-question prompt block")

        // Async waiter wakes immediately when live steering arrives
        let wakeTask = Task { () -> SteeringDirective? in
            await bus.waitForNext(generation: gen2)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        _ = bus.enqueue(generation: gen2, kind: .steer, text: "castle kingside")
        let woken = await wakeTask.value
        check(woken?.text == "castle kingside", "LiveSteeringBus wakes sleeping watcher immediately on live steer")
        bus.clear()
    }

    // MARK: - 18. Zero-Hardcoding Parameterized Skill Compiler
    static func testParameterizedSkillCompiler() {
        let tmpPath = NSTemporaryDirectory() + "blueski-skills-test-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        let compiler = ParameterizedSkillCompiler(storagePath: tmpPath)

        // Single multi-word slot discovery via pure structural alignment
        let searchSteps = [
            CompiledSkillStep(kind: .clickLabel, target: "Search"),
            CompiledSkillStep(kind: .type, target: "rust async"),
            CompiledSkillStep(kind: .key, target: "enter")
        ]
        let compiled = compiler.learn(
            intent: "search for rust async",
            app: "Chrome",
            host: "docs.example.com",
            steps: searchSteps,
            verified: true
        )
        check(compiled != nil, "Compiles single-slot skill structurally")
        check(compiled?.patternTokens == ["search", "for", "{{slot_0}}"], "Lifts multi-word span into {{slot_0}}")

        let replay = compiler.match(intent: "please search for Swift Concurrency", app: "Chrome", host: "docs.example.com")
        check(replay != nil, "Matches new unseen input against compiled skill")
        check(replay?.bindings["{{slot_0}}"] == "Swift Concurrency", "Preserves original casing of bound slot value")
        check(replay?.instantiatedSteps[1] == CompiledSkillStep(kind: .type, target: "Swift Concurrency"), "Substitutes bound value into semantic step")

        // Multi-slot generalization (2 independent slots in one skill!)
        let msgSteps = [
            CompiledSkillStep(kind: .clickLabel, target: "Rahul"),
            CompiledSkillStep(kind: .typeInto, target: "Message", value: "meet at five"),
            CompiledSkillStep(kind: .key, target: "enter")
        ]
        let multi = compiler.learn(
            intent: "message Rahul saying meet at five",
            app: "Slack",
            host: "",
            steps: msgSteps,
            verified: true
        )
        check(multi?.slotCount == 2, "Compiles multi-slot skill cleanly")
        let multiMatch = compiler.match(intent: "message Priya saying sending the deck now", app: "Slack", host: "")
        check(multiMatch?.instantiatedSteps[0] == CompiledSkillStep(kind: .clickLabel, target: "Priya"), "Binds slot_0 to new target")
        check(multiMatch?.instantiatedSteps[1] == CompiledSkillStep(kind: .typeInto, target: "Message", value: "sending the deck now"), "Binds slot_1 to new multi-word payload")

        // Global starter skill (`open`) works from ANY frontmost app
        let openCompiled = compiler.learn(
            intent: "launch Calculator right now",
            app: "Finder",
            host: "",
            steps: [CompiledSkillStep(kind: .open, target: "Calculator")],
            verified: true
        )
        check(openCompiled?.app == "", "Skills starting with open/visit/spotlight compile as app-independent")
        let openFromOtherApp = compiler.match(intent: "launch Notes right now", app: "Safari", host: "example.com")
        check(openFromOtherApp?.instantiatedSteps.first == CompiledSkillStep(kind: .open, target: "Notes"), "App-independent skill matches from any app")

        // Safety & privacy gates
        let sensitive = compiler.learn(
            intent: "enter password mysecret12345",
            app: "Chrome",
            host: "bank.example.com",
            steps: [CompiledSkillStep(kind: .type, target: "mysecret12345")],
            verified: true
        )
        check(sensitive == nil, "Refuses compiling sensitive/secret intents")

        let riskyButton = compiler.learn(
            intent: "click Delete Account now",
            app: "Chrome",
            host: "app.example.com",
            steps: [CompiledSkillStep(kind: .clickLabel, target: "Delete Account")],
            verified: true
        )
        check(riskyButton == nil, "Refuses compiling risky button labels")

        // Blocks replay if newly substituted slot tries to inject a risky label
        let unsafeReplay = compiler.match(intent: "message Delete Account saying bye", app: "Slack", host: "")
        check(unsafeReplay == nil, "Blocks skill replay when bound slot injects risky label")

        // Self-healing failure eviction after 2 consecutive failures
        if let cid = compiled?.id {
            compiler.recordFailure(id: cid)
            check(compiler.match(intent: "search for test", app: "Chrome", host: "docs.example.com", recordHit: false) != nil, "Keeps skill after 1 transient failure")
            compiler.recordFailure(id: cid)
            check(compiler.match(intent: "search for test", app: "Chrome", host: "docs.example.com", recordHit: false) == nil, "Auto-evicts brittle skill after 2 consecutive failures")
        }
    }

    // MARK: - 19. RAM-Only 30s Episodic Visual Ring Buffer
    static func testEpisodicRingBuffer() {
        func syntheticCGImage(gray: UInt8) -> CGImage {
            var px = [UInt8](repeating: gray, count: 16 * 16)
            let cs = CGColorSpaceCreateDeviceGray()
            let ctx = CGContext(data: &px, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16, space: cs, bitmapInfo: 0)!
            return ctx.makeImage()!
        }

        let ring = EpisodicRingBuffer(
            maxFrames: 6,
            retentionSeconds: 30.0,
            minSpacingSeconds: 0.2,
            exclusionCheck: { $0 == "com.example.excluded-vault" }
        )
        let gridSize = FrameGate.cols * FrameGate.rows
        let baselineGrid = [UInt8](repeating: 40, count: gridSize)
        let flashGrid = [UInt8](repeating: 200, count: gridSize)
        let settledGrid = [UInt8](repeating: 42, count: gridSize)
        let imgBase = syntheticCGImage(gray: 40)
        let imgFlash = syntheticCGImage(gray: 200)
        let imgSettled = syntheticCGImage(gray: 42)
        let delta = FrameChange(normX: 200, normY: 100, normW: 400, normH: 120, changedFraction: 0.25)

        // Excluded privacy bundle is never buffered
        let blocked = ring.ingest(sequence: 1, pid: 42, bundleID: "com.example.excluded-vault", windowID: 7, change: delta, image: imgBase, grid: baselineGrid, now: 100.0)
        check(!blocked && ring.count == 0, "EpisodicRingBuffer rejects excluded privacy apps")

        // Ingest A -> B (transient flash) -> C (returned to baseline)
        check(ring.ingest(sequence: 1, pid: 42, bundleID: "com.apple.Terminal", windowID: 7, change: delta, image: imgBase, grid: baselineGrid, now: 100.0), "Ingests frame A")
        check(ring.ingest(sequence: 2, pid: 42, bundleID: "com.apple.Terminal", windowID: 7, change: delta, image: imgFlash, grid: flashGrid, now: 103.0), "Ingests transient flash frame B")
        check(ring.ingest(sequence: 3, pid: 42, bundleID: "com.apple.Terminal", windowID: 7, change: delta, image: imgSettled, grid: settledGrid, now: 106.0), "Ingests settled frame C")

        // Pure pixel pulse detection identifies transient frame B (seq 2) with zero keywords
        let transient = ring.mostRecentTransient(pid: 42, now: 107.0)
        check(transient?.sequence == 2, "Pure pixel pulse detector recalls fleeting transient frame B")

        // Relative time lookup retrieves closest keyframe
        let around4s = ring.frame(secondsAgo: 4.0, pid: 42, now: 107.0)
        check(around4s?.sequence == 2, "frame(secondsAgo: 4) resolves exact closest keyframe")

        // Lazy local OCR search finds text across past keyframes
        let ocrHit = ring.searchOCR(query: "ECONNREFUSED", pid: 42, now: 107.0) { img in
            img === imgFlash ? [ScreenText(text: "Error: ECONNREFUSED 127.0.0.1", normX: 300, normY: 140)] : []
        }
        check(ocrHit?.frame.sequence == 2 && (ocrHit?.matchedText.contains("ECONNREFUSED") ?? false), "EpisodicRingBuffer OCR search finds vanished text")

        // 30s TTL eviction drops frames older than retention window
        check(ring.ingest(sequence: 4, pid: 42, bundleID: "com.apple.Terminal", windowID: 7, change: delta, image: imgSettled, grid: settledGrid, now: 145.0), "Ingests newer frame after 30s")
        check(ring.count == 1, "Evicts keyframes older than 30s automatically")

        // Privacy pause immediately wipes RAM and blocks ingestion
        ring.setPrivacyPaused(true)
        check(ring.count == 0, "Privacy pause wipes all episodic frames from RAM immediately")
        check(!ring.ingest(sequence: 5, pid: 42, bundleID: "com.apple.Terminal", windowID: 7, change: delta, image: imgBase, grid: baselineGrid, now: 146.0), "Privacy pause blocks subsequent ingestion")

        // DSL parsing for recall_frame & recall_transient
        check(FastActionDSL.parseLine("recall_frame 5") == .recallFrame(secondsAgo: 5.0), "DSL parses recall_frame <seconds>")
        check(FastActionDSL.parseLine("recall_transient") == .recallFrame(secondsAgo: nil), "DSL parses recall_transient")
    }

    // MARK: - 20. Time-Travel Multi-Step Checkpoint & Undo Engine
    static func testTimeTravelUndo() {
        check(TimeTravelUndoManager.parseCountedUndo("undo the last 3 steps") == 3, "Parses 'undo the last 3 steps' -> 3")
        check(TimeTravelUndoManager.parseCountedUndo("rewind two actions") == 2, "Parses 'rewind two actions' -> 2")
        check(TimeTravelUndoManager.parseCountedUndo("rollback last step") == 1, "Parses 'rollback last step' -> 1")
        check(TimeTravelUndoManager.parseCountedUndo("click submit") == nil, "Ignores non-undo commands")

        let undoMgr = TimeTravelUndoManager()
        _ = undoMgr.beginTask(priorBundleID: "com.apple.finder", priorAppName: "Finder")

        // Real temporary file snapshots (fileModified + fileCreated)
        let modPath = NSTemporaryDirectory() + "blueski-tt-mod-\(UUID().uuidString).txt"
        let newPath = NSTemporaryDirectory() + "blueski-tt-new-\(UUID().uuidString).txt"
        defer {
            try? FileManager.default.removeItem(atPath: modPath)
            try? FileManager.default.removeItem(atPath: newPath)
        }
        try? Data("original-bytes".utf8).write(to: URL(fileURLWithPath: modPath))

        undoMgr.snapshotFileBeforeWrite(path: modPath, actionSignature: "write_text notes.txt", appBundleID: "com.apple.TextEdit")
        undoMgr.snapshotFileBeforeWrite(path: newPath, actionSignature: "write_text draft.txt", appBundleID: "com.apple.TextEdit")
        undoMgr.record(actionSignature: "key cmd+w", appBundleID: "com.google.Chrome", kind: .closedTab(bundleID: "com.google.Chrome"))
        undoMgr.record(actionSignature: "clipboard_write", appBundleID: "com.google.Chrome", kind: .clipboardReplaced(previousString: "old clip"))
        undoMgr.record(actionSignature: "type wrong text", appBundleID: "com.google.Chrome", kind: .typedText(charCount: 10, bundleID: "com.google.Chrome"))

        // Partial counted rewind pops ONLY the last 2 mutating steps in exact reverse order
        let partial = undoMgr.takeRewindPlan(steps: 2)
        check(partial.instructions.count == 2, "Counted rewind pops exact requested step count")
        check(partial.instructions[0] == .sendUndo(bundleID: "com.google.Chrome"), "Rewinds most recent typed text first via cmd+z")
        check(partial.instructions[1] == .restoreClipboard("old clip"), "Restores prior clipboard string second")

        // Negative memory teaches the model not to immediately repeat undone actions
        let avoided = undoMgr.avoidedPromptNote(forBundleID: "com.google.Chrome") ?? ""
        check(avoided.contains("type wrong text") && avoided.contains("clipboard_write"), "Negative memory records undone actions for active app")

        // Rewinding remaining checkpoints yields reopenTab + trashFile + restoreFile (byte-for-byte!) + activateApp
        let rest = undoMgr.takeRewindPlan(steps: nil)
        check(rest.instructions.contains(.reopenTab(bundleID: "com.google.Chrome")), "Rewinds closed tab via cmd+shift+t")
        check(rest.instructions.contains(.trashFile(path: newPath)), "Rewinds newly created file safely to Trash")
        check(rest.instructions.contains(.restoreFile(path: modPath, data: Data("original-bytes".utf8))), "Restores modified file byte-for-byte")
        check(rest.instructions.contains(.activateApp(bundleID: "com.apple.finder")), "Restores original frontmost app")

        undoMgr.clearAvoidedMemory()
        check(undoMgr.avoidedPromptNote(forBundleID: "com.google.Chrome") == nil, "Negative memory clears cleanly")
    }

    // MARK: - 21. Precision Spatial Vision, Auto-Contrast Grid, Anchor Ledger & Multi-Point Path
    static func testSpatialPrecisionVisionAndPath() {
        // Multi-point path spec parsing + FastActionDSL
        let pathSpec = SpatialAnchorLedger.parsePathSpec("400,520->500,380->600,520|shift")
        check(pathSpec?.points.count == 3, "Parses 3-point continuous path")
        check(pathSpec?.points[0] == NormalizedPoint(x: 400, y: 520) && pathSpec?.points[1] == NormalizedPoint(x: 500, y: 380) && pathSpec?.points[2] == NormalizedPoint(x: 600, y: 520), "Preserves exact vertex coordinates in path")
        check(pathSpec?.modifiers == ["shift"], "Parses path modifiers cleanly")
        check(SpatialAnchorLedger.parsePathSpec("400,520") == nil, "Rejects 1-point path")
        check(FastActionDSL.parseLine("path 400,520->500,380->600,520") == .command(Decision(action: "path", argument: "400,520->500,380->600,520")), "DSL parses path command")

        // Continuous dragPath event generation
        if let evs = try? Events.dragPath(points: [CGPoint(x: 100, y: 200), CGPoint(x: 200, y: 100), CGPoint(x: 300, y: 200)], stepsPerSegment: 4) {
            check(evs.first?.type == .leftMouseDown && evs.first?.location == CGPoint(x: 100, y: 200), "dragPath starts with leftMouseDown at vertex 0")
            check(evs.last?.type == .leftMouseUp && evs.last?.location == CGPoint(x: 300, y: 200), "dragPath ends with leftMouseUp at final vertex")
            check(evs.filter { $0.type == .leftMouseDragged }.count >= 6, "dragPath interpolates smoothly across all segments without lifting pen")
        } else {
            check(false, "Events.dragPath failed")
        }

        // SpatialAnchorLedger derives exact corners & midpoints and auto-resets on window change
        let ledger = SpatialAnchorLedger()
        ledger.recordDrag(from: NormalizedPoint(x: 400, y: 520)!, to: NormalizedPoint(x: 600, y: 695)!, windowID: 101, url: "https://canvas.example")
        let block = ledger.promptBlock() ?? ""
        check(block.contains("TL(400,520)") && block.contains("TR(600,520)") && block.contains("topMid(500,520)") && block.contains("botMid(500,695)"), "SpatialAnchorLedger exposes exact corners & midpoints for subsequent alignment")
        let pins = ledger.visualPins()
        check(pins.contains(where: { $0.point == NormalizedPoint(x: 400, y: 520) }), "Visual pins include exact top-left vertex")
        ledger.bindContext(windowID: 202, url: "https://other.example")
        check(ledger.count == 0, "SpatialAnchorLedger resets automatically on window/URL change")

        // Auto-contrast adaptive grid renders visibly on PURE WHITE canvas (no invisible faint cyan!)
        func solidCanvas(gray: CGFloat, w: Int = 600, h: Int = 400) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(red: gray, green: gray, blue: gray, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage()!
        }

        let whiteCanvas = solidCanvas(gray: 1.0)
        let darkCanvas = solidCanvas(gray: 0.08)
        check(SpatialAnchorLedger.estimateMeanLuminance(whiteCanvas) > 0.9, "Detects pure light canvas luminance")
        check(SpatialAnchorLedger.estimateMeanLuminance(darkCanvas) < 0.15, "Detects dark canvas luminance")

        let annotatedWhite = WindowReader.annotate(
            whiteCanvas,
            marks: [],
            showGrid: true,
            pointerNorm: NormalizedPoint(x: 500, y: 500),
            anchorPins: [SpatialVertexPin(point: NormalizedPoint(x: 400, y: 520)!, tag: "400,520")]
        )
        // Sample the major 400 vertical line (x = 240, y = 200) on white canvas — must be clearly darkened for high contrast!
        var rgba = [UInt8](repeating: 255, count: 600 * 400 * 4)
        let readCtx = CGContext(data: &rgba, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 600 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        readCtx.draw(annotatedWhite, in: CGRect(x: 0, y: 0, width: 600, height: 400))
        let lineOff = (200 * 600 + 240) * 4
        let lineLuma = (Int(rgba[lineOff]) + Int(rgba[lineOff + 1]) + Int(rgba[lineOff + 2])) / 3
        check(lineLuma < 200, "Adaptive grid renders high-contrast dark lines on pure white canvas (luma=\(lineLuma))")
    }

    // MARK: - 22. Zero-Output-Latency Action Streaming, Token Caps & Early Cutoff
    static func testOutputBudgetAndEarlyCutoff() {
        // Silent action vs question/writing classification
        check(OutputBudget.wantsSilentAction(request: "draw a house on the canvas"), "Drawing is a silent action")
        check(OutputBudget.wantsSilentAction(request: "create a new tab"), "Tab creation is a silent action")
        check(!OutputBudget.wantsSilentAction(request: "what is on my screen?"), "Questions preserve full answers")
        check(!OutputBudget.wantsSilentAction(request: "summarize this article"), "Summaries preserve full answers")
        check(!OutputBudget.wantsSilentAction(request: "open it", pausedQuestionMode: true), "Paused question mode preserves full answers")

        // Tight wire output token caps on 0-think actions, unrestricted on questions & deep reasoning
        check(OutputBudget.maxOutputTokens(silentAction: true, thinkingLevel: .off, lineDSL: true) == 160, "Caps fast line-DSL action turns at 160 tokens")
        check(OutputBudget.maxOutputTokens(silentAction: true, thinkingLevel: .off, lineDSL: false) == 240, "Caps fast JSON action turns at 240 tokens")
        check(OutputBudget.maxOutputTokens(silentAction: true, thinkingLevel: .deep, lineDSL: true) == nil, "Deep reasoning remains unrestricted")
        check(OutputBudget.maxOutputTokens(silentAction: false, thinkingLevel: .off, lineDSL: true) == nil, "Questions remain unrestricted")

        // Sub-line instant `done` cutoff halts closing summaries on Token 1 without waiting for newline
        var ext = StreamingLineActionExtractor(earlyCutDone: true)
        let first = ext.feed("click_label Play\n")
        check(first == [.clickSemantic(label: "Play")], "Emits action line cleanly before done")
        let cut = ext.feed("done ")
        check(cut == [.done("")] && ext.cutDoneEarly, "Sub-line cutoff fires immediately when 'done ' begins")
        let ignoredTail = ext.feed("I have clicked the Play button for you and started the video!\n")
        check(ignoredTail.isEmpty, "Drops all trailing summary tokens after early done cut")

        // Non-silent question mode preserves the full `done <answer>` text until newline
        var qExt = StreamingLineActionExtractor(earlyCutDone: false)
        check(qExt.feed("done The total ").isEmpty, "Question mode does not cut before full answer arrives")
        check(qExt.feed("is 42.\n") == [.done("The total is 42.")], "Question mode delivers full answer verbatim")

        // Codex runaway closing-essay cutoff
        let essay = "I have successfully drawn a house on the canvas including a rectangular body, a triangular roof, and a centered door."
        check(OutputBudget.shouldCutClosingChatter(replyText: essay, rounds: 3, inFlightTools: 0, silentAction: true), "Cuts runaway closing essay after completed actions")
        check(!OutputBudget.shouldCutClosingChatter(replyText: "Short note.", rounds: 3, inFlightTools: 0, silentAction: true), "Never cuts short transition text")
        check(!OutputBudget.shouldCutClosingChatter(replyText: essay + " Should I add windows?", rounds: 3, inFlightTools: 0, silentAction: true), "Never cuts user questions")
        check(!OutputBudget.shouldCutClosingChatter(replyText: "I could not click the button because permission was denied and the window was occluded by another panel.", rounds: 3, inFlightTools: 0, silentAction: true), "Never cuts failure/blocker reports")
        check(!OutputBudget.shouldCutClosingChatter(replyText: essay, rounds: 3, inFlightTools: 1, silentAction: true), "Never cuts while a tool is in flight")
        check(!OutputBudget.shouldCutClosingChatter(replyText: essay, rounds: 0, inFlightTools: 0, silentAction: true), "Never cuts before any action executed")

        // JSON schema removes pre-action `note` narration bloat & wires maxOutputTokens
        let schema = ModelConfig.batchSchema(actions: ["click", "drag"])
        let reqFields = schema["required"] as? [String] ?? []
        check(reqFields == ["steps"], "batchSchema emits steps immediately without pre-action note bloat")

        let sampleMsgs = [ModelConfig.LoopMessage(role: "user", text: "click Play")]
        func jsonBody(_ req: URLRequest) -> [String: Any] {
            guard let d = req.httpBody, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
            return obj
        }
        if let gemReq = try? ModelConfig(backend: .gemini, model: "gemini-2.5-flash", secret: "k").conversationPayload(system: "s", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off, maxOutputTokens: 160) {
            let maxT = (jsonBody(gemReq)["generationConfig"] as? [String: Any])?["maxOutputTokens"] as? Int
            check(maxT == 160, "Gemini wires maxOutputTokens = 160")
        } else { check(false, "Gemini maxOutputTokens build failed") }

        if let oaiReq = try? ModelConfig(backend: .openAI, model: "gpt-5.4-mini", secret: "k").conversationPayload(system: "s", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off, maxOutputTokens: 160) {
            check(jsonBody(oaiReq)["max_output_tokens"] as? Int == 160, "OpenAI Responses wires max_output_tokens = 160")
        } else { check(false, "OpenAI max_output_tokens build failed") }

        if let wsData = try? OpenAIResponsesSocket.buildRequestFrame(model: "gpt-5.4-mini", instructions: "s", promptText: "p", imageBase64JPEG: nil, previousResponseID: nil, promptCacheKey: nil, reasoningEffort: "none", maxOutputTokens: 160),
           let wsObj = try? JSONSerialization.jsonObject(with: wsData) as? [String: Any] {
            check(wsObj["max_output_tokens"] as? Int == 160, "OpenAI WebSocket frame wires max_output_tokens = 160")
        } else { check(false, "OpenAI WebSocket max_output_tokens failed") }

        if let locReq = try? ModelConfig(backend: .local, model: "qwen3:8b", secret: "", port: "11434").conversationPayload(system: "s", messages: sampleMsgs, actions: ["click"], thinkingLevel: .off, maxOutputTokens: 160) {
            check(jsonBody(locReq)["max_tokens"] as? Int == 160, "Local/OpenRouter wires max_tokens = 160")
        } else { check(false, "Local max_tokens build failed") }
    }

    static func testAntigravityEngineUpgrades() {
        // 1. Default fast Antigravity model is gemini-helium-low
        check(CLILocator.defaultModel(for: .antigravity) == "gemini-helium-low", "Antigravity defaults to gemini-helium-low")
        check(CLILocator.presetModels(for: .antigravity).first == "gemini-helium-low", "Antigravity presets list gemini-helium-low first")

        // 2. Native ACP _meta.antigravity.systemPrompt.append injection
        let withAppend = HarnessRuntime.agyACPSessionNewParams(cwd: "/tmp/empty", systemPrompt: "KERNEL", supportsSystemPromptAppend: true)
        let appendText = (((withAppend["_meta"] as? [String: Any])?["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any])?["append"] as? String
        check(appendText == "KERNEL", "session/new injects _meta.antigravity.systemPrompt.append when supported")
        let withoutAppend = HarnessRuntime.agyACPSessionNewParams(cwd: "/tmp/empty", systemPrompt: "KERNEL", supportsSystemPromptAppend: false)
        check(withoutAppend["_meta"] == nil, "session/new omits _meta when server does not advertise systemPrompt.append")

        // 3. Permission request prefers explicit reject_once optionId, falls back to cancelled
        let permWithReject = HarnessRuntime.agyACPPermissionResponse(id: 77, params: [
            "options": [
                ["kind": "allow_once", "optionId": "allow-1"],
                ["kind": "reject_once", "optionId": "reject-1"]
            ]
        ])
        let selOutcome = (permWithReject["result"] as? [String: Any])?["outcome"] as? [String: Any]
        check(selOutcome?["outcome"] as? String == "selected" && selOutcome?["optionId"] as? String == "reject-1", "Permission response selects reject_once optionId cleanly")
        let permFallback = HarnessRuntime.agyACPPermissionResponse(id: 78, params: nil)
        let fbOutcome = (permFallback["result"] as? [String: Any])?["outcome"] as? [String: Any]
        check(fbOutcome?["outcome"] as? String == "cancelled", "Permission response falls back to cancelled when no options provided")

        // 4. Live agent_thought_chunk parsing
        let thoughtEv = HarnessRuntime.parseACPStreamEvent([
            "method": "session/update",
            "params": [
                "sessionId": "sid-1",
                "update": ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Checking tabs"]]
            ]
        ], requestID: 1, expectedSessionID: "sid-1")
        check(thoughtEv.thoughtDelta == "Checking tabs" && thoughtEv.delta == nil, "ACP stream parses agent_thought_chunk separately from message chunks")

        // 5. Rich Control compact formatting with overlay layer, role, value, focus, state
        let dummyAX = AXUIElementCreateSystemWide()
        let win = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let richCtrl = Control(
            item: dummyAX,
            label: "Email",
            frame: CGRect(x: 400, y: 280, width: 200, height: 40),
            windowBounds: win,
            inWebArea: true,
            shortRole: "edit",
            valuePreview: "user@example.com",
            stateTags: ["focused"],
            overlayLayer: "Dialog"
        )
        let line = richCtrl.compactLine(index: 2)
        check(line.contains("[2] [Dialog] edit \"Email\" val=\"user@example.com\" focused @(500,300)"), "Control.compactLine formats rich overlay/role/value/state metadata")

        // 6. Browser tab match scoring (zero hardcoding)
        check(BrowserContext.scoreTabMatch(title: "GitHub - gvbytes/BlueSki", query: "GitHub - gvbytes/BlueSki") == 100, "Exact tab match scores 100")
        check(BrowserContext.scoreTabMatch(title: "GitHub - gvbytes/BlueSki", query: "github") >= 80, "Prefix tab match ranks high")
        check(BrowserContext.scoreTabMatch(title: "GitHub - gvbytes/BlueSki", query: "blueski") >= 70, "Substring tab match ranks well")
        check(BrowserContext.scoreTabMatch(title: "YouTube — Music", query: "calendar") == 0, "Unrelated tab scores 0")

        // 7. DOM-first vision gate + adaptive frame resolution
        check(!ContinuousLoopConfig.shouldAttachImage(
            backend: .antigravity, controlCount: 18, isContinuous: false, isReadOnlyQuestion: false,
            needsDetail: false, isLocateQuery: false, explicitScreenshotRequested: false,
            hasRetryCrosshair: false, hadFailureOrStall: false
        ), "DOM-first gate skips image upload on rich-AX Antigravity turn")
        check(ContinuousLoopConfig.shouldAttachImage(
            backend: .antigravity, controlCount: 3, isContinuous: false, isReadOnlyQuestion: false,
            needsDetail: false, isLocateQuery: false, explicitScreenshotRequested: false,
            hasRetryCrosshair: false, hadFailureOrStall: false
        ), "DOM-first gate attaches image on sparse/canvas UI (<6 controls)")
        check(ContinuousLoopConfig.shouldAttachImage(
            backend: .antigravity, controlCount: 25, isContinuous: false, isReadOnlyQuestion: false,
            needsDetail: false, isLocateQuery: false, explicitScreenshotRequested: true,
            hasRetryCrosshair: false, hadFailureOrStall: false
        ), "DOM-first gate attaches image immediately on explicit screenshot action")
        check(ContinuousLoopConfig.adaptiveFrameMaxEdge(backend: .antigravity, isContinuous: false, needsDetail: false) == 768, "Antigravity normal visual turns use compact 768px maxEdge")
        check(ContinuousLoopConfig.adaptiveFrameMaxEdge(backend: .antigravity, isContinuous: false, needsDetail: true) == 1280, "Detailed text/read turns retain full 1280px maxEdge")

        // 8. Native JSON steps-first extractor + new actions (paste, switch_tab, wait_for, screenshot, zero-arg done)
        var jsonExt = StreamingStepExtractor(allowedActions: FastActionDSL.allLoopActions, maxSteps: 8)
        let s1 = (try? jsonExt.feed("{\"steps\":[{\"action\":\"switch_tab\",\"argument\":\"GitHub\"},")) ?? []
        check(s1 == [Decision(action: "switch_tab", argument: "GitHub")], "StreamingStepExtractor yields switch_tab immediately mid-stream")
        let s2 = (try? jsonExt.feed("{\"action\":\"paste\",\"argument\":\"Line 1\\nLine 2\"},{\"action\":\"wait_for\",\"argument\":\"Submit | 2500\"},{\"action\":\"screenshot\",\"argument\":\"\"},{\"action\":\"done\",\"argument\":\"\"}]}")) ?? []
        check(s2.count == 4, "StreamingStepExtractor parses paste, wait_for, zero-arg screenshot, and zero-arg done")
        check(FastActionDSL.fromJSONStep(action: "switch_tab", argument: "GitHub") == .switchTab(query: "GitHub"), "fromJSONStep maps switch_tab")
        check(FastActionDSL.fromJSONStep(action: "paste", argument: "Line 1\nLine 2") == .paste(text: "Line 1\nLine 2"), "fromJSONStep preserves multiline verbatim paste")
        check(FastActionDSL.fromJSONStep(action: "wait_for", argument: "Submit | 2500") == .waitFor(label: "Submit", timeoutMs: 2500), "fromJSONStep maps wait_for with custom timeout")
        check(FastActionDSL.fromJSONStep(action: "screenshot", argument: "") == .requestScreenshot, "fromJSONStep maps zero-arg screenshot")
        check(FastActionDSL.fromJSONStep(action: "done", argument: "") == .done(""), "fromJSONStep maps zero-arg done")

        var doneOnlyExt = StreamingStepExtractor(allowedActions: FastActionDSL.allLoopActions, maxSteps: 8)
        _ = try? doneOnlyExt.feed("{\"done\":\"All set\"}")
        let doneFallback = (try? doneOnlyExt.finishFallback(actions: FastActionDSL.allLoopActions)) ?? []
        check(doneFallback == [Decision(action: "done", argument: "All set")], "StreamingStepExtractor handles top-level {\"done\":\"...\"} fallback")

        // 9. Compact Antigravity kernel stays lean for fast prompt ingestion
        let kernel = AntigravityFastKernel.systemPrompt(unleashed: false)
        check(kernel.count < 2600 && kernel.contains("\"steps\"") && kernel.contains("switch_tab") && kernel.contains("paste"), "AntigravityFastKernel is compact and documents native JSON actions")
    }

    static func testRound2VoiceSafetyStabilityAndDetour() async {
        // 1. SafetyProfile (Balanced default vs Strict vs Unleashed)
        let prevOverride = SafetyProfile.processOverride
        defer { SafetyProfile.processOverride = prevOverride }
        SafetyProfile.processOverride = .balanced
        check(SafetyProfile.selected() == .balanced, "SafetyProfile override resolves Balanced")
        check(SafetyGuard.evaluate(shortcut: Shortcut.parse("cmd+w")!, unleashed: false) == .allow, "Balanced allows Cmd+W without nag modal")
        check(SafetyGuard.evaluate(shortcut: Shortcut.parse("cmd+s")!, unleashed: false) == .allow, "Balanced allows Cmd+S without nag modal")
        check(SafetyGuard.evaluate(shortcut: Shortcut.parse("cmd+k")!, unleashed: false) == .allow, "Balanced allows Cmd+K without nag modal")
        check(SemanticSafetyGate.tier1Probe(action: "open", argument: "Terminal", unleashed: false) == .clean, "Balanced allows opening Terminal without nag modal")
        if case .deny = SafetyGuard.evaluate(shortcut: Shortcut.parse("cmd+q")!, unleashed: false) {
            passed += 1
        } else {
            check(false, "Balanced still blocks Cmd+Q")
        }
        if case .deny = SafetyGuard.evaluate(isSecureField: true, unleashed: false) {
            passed += 1
        } else {
            check(false, "Balanced still denies secure password fields")
        }
        if case .confirm = SafetyGuard.evaluate(label: "Delete account", unleashed: false) {
            passed += 1
        } else {
            check(false, "Balanced still confirms Delete account")
        }

        SafetyProfile.processOverride = .strict
        if case .flagged = SemanticSafetyGate.tier1Probe(action: "open", argument: "Terminal", unleashed: false) {
            passed += 1
        } else {
            check(false, "Strict still flags opening Terminal")
        }

        // 2. Downloadable Voice/STT platforms catalog & install specs
        check(STTEngineKind.allCases == [.apple, .whisper, .parakeet, .moonshine], "Exposes all 4 on-device voice platforms")
        check(!STTEngineKind.apple.isLocalServer && STTEngineKind.whisper.isLocalServer && STTEngineKind.parakeet.isLocalServer && STTEngineKind.moonshine.isLocalServer, "Distinguishes Apple Speech from local server STT platforms")
        check(LocalSTTConfig.models(for: .whisper).count >= 3, "Whisper offers Base EN, Small Multi, and Large v3 Turbo")
        check(LocalSTTConfig.models(for: .parakeet).contains(where: { $0.id == LocalSTTConfig.defaultParakeetModel }), "Parakeet TDT 0.6B v2 present in model catalog")
        check(LocalSTTConfig.models(for: .moonshine).count >= 2, "Moonshine offers Base and Tiny ONNX models")

        let wSpec = LocalSTTInstaller.installSpec(for: .whisper, modelID: LocalSTTConfig.defaultWhisperMLXModel)
        check(wSpec.packages == ["mlx-whisper"] && wSpec.warmupPython.contains("mlx_whisper"), "Whisper install spec installs mlx-whisper and warms selected model")
        let pSpec = LocalSTTInstaller.installSpec(for: .parakeet, modelID: LocalSTTConfig.defaultParakeetModel)
        check(pSpec.packages == ["parakeet-mlx"] && pSpec.warmupPython.contains("parakeet_mlx"), "Parakeet install spec installs parakeet-mlx")
        let mSpec = LocalSTTInstaller.installSpec(for: .moonshine, modelID: LocalSTTConfig.defaultMoonshineModel)
        check(mSpec.packages.contains("useful-moonshine-onnx") && mSpec.warmupPython.contains("moonshine_onnx"), "Moonshine install spec installs useful-moonshine-onnx")

        // 3. Long-session stability: 1-turn stuck-model escalation + ACP rollover handoff
        check(ThinkingPolicy.escalationModel(for: .antigravity, currentModel: "gemini-helium-low") != nil, "Antigravity fast model resolves a stronger same-provider escalation model")
        check(ThinkingPolicy.escalationModel(for: .openAI, currentModel: "gpt-5.4-mini") == "gpt-4.1", "OpenAI mini model escalates to gpt-4.1")
        check(ThinkingPolicy.escalationModel(for: .gemini, currentModel: "gemini-2.5-flash") == "gemini-2.5-pro", "Gemini flash escalates to gemini-2.5-pro")
        check(ThinkingPolicy.escalationModel(for: .claudeCode, currentModel: "haiku") == "sonnet", "Claude Haiku escalates to Sonnet")
        check(ThinkingPolicy.escalationModel(for: .claudeCode, currentModel: "opus") == nil, "Top-tier Claude Opus does not needlessly escalate")

        var esc = ModelEscalationTracker(maxEscalationsPerGoal: 2)
        check(!esc.recordStuck(escalationModel: "gemini-4-neon-medium"), "1st stuck turn does not escalate yet")
        check(esc.selectTurnModel(baseModel: "gemini-helium-low", escalationModel: "gemini-4-neon-medium") == ("gemini-helium-low", false), "Stays on fast base model after 1 stuck tick")
        check(esc.recordStuck(escalationModel: "gemini-4-neon-medium"), "2nd consecutive stuck turn arms 1-turn recovery escalation")
        check(esc.selectTurnModel(baseModel: "gemini-helium-low", escalationModel: "gemini-4-neon-medium") == ("gemini-4-neon-medium", true), "Consumes escalation for exactly 1 recovery turn")
        check(esc.selectTurnModel(baseModel: "gemini-helium-low", escalationModel: "gemini-4-neon-medium") == ("gemini-helium-low", false), "Drops immediately back to fast default model on next turn")
        esc.recordProgress()
        check(esc.consecutiveStuck == 0 && !esc.escalateNextTurn, "Progress resets stuck streak cleanly")

        let handoff = await ContinuousMemoryCompactor.buildSessionHandoffSummary(
            originalTask: "Fill out the conference form in Safari",
            priorHandoff: "Opened registration page",
            recentActions: ["Typed name", "Selected ticket tier"],
            totalRounds: 7,
            maxChars: 1_200
        )
        check(handoff.contains("[SESSION MEMORY HANDOFF") && handoff.contains("Fill out the conference form") && handoff.contains("Selected ticket tier") && handoff.count <= 1_200, "Builds compact bounded ACP rollover memory handoff")
        check(HarnessRuntime.acpPrecompactTriggerTurn == 7, "ACP pre-compaction triggers at turn 7 of 10")

        // 4. Task Detour / Auto-Resume Stack
        check(LiveSteeringClassifier.classify("wait, first open Notes") == .detour("open Notes"), "Classifies 'wait, first ...' as explicit detour")
        check(LiveSteeringClassifier.classify("hold on, first check Slack") == .detour("check Slack"), "Classifies 'hold on, first ...' as explicit detour")
        check(TaskAgendaStack.isDiscardPausedCommand("discard paused task"), "Recognizes spoken discard paused task command")

        var agenda = TaskAgendaStack()
        let riskyPush = agenda.push(PausedTaskItem(request: "delete account now", history: [], appBundleID: "com.apple.Safari", appName: "Safari", host: "example.com", actionsCompleted: 1, pausedAt: 100))
        check(!riskyPush && agenda.isEmpty, "TaskAgendaStack refuses to stash destructive goals")

        check(agenda.push(PausedTaskItem(request: "write email 1", history: ["opened Mail"], appBundleID: "com.apple.mail", appName: "Mail", host: "", actionsCompleted: 2, pausedAt: 100)), "Pushes task 1")
        check(agenda.push(PausedTaskItem(request: "write email 2", history: [], appBundleID: "com.apple.mail", appName: "Mail", host: "", actionsCompleted: 1, pausedAt: 110)), "Pushes task 2")
        check(agenda.push(PausedTaskItem(request: "write email 3", history: [], appBundleID: "com.apple.mail", appName: "Mail", host: "", actionsCompleted: 3, pausedAt: 120)), "Pushes task 3 and evicts oldest beyond maxDepth=2")
        check(agenda.count == 2, "Enforces maxDepth = 2")
        let popped = agenda.popFresh(now: 150)
        check(popped?.request == "write email 3", "Pops most recent fresh task first (LIFO)")
        let expired = agenda.popFresh(now: 250)
        check(expired == nil && agenda.isEmpty, "Auto-drops tasks older than 90s TTL")
    }
}
