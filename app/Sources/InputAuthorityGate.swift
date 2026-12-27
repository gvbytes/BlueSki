import AppKit
import ApplicationServices
import Carbon
import Foundation

// Frame-bound local input authority gate, hotkeys (F8/F9/F10), and synthetic event-marker tap.

/// Unique 64-bit CGEvent `.eventSourceUserData` marker tagged on every synthetic BlueSki event.
/// Allows the session event tap to distinguish physical human input from BlueSki's own input in <1 ms.
let BlueskiSyntheticEventMarker: Int64 = 0x424C534B_494E5054

/// Frame-bound local input authority gate.
/// Prevents stale queued actions from executing after pause, resume, user takeover, display change, or sleep.
final class InputAuthorityGate: @unchecked Sendable {
    static let shared = InputAuthorityGate()

    struct FrameBinding: Equatable, Sendable {
        let seq: UInt64
        let capturedNs: UInt64
        let layoutHash: Int
    }

    struct Snapshot: Equatable, Sendable {
        let generation: Int
        let paused: Bool
        let manualTakeover: Bool
        let closed: Bool
        let lastFrameSeq: UInt64
        let fenceThroughSeq: UInt64
        let blockedReason: String?
    }

    private let lock = NSLock()
    private let capacity: Int
    private var frames: [UInt64: FrameBinding] = [:]
    private var frameOrder: [UInt64] = []
    private var lastSeq: UInt64 = 0
    private var throughSeq: UInt64 = 0
    private var layoutHash: Int?
    private var generation: Int = 1
    private var changeNs: UInt64 = 0
    private var manual = false
    private var paused = false
    private var closed = false

    init(capacity: Int = 24) {
        self.capacity = max(4, capacity)
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let reason: String?
            if closed { reason = "session stopped" }
            else if manual { reason = "user took manual control" }
            else if paused { reason = "input paused (F8)" }
            else { reason = nil }
            return Snapshot(
                generation: generation,
                paused: paused,
                manualTakeover: manual,
                closed: closed,
                lastFrameSeq: lastSeq,
                fenceThroughSeq: throughSeq,
                blockedReason: reason
            )
        }
    }

    func resetForNewSession() {
        lock.withLock {
            frames.removeAll()
            frameOrder.removeAll()
            lastSeq = 0
            throughSeq = 0
            layoutHash = nil
            generation += 1
            changeNs = 0
            manual = false
            paused = false
            closed = false
        }
    }

    /// Bind a freshly captured frame. Returns `(accepted, layoutChanged)`.
    @discardableResult
    func bindFrame(seq: UInt64, capturedNs: UInt64, layoutHash newLayout: Int) -> (accepted: Bool, layoutChanged: Bool) {
        lock.withLock {
            if closed || seq == 0 || seq <= throughSeq {
                return (false, false)
            }
            let binding = FrameBinding(seq: seq, capturedNs: capturedNs, layoutHash: newLayout)
            if seq <= lastSeq {
                return (frames[seq] == binding, false)
            }
            let layoutChanged = layoutHash != nil && layoutHash != newLayout
            if layoutChanged {
                frames.removeAll()
                frameOrder.removeAll()
                throughSeq = max(throughSeq, seq &- 1)
            }
            layoutHash = newLayout
            lastSeq = seq
            frames[seq] = binding
            frameOrder.append(seq)
            if frameOrder.count > capacity {
                let oldest = frameOrder.removeFirst()
                frames.removeValue(forKey: oldest)
            }
            return (true, layoutChanged)
        }
    }

    /// Check whether an action tied to `frameSeq`/`frameCapturedNs`/`actionGeneration` is still authorized.
    func checkDispatch(
        frameSeq: UInt64? = nil,
        frameCapturedNs: UInt64? = nil,
        actionGeneration: Int? = nil
    ) -> ActionFailureCode? {
        lock.withLock {
            if closed { return .paused }
            if manual { return .userTakeover }
            if paused { return .paused }
            if let gen = actionGeneration, gen != generation { return .staleFrame }
            if let seq = frameSeq {
                if seq <= throughSeq { return .staleFrame }
                if !frames.isEmpty, frames[seq] == nil, seq < lastSeq { return .staleFrame }
            }
            if let capNs = frameCapturedNs, changeNs > 0, capNs <= changeNs {
                return .staleFrame
            }
            return nil
        }
    }

    /// F8: Pause keyboard/mouse input while keeping video capture and voice active.
    func pauseInput(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            paused = true
            generation += 1
            changeNs = max(changeNs, nowNs)
            throughSeq = max(throughSeq, lastSeq)
        }
    }

    /// F9: Resume input and fence out any frames captured before resume.
    func resumeInput(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            guard !closed else { return }
            paused = false
            manual = false
            generation += 1
            changeNs = max(changeNs, nowNs)
            throughSeq = max(throughSeq, lastSeq)
        }
    }

    /// Physical user activity detected via event tap.
    @discardableResult
    func beginManualTakeover(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            let entered = !manual
            manual = true
            changeNs = max(changeNs, nowNs)
            throughSeq = max(throughSeq, lastSeq)
            return entered
        }
    }

    /// Physical user has been idle for >= 1.0 s with zero held keys/buttons.
    @discardableResult
    func endManualTakeover(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.withLock {
            guard manual else { return false }
            manual = false
            changeNs = max(changeNs, nowNs)
            throughSeq = max(throughSeq, lastSeq)
            return true
        }
    }

    /// F10 / sleep / display parameter change / session resign.
    func revoke(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            closed = true
            paused = true
            generation += 1
            changeNs = max(changeNs, nowNs)
            throughSeq = max(throughSeq, lastSeq)
        }
    }

    /// Compute a stable hash of active NSScreen geometry for display-layout change fencing.
    @MainActor
    static func currentDisplayLayoutHash() -> Int {
        var hasher = Hasher()
        for s in NSScreen.screens {
            hasher.combine(Int(s.frame.origin.x.rounded()))
            hasher.combine(Int(s.frame.origin.y.rounded()))
            hasher.combine(Int(s.frame.size.width.rounded()))
            hasher.combine(Int(s.frame.size.height.rounded()))
            hasher.combine(Int((s.backingScaleFactor * 100).rounded()))
        }
        return hasher.finalize()
    }
}

