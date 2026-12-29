import CoreGraphics
import Foundation

/// Parsed unit emitted line-by-line during ultra-fast streaming command execution.
enum FastStreamItem: Equatable {
    case command(Decision)
    case holdEdge(control: TimelineControl, down: Bool, point: NormalizedPoint?)
    case timedKey(control: TimelineControl, durationMs: Int, repeatCount: Int, intervalMs: Int)
    case releaseAll
    case clickSemantic(label: String)
    case typeIntoSemantic(field: String, text: String)
    case menuSemantic(query: String)
    case spotlight(scope: SpotlightScope, query: String, autoSubmit: Bool)
    case paste(text: String)
    case switchTab(query: String)
    case waitFor(label: String, timeoutMs: Int)
    case requestScreenshot
    case awaitSettle(timeoutMs: Int)
    case watchChange(timeoutMs: Int)
    case recallFrame(secondsAgo: Double?)
    case thinkDeep(reason: String)
    case escalate(reason: String)
    case inspect(InspectRegion)
    case sleepMs(Int)
    case confirm(String)
    case say(String)
    case done(String)
    case noop
}

/// Compact line-oriented action protocol, prompt, and incremental streaming parser.
/// Enables models with reasoning disabled to stream 1 short command per line (`move X,Y`, `click`,
/// `type ...`, `hold space 300`, `keydown shift`, `keyup shift`, `release`, `scroll down 300`,
/// `sleep 120`, `confirm ...`, `ink ...`, `done`) for immediate dispatch.
enum FastActionDSL {
    static let allLoopActions: [String] = [
        "move", "click", "click_xy", "click_pointer",
        "double_click_xy", "double_click_pointer",
        "right_click_xy", "right_click_pointer",
        "drag", "path", "type", "paste", "key", "hold", "keydown", "keyup", "mousedown", "mouseup", "release", "scroll",
        "open", "visit", "search", "switch_tab", "wait", "wait_for", "screenshot", "inspect",
        "click_label", "type_into", "menu", "spotlight", "await_settle", "watch_change", "recall_frame", "think_deep", "escalate",
        "annotate_box", "annotate_circle", "annotate_line", "annotate_label",
        "done", "answer"
    ]

    /// Actions permitted to carry an empty `argument` string in compact JSON step payloads.
    static let zeroArgActions: Set<String> = [
        "click", "click_pointer", "double", "double_click_pointer", "right", "right_click_pointer",
        "release", "await_settle", "watch_change", "screenshot", "done", "noop"
    ]