/// Accurate macOS focused-window frame resolver (handles ScreenCaptureKit sharing overlays owned by same PID).
enum AXWindowFocusResolver {
    static func focusedWindowFrame(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var frontRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &frontRef) == .success,
              (frontRef as? Bool) == true else { return nil }
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        return frameOf(winRef as! AXUIElement)
    }

    @discardableResult
    static func raiseExactWindow(pid: pid_t, bounds: CGRect, tolerance: CGFloat = 2.0) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var listRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &listRef) == .success,
              let windows = listRef as? [AXUIElement] else { return false }
        let matches = windows.filter { w in
            guard let f = frameOf(w) else { return false }
            return abs(f.minX - bounds.minX) <= tolerance
                && abs(f.minY - bounds.minY) <= tolerance
                && abs(f.width - bounds.width) <= tolerance
                && abs(f.height - bounds.height) <= tolerance
        }
        guard matches.count == 1 else { return false }
        let raised = AXUIElementPerformAction(matches[0], kAXRaiseAction as CFString) == .success
        let fronted = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
        return raised && fronted
    }
}

/// Manages global live-session controls:
/// - F8 / Ctrl+Opt+F8: Pause desktop input while keeping screen observation + voice running
/// - F9: Resume desktop input
/// - F10 / Ctrl+Opt+S: Emergency full stop (releases all held keys/buttons)
/// - Listen-only CGEvent tap using `BlueskiSyntheticEventMarker` for instant <1 ms physical user takeover + 1.0 s quiet auto-handoff
/// - Sleep / screen-parameter-change / session-resign observers
@MainActor final class LiveSessionControlMonitor {
    enum Signal: Int32 {
        case pauseInput = 1
        case resumeInput = 2
        case emergencyStop = 3
        case manualTakeover = 5
        case manualHandoff = 6
    }

    private static let hotKeySignature: OSType = 0x42534B43 // "BSKC"

    var onSignal: ((Signal) -> Void)?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var quietTimer: Timer?
    private var quietUntilUptime: TimeInterval = 0
    private(set) var isTapActive = false

    func startGlobalHotkeysAndObservers() {
        stopGlobalHotkeysAndObservers()
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            var keyID = EventHotKeyID()
            guard let user, let event,
                  GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &keyID
                  ) == noErr,
                  keyID.signature == LiveSessionControlMonitor.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let monitor = Unmanaged<LiveSessionControlMonitor>.fromOpaque(user).takeUnretainedValue()
            let mapped: Int32
            switch keyID.id {
            case 1, 4: mapped = Signal.pauseInput.rawValue
            case 2: mapped = Signal.resumeInput.rawValue
            case 3, 5: mapped = Signal.emergencyStop.rawValue
            default: return noErr
            }
            DispatchQueue.main.async {
                if let sig = Signal(rawValue: mapped) {
                    monitor.onSignal?(sig)
                }
            }
            return noErr
        }, 1, &spec, ptr, &eventHandler)

        if status == noErr {
            let combo = UInt32(controlKey | optionKey)
            let bindings: [(Int, UInt32, UInt32)] = [
                (kVK_F8, 0, 1),
                (kVK_F9, 0, 2),
                (kVK_F10, 0, 3),
                (kVK_F8, combo, 4),
                (kVK_ANSI_S, combo, 5)
            ]
            for (vk, mods, idVal) in bindings {
                var ref: EventHotKeyRef?
                let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: idVal)
                if RegisterEventHotKey(UInt32(vk), mods, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                    hotKeyRefs.append(ref)
                }
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.screensDidSleepNotification
        ] {
            workspaceObservers.append(wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.onSignal?(.emergencyStop)
                }
            })
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                InputAuthorityGate.shared.pauseInput()
                HoldTracker.shared.releaseAll()
                self?.onSignal?(.pauseInput)
            }
        }
    }

    /// Enable the <1 ms listen-only physical-input tap during active autonomous runs.
    func startTakeoverTap() {
        guard !isTapActive, AXIsProcessTrusted() else { return }
        let eventTypes: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ]
        let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, user in
                if let user {
                    let monitor = Unmanaged<LiveSessionControlMonitor>.fromOpaque(user).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        DispatchQueue.main.async { monitor.onSignal?(.pauseInput) }
                    } else if event.getIntegerValueField(.eventSourceUserData) != BlueskiSyntheticEventMarker {
                        DispatchQueue.main.async { monitor.notePhysicalActivity() }
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: ptr
        ) else {
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, machPort, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)
        tap = machPort
        tapSource = source
        isTapActive = true

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkQuietHandoff()
            }
        }
        quietTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopTakeoverTap() {
        quietTimer?.invalidate()
        quietTimer = nil
        quietUntilUptime = 0
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
        }
        tap = nil
        tapSource = nil
        isTapActive = false
    }

    func stopGlobalHotkeysAndObservers() {
        stopTakeoverTap()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func notePhysicalActivity() {
        let entering = quietUntilUptime == 0
        quietUntilUptime = ProcessInfo.processInfo.systemUptime + 1.0
        if entering {
            if InputAuthorityGate.shared.beginManualTakeover() {
                HoldTracker.shared.releaseAll()
                onSignal?(.manualTakeover)
            }
        }
    }

    private func checkQuietHandoff() {
        guard quietUntilUptime > 0, ProcessInfo.processInfo.systemUptime >= quietUntilUptime else { return }
        let anyKeyHeld = (0..<128).contains { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
        let anyBtnHeld = [CGMouseButton.left, .right, .center].contains {
            CGEventSource.buttonState(.hidSystemState, button: $0)
        }
        if anyKeyHeld || anyBtnHeld { return }
        quietUntilUptime = 0
        if InputAuthorityGate.shared.endManualTakeover() {
            onSignal?(.manualHandoff)
        }
    }
}