    /// Translate one streamed JSON step (`{"action":...,"argument":...}`) into a `FastStreamItem`
    /// while preserving verbatim multi-line text for `type` and `paste`.
    static func fromJSONStep(action rawAction: String, argument rawArg: String, allowedActions: Set<String> = Set(allLoopActions)) -> FastStreamItem? {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedArg = rawArg.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case "type", "text":
            guard allowedActions.contains("type"), !rawArg.isEmpty, rawArg.count <= 4000 else { return nil }
            return .command(Decision(action: "type", argument: rawArg))
        case "paste", "clipboard_paste":
            guard allowedActions.contains("paste") || allowedActions.contains("type"), !rawArg.isEmpty, rawArg.count <= 8000 else { return nil }
            return .paste(text: rawArg)
        case "switch_tab", "tab":
            guard allowedActions.contains("switch_tab") || allowedActions.contains("click"), !trimmedArg.isEmpty, trimmedArg.count <= 140 else { return nil }
            return .switchTab(query: trimmedArg)
        case "wait_for":
            guard allowedActions.contains("wait_for") || allowedActions.contains("wait") else { return nil }
            let (label, ms) = parseWaitForArg(trimmedArg)
            guard !label.isEmpty else { return nil }
            return .waitFor(label: label, timeoutMs: ms)
        case "screenshot", "look":
            guard allowedActions.contains("screenshot") || allowedActions.contains("inspect") else { return nil }
            return .requestScreenshot
        case "done", "answer", "finish", "clarify":
            return .done(trimmedArg)
        case "click_xy":
            guard allowedActions.contains("click_xy") || allowedActions.contains("click"),
                  let pt = NormalizedPoint.parse(trimmedArg) else { return nil }
            return .command(Decision(action: "click_xy", argument: pt.formatted))
        case "double_click_xy":
            guard allowedActions.contains("double_click_xy") || allowedActions.contains("click"),
                  let pt = NormalizedPoint.parse(trimmedArg) else { return nil }
            return .command(Decision(action: "double_click_xy", argument: pt.formatted))
        case "right_click_xy":
            guard allowedActions.contains("right_click_xy") || allowedActions.contains("click"),
                  let pt = NormalizedPoint.parse(trimmedArg) else { return nil }
            return .command(Decision(action: "right_click_xy", argument: pt.formatted))
        case "type_into", "fill":
            guard allowedActions.contains("type_into") || allowedActions.contains("type") else { return nil }
            let parts = rawArg.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return .typeIntoSemantic(field: parts[0], text: parts[1])
        case "annotate_box", "annotate_circle", "annotate_line", "annotate_label":
            guard allowedActions.contains(action), !trimmedArg.isEmpty else { return nil }
            return .command(Decision(action: action, argument: trimmedArg))
        default:
            let line = trimmedArg.isEmpty ? action : "\(action) \(trimmedArg)"
            return parseLine(line, allowedActions: allowedActions)
        }
    }

    static func parseWaitForArg(_ raw: String) -> (label: String, timeoutMs: Int) {
        let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        let label = unquoteTextArg(parts[0]) ?? parts[0]
        var timeoutMs = 3000
        if parts.count == 2 {
            let cleanMs = parts[1].lowercased().replacingOccurrences(of: "ms", with: "").trimmingCharacters(in: .whitespaces)
            if let v = Int(cleanMs) {
                timeoutMs = max(300, min(10_000, v))
            }
        }
        return (String(label.prefix(120)), timeoutMs)
    }

    static let systemPrompt: String = """
    You are Blueski, a low-latency macOS desktop control loop.
    You receive live changed window frames (0..1000 window coordinates, 0,0 top-left, with 0..1000 coordinate grid lines & cyan [ID] control badges when annotated) plus incremental user speech/text chunks and Numbered controls.
    Respond ONLY with ultra-short command lines (one command per line, NO markdown fences, NO explanations unless using `say` or `done`):
    - `move X,Y` (or `move +DX,-DY`) — move pointer smoothly in normalized window coordinates (0..1000)
    - `click` — left click at current pointer; or `click X,Y`; or `click <ID>`
    - `double X,Y` (or `double`) — double-click
    - `right X,Y` (or `right`) — right-click
    - `drag X1,Y1->X2,Y2` (optional `|shift`, `|alt`, `|cmd`)
    - `path X1,Y1->X2,Y2->X3,Y3` (optional `|shift`, `|alt`, `|cmd`) — draw a smooth continuous multi-vertex stroke without lifting the mouse; reuse exact coordinates from `spatial_anchors:` & magenta vertex pins to connect shapes seamlessly!
    - `type <single line text>` (or `text <single line text>`) — type verbatim text
    - `key <chord>` — e.g. `key enter`, `key cmd+f`, `key tab`, `key escape`, `key down`
    - `hold <key> <ms> [repeat=<n>] [interval=<ms>]` — timed key hold/repeat (e.g. `hold space 250`, `hold down 40 repeat=5`)
    - `keydown <key>` / `keyup <key>` / `mousedown [left|right|middle] [X,Y]` / `mouseup [left|right|middle]` / `release` — explicit holds and atomic release
    - `scroll up` / `scroll down` / `scroll down 350`
    - `open <AppName>` / `visit <https://...>` / `search <query>`
    - `spotlight <query>` / `spotlight_apps <app>` / `spotlight_files <file>` / `spotlight_actions <action>` / `spotlight_clipboard` — native macOS Spotlight (`⌘ Space` + `⌘1`..`⌘4`) to launch any app, System Settings pane, file, macOS Action, or Clipboard history
    - `click_label <button/link text>` — locally finds & clicks a semantic UI label via live AX/OCR (<30 ms, survives page loads!)
    - `type_into <field label> | <text>` — locally focuses `<field label>` and types `<text>` in one OS-speed step
    - `menu <command>` — dynamically triggers a live macOS menu bar item (e.g. `menu New Tab`, `menu Export as PDF`)
    - `await_settle [ms]` — locally waits for navigation/animation to finish painting before running the next semantic step
    - `watch_change [ms]` — for ongoing/turn-based tasks (games, live monitors), wait locally at $0 cost until the screen/opponent visibly changes, then resume immediately with the exact `changed_region`
    - `recall_frame [seconds]` / `recall_transient` — pull a past changed keyframe from the RAM-only 30s episodic ring buffer to inspect something that flashed or disappeared seconds earlier
    - `think_deep <reason>` — metacognitive escape hatch: when running in 0-Think speed mode, emit this alone on line 1 ONLY if the current step genuinely needs deep multi-step reasoning to solve accurately (BlueSki immediately unlocks Deep Thinking for this turn)
    - `inspect X,Y,W,H` — zoom into an HD crop of normalized region X,Y,W,H when text/icons are small
    - `sleep <ms>` — brief settle pause in ms (e.g. `sleep 120`)
    - `confirm <question>` — ask the user before any irreversible, payment, delete, or message-send action
    - `ink box x,y,w,h|label` / `ink circle x,y,r|label` / `ink label x,y|text`
    - `say <short status>` — ONLY for long multi-step tasks; NEVER emit `say` on simple actions
    - `done` — emit BARE `done` (zero text!) when an action command is finished; ONLY write `done <concise answer>` when the user asked a question (`what`, `why`, `how`, `summarize`, `read`, `?`)
    - `noop` — emit alone when monitoring partial speech/waiting for the screen with nothing to act on yet
    PLAN-ONCE SPEED: For multi-step workflows (even across an `open` or `visit`!), emit the full safe semantic chain in ONE pass using `open`/`visit` + `await_settle` + `click_label`/`type_into`/`menu` + `done` — BlueSki executes every semantic step locally at OS speed without another thinking round-trip, and auto-recovers only if a target isn't visible. Never batch past a popup confirmation or irreversible action. Never waste output tokens writing completion summaries for action commands.
    SPEECH-SLIP RESILIENCE: Voice input may contain stutters, mid-sentence self-corrections, or Apple Speech homophones. If `asr_hints:` lists low-confidence alternatives, infer the intended on-screen target from visible controls/context instead of failing or asking unnecessary clarifying questions.
    Act as soon as an intent is unambiguous. Feedback reports numbered steps (`#1`, `#2`) with timing relative to frame capture (`ms before/after capture`). Completed means OS input dispatch only—verify visible UI updates on a later frame and never repeat incomplete typed prefixes. Never narrate before commands.
    """

    static func parseLine(_ raw: String, allowedActions: Set<String> = Set(allLoopActions)) -> FastStreamItem? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return .noop }
        if line.hasPrefix("```") { return .noop }
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        if line.isEmpty { return .noop }
        let low = line.lowercased()
        if ["noop", "idle", "nothing", "wait_frame", ".", "..."].contains(low) {
            return .noop
        }

        // Split verb + rest at first whitespace
        let verb: String
        let argRaw: String
        if let spaceIdx = line.firstIndex(where: { $0.isWhitespace }) {
            verb = String(line[..<spaceIdx]).lowercased()
            argRaw = String(line[spaceIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            verb = low
            argRaw = ""
        }

        switch verb {
        case "move", "mv", "hover":
            guard allowedActions.contains("move") || allowedActions.contains("point") else { return nil }
            if let rel = RelativeMove.parse(argRaw) {
                return .command(Decision(action: "move", argument: "\(rel.dx >= 0 ? "+" : "")\(rel.dx),\(rel.dy >= 0 ? "+" : "")\(rel.dy)"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "move", argument: pt.formatted))

        case "inspect":
            guard allowedActions.contains("inspect"), let region = InspectRegion.parse(argRaw) else { return nil }
            return .inspect(region)

        case "click", "clk":
            if argRaw.isEmpty {
                guard allowedActions.contains("click_pointer") || allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click_pointer", argument: "here"))
            }
            if let id = Int(argRaw), id > 0 {
                guard allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click", argument: String(id)))
            }
            if let pt = NormalizedPoint.parse(argRaw) {
                guard allowedActions.contains("click_xy") || allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click_xy", argument: pt.formatted))
            }
            return nil

        case "double", "double_click", "double_click_xy", "dblclick":
            if argRaw.isEmpty {
                guard allowedActions.contains("double_click_pointer") || allowedActions.contains("double_click_xy") else { return nil }
                return .command(Decision(action: "double_click_pointer", argument: "here"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "double_click_xy", argument: pt.formatted))

        case "right", "right_click", "right_click_xy", "rclick":
            if argRaw.isEmpty {
                guard allowedActions.contains("right_click_pointer") || allowedActions.contains("right_click_xy") else { return nil }
                return .command(Decision(action: "right_click_pointer", argument: "here"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "right_click_xy", argument: pt.formatted))

        case "drag":
            guard allowedActions.contains("drag"), Command.parseDragSpec(argRaw) != nil else { return nil }
            return .command(Decision(action: "drag", argument: argRaw))

        case "path", "polyline", "stroke":
            guard allowedActions.contains("path") || allowedActions.contains("drag"),
                  SpatialAnchorLedger.parsePathSpec(argRaw) != nil else { return nil }
            return .command(Decision(action: "path", argument: argRaw))

        case "type", "text":
            guard allowedActions.contains("type"), let clean = unquoteTextArg(argRaw),
                  !clean.isEmpty, clean.count <= 1200 else { return nil }
            return .command(Decision(action: "type", argument: clean))

        case "paste", "clipboard_paste":
            guard allowedActions.contains("paste") || allowedActions.contains("type"),
                  let clean = unquoteTextArg(argRaw), !clean.isEmpty, clean.count <= 8000 else { return nil }
            return .paste(text: clean)

        case "switch_tab", "tab":
            guard allowedActions.contains("switch_tab") || allowedActions.contains("click") else { return nil }
            let clean = unquoteTextArg(argRaw) ?? argRaw
            guard !clean.isEmpty, clean.count <= 140 else { return nil }
            return .switchTab(query: clean)

        case "wait_for":
            guard allowedActions.contains("wait_for") || allowedActions.contains("wait") else { return nil }
            let (label, ms) = parseWaitForArg(argRaw)
            guard !label.isEmpty else { return nil }
            return .waitFor(label: label, timeoutMs: ms)

        case "screenshot", "look":
            guard allowedActions.contains("screenshot") || allowedActions.contains("inspect") else { return nil }
            return .requestScreenshot

        case "key", "press", "shortcut":
            guard allowedActions.contains("key") else { return nil }
            let keyParts = argRaw.split(whereSeparator: \.isWhitespace).map(String.init)
            if keyParts.count >= 2, let dur = Int(keyParts[1]), (1...30_000).contains(dur),
               let ctrl = TimelineControl.parseKey(keyParts[0]) {
                let (rep, iv) = parseRepeatInterval(Array(keyParts.dropFirst(2)))
                return .timedKey(control: ctrl, durationMs: dur, repeatCount: rep, intervalMs: iv)
            }
            guard let chord = Shortcut.parse(argRaw) else { return nil }
            return .command(Decision(action: "key", argument: chord.name))

        case "hold":
            guard allowedActions.contains("hold") || allowedActions.contains("key") else { return nil }
            let parts = argRaw.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2,
                  let ctrl = TimelineControl.parseKey(parts[0]),
                  let dur = Int(parts[1].replacingOccurrences(of: "ms", with: "")),
                  (1...30_000).contains(dur) else { return nil }
            let (rep, iv) = parseRepeatInterval(Array(parts.dropFirst(2)))
            return .timedKey(control: ctrl, durationMs: dur, repeatCount: rep, intervalMs: iv)

        case "keydown":
            guard allowedActions.contains("keydown") || allowedActions.contains("key"),
                  let ctrl = TimelineControl.parseKey(argRaw) else { return nil }
            return .holdEdge(control: ctrl, down: true, point: nil)

        case "keyup":
            guard allowedActions.contains("keyup") || allowedActions.contains("key"),
                  let ctrl = TimelineControl.parseKey(argRaw) else { return nil }
            return .holdEdge(control: ctrl, down: false, point: nil)

        case "mousedown":
            guard allowedActions.contains("mousedown") || allowedActions.contains("click") else { return nil }
            let (btn, pt) = parseMouseEdgeArgs(argRaw)
            guard let btn else { return nil }
            return .holdEdge(control: btn, down: true, point: pt)

        case "mouseup":
            guard allowedActions.contains("mouseup") || allowedActions.contains("click") else { return nil }
            let (btn, pt) = parseMouseEdgeArgs(argRaw)
            guard let btn else { return nil }
            return .holdEdge(control: btn, down: false, point: pt)

        case "release", "release_all":
            guard allowedActions.contains("release") || allowedActions.contains("key") else { return nil }
            return .releaseAll

        case "scroll":
            guard allowedActions.contains("scroll") else { return nil }
            let clean = parseScrollArg(argRaw)
            guard let clean else { return nil }
            return .command(Decision(action: "scroll", argument: clean))

        case "open":
            guard allowedActions.contains("open"), !argRaw.isEmpty, argRaw.count <= 80,
                  !argRaw.contains("/"), !argRaw.contains(":") else { return nil }
            return .command(Decision(action: "open", argument: argRaw))

        case "visit":
            guard allowedActions.contains("visit"), let url = Visit.validateHTTPS(argRaw) else { return nil }
            return .command(Decision(action: "visit", argument: url.absoluteString))

        case "search":
            guard allowedActions.contains("search"), !argRaw.isEmpty, argRaw.count <= 250 else { return nil }
            return .command(Decision(action: "search", argument: argRaw))

        case "click_label", "click_text", "click_semantic", "press_label":
            guard allowedActions.contains("click_label") || allowedActions.contains("click") else { return nil }
            let clean = unquoteTextArg(argRaw) ?? argRaw
            guard !clean.isEmpty, clean.count <= 120 else { return nil }
            return .clickSemantic(label: clean)

        case "type_into", "fill":
            guard allowedActions.contains("type_into") || allowedActions.contains("type") else { return nil }
            let parts = argRaw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2 else { return nil }
            let field = unquoteTextArg(parts[0]) ?? parts[0]
            let text = unquoteTextArg(parts[1]) ?? parts[1]
            guard !field.isEmpty, field.count <= 120, !text.isEmpty, text.count <= 1200 else { return nil }
            return .typeIntoSemantic(field: field, text: text)

        case "menu", "menu_semantic":
            guard allowedActions.contains("menu") || allowedActions.contains("key") else { return nil }
            let clean = unquoteTextArg(argRaw) ?? argRaw
            guard !clean.isEmpty, clean.count <= 120 else { return nil }
            return .menuSemantic(query: clean)

        case "spotlight", "spotlight_apps", "spotlight_files", "spotlight_actions", "spotlight_clipboard":
            guard allowedActions.contains("spotlight") || allowedActions.contains("open") else { return nil }
            let clean = unquoteTextArg(argRaw) ?? argRaw
            switch verb {
            case "spotlight_clipboard":
                return .spotlight(scope: .clipboard, query: "", autoSubmit: false)
            case "spotlight_apps":
                guard !clean.isEmpty, clean.count <= 120 else { return nil }
                return .spotlight(scope: .applications, query: clean, autoSubmit: true)
            case "spotlight_files":
                guard !clean.isEmpty, clean.count <= 120 else { return nil }
                return .spotlight(scope: .files, query: clean, autoSubmit: false)
            case "spotlight_actions":
                guard !clean.isEmpty, clean.count <= 120 else { return nil }
                return .spotlight(scope: .actions, query: clean, autoSubmit: false)
            default:
                return .spotlight(scope: .all, query: String(clean.prefix(120)), autoSubmit: !clean.isEmpty)
            }

        case "await_settle", "wait_load", "await_load", "settle":
            if argRaw.isEmpty { return .awaitSettle(timeoutMs: 1400) }
            let clean = argRaw.lowercased().replacingOccurrences(of: "ms", with: "").trimmingCharacters(in: .whitespaces)
            if let ms = Int(clean) {
                return .awaitSettle(timeoutMs: max(200, min(3500, ms)))
            }
            return .awaitSettle(timeoutMs: 1400)

        case "watch_change", "await_change", "wait_change", "wait_opponent", "watch_next":
            if argRaw.isEmpty { return .watchChange(timeoutMs: ReactiveAutopilot.defaultWatchTimeoutMs) }
            let clean = argRaw.lowercased().replacingOccurrences(of: "ms", with: "").trimmingCharacters(in: .whitespaces)
            if let ms = Int(clean) {
                return .watchChange(timeoutMs: max(1000, min(60_000, ms)))
            }
            return .watchChange(timeoutMs: ReactiveAutopilot.defaultWatchTimeoutMs)

        case "recall_frame", "recall_past":
            guard allowedActions.contains("recall_frame") || allowedActions.contains("inspect") else { return nil }
            let clean = argRaw.lowercased().replacingOccurrences(of: "s", with: "").trimmingCharacters(in: .whitespaces)
            if let secs = Double(clean), secs >= 0 {
                return .recallFrame(secondsAgo: min(30.0, secs))
            }
            return .recallFrame(secondsAgo: 5.0)

        case "recall_transient", "recall_flash":
            guard allowedActions.contains("recall_frame") || allowedActions.contains("inspect") else { return nil }
            return .recallFrame(secondsAgo: nil)

        case "think_deep", "deep_think", "need_thinking":
            guard allowedActions.contains("think_deep") || allowedActions.contains("escalate") else { return nil }
            return .thinkDeep(reason: unquoteTextArg(argRaw) ?? argRaw)

        case "escalate":
            guard allowedActions.contains("escalate") else { return nil }
            return .escalate(reason: unquoteTextArg(argRaw) ?? argRaw)

        case "sleep", "wait":
            if argRaw.isEmpty { return .sleepMs(200) }
            let trimmed = argRaw.lowercased().replacingOccurrences(of: "@", with: "")
            if trimmed.hasSuffix("ms"), let ms = Int(trimmed.dropLast(2).trimmingCharacters(in: .whitespaces)) {
                return .sleepMs(max(20, min(3000, ms)))
            }
            if trimmed.hasSuffix("s"), let secs = Double(trimmed.dropLast(1).trimmingCharacters(in: .whitespaces)) {
                return .sleepMs(max(20, min(3000, Int((secs * 1000.0).rounded()))))
            }
            if let num = Int(trimmed) {
                // Distinguish Unix timestamps (>= 1_000_000_000), small second counts (1..3 for wait), or ms
                if num >= 1_000_000_000 {
                    return .noop
                }
                if verb == "wait" && (1...3).contains(num) {
                    return .sleepMs(num * 1000)
                }
                return .sleepMs(max(20, min(3000, num)))
            }
            return nil

        case "confirm":
            guard !argRaw.isEmpty else { return nil }
            return .confirm(argRaw)

        case "ink", "point", "annotate_box", "annotate_circle", "annotate_line", "annotate_label":
            return parseInkCommand(verb: verb, argRaw: argRaw, allowedActions: allowedActions)

        case "say", "reply", "status":
            guard !argRaw.isEmpty else { return .noop }
            return .say(unquoteTextArg(argRaw) ?? argRaw)

        case "done", "answer", "finish", "clarify":
            return .done(unquoteTextArg(argRaw) ?? argRaw)

        default:
            return nil
        }
    }

    private static func parseRepeatInterval(_ extras: [String]) -> (Int, Int) {
        var rep = 1
        var iv = 0
        for tok in extras {
            let low = tok.lowercased()
            if low.hasPrefix("repeat="), let v = Int(low.dropFirst(7)) {
                rep = max(1, min(ActionTimeline.maxRepeat, v))
            } else if low.hasPrefix("interval="), let v = Int(low.dropFirst(9).replacingOccurrences(of: "ms", with: "")) {
                iv = max(0, min(5000, v))
            }
        }
        return (rep, iv)
    }

    private static func parseMouseEdgeArgs(_ raw: String) -> (TimelineControl?, NormalizedPoint?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (.button(.left), nil) }
        if let pt = NormalizedPoint.parse(trimmed) { return (.button(.left), pt) }
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if let btn = TimelineControl.parseButton(parts[0]) {
            let pt = parts.count >= 2 ? NormalizedPoint.parse(parts.dropFirst().joined(separator: " ")) : nil
            return (btn, pt)
        }
        return (nil, nil)
    }

    private static func unquoteTextArg(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.count >= 2 && ((s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'"))) {
            s = String(s.dropFirst().dropLast())
            s = s.replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
        return s
    }

    private static func parseScrollArg(_ raw: String) -> String? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if lower == "up" || lower == "down" { return lower }
        let parts = lower.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        if parts.count == 2 && (parts[0] == "up" || parts[0] == "down"),
           let px = Int(parts[1]), (1...3000).contains(px) {
            return "\(parts[0]) \(px)"
        }
        // Optional dx,dy pixel scroll (`scroll 0,-240` or `scroll -300`)
        if parts.count == 1, let dy = Int(parts[0]), dy != 0 {
            let dir = dy < 0 ? "up" : "down"
            return "\(dir) \(min(3000, abs(dy)))"
        }
        if parts.count == 2, let _ = Int(parts[0]), let dy = Int(parts[1]), dy != 0 {
            let dir = dy < 0 ? "up" : "down"
            return "\(dir) \(min(3000, abs(dy)))"
        }
        // `scroll X,Y up|down [px]`
        if parts.count >= 3, ["up", "down"].contains(parts[2]) {
            if parts.count >= 4, let px = Int(parts[3]), (1...3000).contains(px) {
                return "\(parts[2]) \(px)"
            }
            return parts[2]
        }
        return nil
    }

    private static func parseInkCommand(verb: String, argRaw: String, allowedActions: Set<String>) -> FastStreamItem? {
        if verb == "point" {
            if let n = Int(argRaw), n > 0, allowedActions.contains("point") {
                return .command(Decision(action: "point", argument: String(n)))
            }
            if let pt = NormalizedPoint.parse(argRaw), allowedActions.contains("annotate_circle") {
                return .command(Decision(action: "annotate_circle", argument: "\(pt.x),\(pt.y),45|Target"))
            }
            return nil
        }
        if verb != "ink" {
            guard allowedActions.contains(verb), !argRaw.isEmpty else { return nil }
            return .command(Decision(action: verb, argument: argRaw))
        }
        guard let sp = argRaw.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let kind = String(argRaw[..<sp]).lowercased()
        let spec = String(argRaw[sp...]).trimmingCharacters(in: .whitespaces)
        switch kind {
        case "box": return .command(Decision(action: "annotate_box", argument: spec))
        case "circle": return .command(Decision(action: "annotate_circle", argument: spec))
        case "line": return .command(Decision(action: "annotate_line", argument: spec))
        case "label": return .command(Decision(action: "annotate_label", argument: spec))
        default: return nil
        }
    }
}

/// Incremental streaming parser that emits each validated `FastStreamItem`
/// the exact millisecond its trailing `\n` arrives over an SSE or WebSocket token stream.
struct StreamingLineActionExtractor {
    enum Format {
        case undecided
        case lineDSL
        case jsonFallback
    }

    let allowedActions: Set<String>
    let earlyCutDone: Bool
    private var lineBuffer = ""
    private(set) var fullText = ""
    private(set) var format: Format = .undecided
    private(set) var emittedCount = 0
    private(set) var cutDoneEarly = false

    init(allowedActions: [String] = FastActionDSL.allLoopActions, earlyCutDone: Bool = false) {
        self.allowedActions = Set(allowedActions)
        self.earlyCutDone = earlyCutDone
    }

    /// Feed incremental delta tokens. Returns complete parsed items in arrival order.
    /// When `earlyCutDone == true`, cuts off closing prose the exact millisecond a `done ` / `done.` line begins.
    mutating func feed(_ delta: String) -> [FastStreamItem] {
        guard !delta.isEmpty, !cutDoneEarly else { return [] }
        fullText.append(delta)
        if format == .undecided {
            let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("```json") {
                format = .jsonFallback
                return []
            } else if !trimmed.isEmpty {
                format = .lineDSL
            }
        }
        guard format == .lineDSL else { return [] }

        lineBuffer.append(delta)
        var ready: [FastStreamItem] = []
        while let nl = lineBuffer.firstIndex(of: "\n") {
            let line = String(lineBuffer[..<nl])
            lineBuffer.removeSubrange(...nl)
            if let item = FastActionDSL.parseLine(line, allowedActions: allowedActions) {
                if item != .noop { emittedCount += 1 }
                ready.append(item)
                if case .done = item, earlyCutDone {
                    cutDoneEarly = true
                    lineBuffer = ""
                    return ready
                }
            }
        }
        // Sub-line instant done cutoff: do NOT sit waiting 2–3s for a closing summary after `done ` arrives!
        if earlyCutDone {
            var pending = String(lineBuffer.drop(while: { $0 == " " || $0 == "\t" }))
            if pending.hasPrefix("- ") || pending.hasPrefix("* ") {
                pending = String(pending.dropFirst(2).drop(while: { $0 == " " || $0 == "\t" }))
            }
            let low = pending.lowercased()
            if low.hasPrefix("done ") || low.hasPrefix("done.") || low.hasPrefix("done!")
                || low.hasPrefix("finish ") || low.hasPrefix("finish.") {
                cutDoneEarly = true
                lineBuffer = ""
                emittedCount += 1
                ready.append(.done(""))
            }
        }
        return ready
    }

    /// Flush trailing incomplete line at stream end, or fall back cleanly if JSON was returned.
    mutating func finish() -> [FastStreamItem] {
        if format == .jsonFallback {
            if let batch = try? ModelConfig.parseBatch(text: fullText, actions: Array(allowedActions)) {
                return batch.steps.map { step in
                    if step.action == "done" || step.action == "answer" || step.action == "clarify" {
                        return .done(step.argument)
                    }
                    return .command(step)
                }
            }
            return []
        }
        let remainder = lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        lineBuffer = ""
        guard !remainder.isEmpty,
              let item = FastActionDSL.parseLine(remainder, allowedActions: allowedActions) else {
            return []
        }
        if item != .noop { emittedCount += 1 }
        return [item]
    }
}

/// Computes non-duplicated incremental speech chunks while live STT updates arrive,
/// letting the continuous loop act mid-sentence without re-sending already consumed prefixes.
struct SpeechChunkDelta: Equatable, Sendable {
    private(set) var consumedTranscript = ""

    mutating func reset() {
        consumedTranscript = ""
    }

    mutating func markConsumed(_ fullTranscript: String) {
        consumedTranscript = Self.normalize(fullTranscript)
    }

    /// Returns the unconsumed new delta if enough actionable text has stabilized, or `nil`.
    mutating func nextChunk(from currentRaw: String, forceFlush: Bool = false) -> String? {
        let current = Self.normalize(currentRaw)
        guard !current.isEmpty else { return nil }

        let prevWords = consumedTranscript.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let curWords = current.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        // Find longest matching word prefix in case STT corrected an earlier trailing word.
        var matchCount = 0
        while matchCount < prevWords.count && matchCount < curWords.count &&
              prevWords[matchCount].lowercased() == curWords[matchCount].lowercased() {
            matchCount += 1
        }
        guard matchCount < curWords.count else { return nil }

        let deltaWords = curWords.dropFirst(matchCount)
        let deltaText = deltaWords.joined(separator: " ")

        if forceFlush {
            consumedTranscript = current
            return deltaText
        }

        // Emit mid-sentence once we have either punctuation ('.', '!', '?', ',') OR >= 3 new words
        // OR an unambiguous standalone abort / two-word scroll direction cue (never bare "click",
        // which would misfire on "Click the blue button"!).
        let hasBoundaryPunct = deltaText.contains(where: { ".!?,;".contains($0) })
        let lowerDelta = deltaText.lowercased()
        let isImmediateCue = ["stop", "cancel", "scroll up", "scroll down"].contains(lowerDelta)
        guard hasBoundaryPunct || deltaWords.count >= 3 || isImmediateCue else {
            return nil
        }

        consumedTranscript = current
        return deltaText
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

/// Compact (~420-token) native `steps`-first JSON kernel injected once into Antigravity ACP via
/// `_meta.antigravity.systemPrompt.append` so prompt & standby caches stay 100% hot across turns.
enum AntigravityFastKernel {
    private static let corePrompt: String = """
    You are Blueski, an ultra-fast native macOS desktop agent. Do NOT call any built-in coding, shell, or file tools.
    Output ONLY one raw JSON object (no markdown fences, no commentary, no extra keys before "steps"):
    {"steps":[{"action":"<verb>","argument":"<value>"}]}
    Emit "steps" FIRST with 1 to 6 safe actions so step 1 executes while later steps stream.
    When the user's action request is finished, emit {"steps":[{"action":"done","argument":""}]} (empty argument unless answering a question!).
    When answering a user's question, emit {"steps":[{"action":"done","argument":"<concise factual answer>"}]}.

    DOM-FIRST SPEED:
    - Read overlay controls ([Menu], [Popover], [Sheet], [Dialog]) FIRST before background controls.
    - Prefer exact [ID] controls, roles, values, focus, open_windows, and browser_tabs before requesting pixels.
    - If controls are missing or you need visual/spatial/layout inspection, emit {"action":"screenshot","argument":""} to receive an annotated live screenshot on the next turn.

    ACTIONS:
    - click: "<ID>" (preferred from controls) or "X,Y" (0..1000 window coords)
    - double / right: "X,Y"
    - drag: "X1,Y1->X2,Y2" | path: "X1,Y1->X2,Y2->X3,Y3" (continuous stroke)
    - type: "<short text>" | paste: "<long text>" (instant clipboard paste for paragraphs/code/URLs)
    - key: "<chord>" (e.g. "enter", "cmd+t", "cmd+l", "tab", "escape")
    - scroll: "down 350" or "up 350"
    - open: "<AppName>" | visit: "<https://...>" | search: "<query>"
    - switch_tab: "<tab title substring>" (jumps directly to an open tab listed in browser_tabs)
    - click_label: "<visible label>" | type_into: "<field label> | <text>" | menu: "<menu item>"
    - spotlight: "<query>" | wait_for: "<label> | <ms>" (waits at $0 until control appears)
    - await_settle: "<ms>" | watch_change: "<ms>" (waits at $0 for opponent/screen change in ongoing sessions)
    - screenshot: "" (attach live screenshot next turn) | inspect: "X,Y,W,H" (HD crop)
    - think_deep: "<reason>" (only if deep reasoning is genuinely needed)
    - confirm: "<question>" (before irreversible send/delete/payment) | done: "<answer or empty>"
    """

    static func systemPrompt(unleashed: Bool) -> String {
        if unleashed {
            return corePrompt + "\nUNLEASHED MODE: User granted full access; execute requested actions immediately without confirm pauses."
        }
        return corePrompt
    }
}
