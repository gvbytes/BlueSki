import AppKit
import ApplicationServices

func attr<T>(_ el: AXUIElement, _ key: String) -> T? {
    var value:CFTypeRef?
    guard AXUIElementCopyAttributeValue(el,key as CFString,&value) == .success else { return nil }
    return value as? T
}
func frameOf(_ el:AXUIElement) -> CGRect? {
    guard let p:AXValue = attr(el,"AXPosition"), let s:AXValue = attr(el,"AXSize") else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p,.cgPoint,&origin), AXValueGetValue(s,.cgSize,&size), size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: origin,size:size)
}
struct Control: @unchecked Sendable {
    let item:AXUIElement
    let label:String
    let frame:CGRect
    let normX:Int
    let normY:Int
    let normBox:CGRect
    let inWebArea:Bool
    let shortRole:String
    let valuePreview:String
    let stateTags:[String]
    let overlayLayer:String?
    init(
        item:AXUIElement,
        label:String,
        frame:CGRect,
        windowBounds:CGRect? = nil,
        inWebArea:Bool = false,
        shortRole:String = "",
        valuePreview:String = "",
        stateTags:[String] = [],
        overlayLayer:String? = nil
    ) {
        self.item = item
        self.label = label
        self.frame = frame
        self.inWebArea = inWebArea
        self.shortRole = shortRole
        self.valuePreview = valuePreview
        self.stateTags = stateTags
        self.overlayLayer = overlayLayer
        if let b = windowBounds, b.width > 0, b.height > 0 {
            self.normX = min(1000, max(0, Int(((frame.midX - b.minX) / b.width * 1000.0).rounded())))
            self.normY = min(1000, max(0, Int(((frame.midY - b.minY) / b.height * 1000.0).rounded())))
            let nx = min(1000, max(0, (frame.minX - b.minX) / b.width * 1000.0))
            let ny = min(1000, max(0, (frame.minY - b.minY) / b.height * 1000.0))
            let nw = min(1000 - nx, max(1, frame.width / b.width * 1000.0))
            let nh = min(1000 - ny, max(1, frame.height / b.height * 1000.0))
            self.normBox = CGRect(x:nx, y:ny, width:nw, height:nh)
        } else {
            self.normX = 500
            self.normY = 500
            self.normBox = CGRect(x:490, y:490, width:20, height:20)
        }
    }

    /// Format a compact, information-dense control line with overlay layer, role, current value, state, and coords.
    func compactLine(index:Int, transform:(String) -> String = { $0 }) -> String {
        let cleanLabel = transform(label)
        var parts:[String] = ["[\(index)]"]
        if let layer = overlayLayer, !layer.isEmpty {
            parts.append("[\(layer)]")
        }
        if !shortRole.isEmpty {
            parts.append(shortRole)
        }
        parts.append("\"\(cleanLabel)\"")
        if !valuePreview.isEmpty {
            let cleanVal = transform(valuePreview)
            parts.append("val=\"\(cleanVal)\"")
        }
        if !stateTags.isEmpty {
            parts.append(stateTags.joined(separator:","))
        }
        parts.append("@(\(normX),\(normY))")
        return parts.joined(separator:" ")
    }
}

private final class AXWakeTracker: @unchecked Sendable {
    static let shared = AXWakeTracker()
    private let lock = NSLock()
    private var wokenPIDs = Set<pid_t>()

    func wakeIfNeeded(_ root:AXUIElement) {
        var pid:pid_t = 0
        guard AXUIElementGetPid(root, &pid) == .success, pid > 0 else { return }
        let firstVisit:Bool = lock.withLock {
            if wokenPIDs.count > 128 { wokenPIDs.removeAll() }
            return wokenPIDs.insert(pid).inserted
        }
        guard firstVisit else { return }
        _ = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
}

enum DesktopInventory {
    /// List visible non-system desktop windows (`"App — Title"`) so the planner knows what apps are already open.
    static func openWindows(maxCount:Int = 8) -> [String] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ignoredOwners:Set<String> = [
            "Window Server","Dock","ControlCenter","Wallpaper","Notification Center",
            "Screenshot","MenuBarAgent","Spotlight","SystemUIServer"
        ]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] else {
            return []
        }
        var results:[String] = []
        var seen = Set<String>()
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.05,
                  let owner = w[kCGWindowOwnerName as String] as? String, !owner.isEmpty,
                  !ignoredOwners.contains(owner),
                  let bDict = w[kCGWindowBounds as String] as? [String:CGFloat],
                  (bDict["Width"] ?? 0) >= 120, (bDict["Height"] ?? 0) >= 80 else { continue }
            let rawTitle = (w[kCGWindowName as String] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            let entry:String
            if rawTitle.isEmpty || rawTitle.caseInsensitiveCompare(owner) == .orderedSame {
                entry = String(owner.prefix(36))
            } else {
                entry = "\(owner.prefix(24)) — \(rawTitle.prefix(40))"
            }
            let key = entry.lowercased()
            if seen.insert(key).inserted {
                results.append(entry)
                if results.count >= maxCount { break }
            }
        }
        return results
    }
}

func labelOf(_ el:AXUIElement) -> String? {
    for k in ["AXTitle","AXDescription","AXHelp","AXPlaceholderValue","AXValue","AXIdentifier"] {
        if k == "AXValue" {
            let role:String = attr(el,"AXRole") ?? ""
            if ["AXTextField","AXTextArea","AXSearchField","AXComboBox","AXStaticText","AXDateField"].contains(role) {continue}
        }
        if let value:String = attr(el,k) {
            let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
            if !trimmed.isEmpty {return String(trimmed.prefix(76))}
        }
    }
    // Standard macOS Accessibility label linkage (used by Safari/WebKit <label> and native AppKit forms).
    if let titleEl:AXUIElement = attr(el,"AXTitleUIElement") {
        for k in ["AXValue","AXTitle","AXDescription"] {
            if let value:String = attr(titleEl,k) {
                let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
                if !trimmed.isEmpty {return String(trimmed.prefix(76))}
            }
        }
    }
    return nil
}

/// Dynamically enable full Accessibility trees (Chromium, Electron, WebKit, AppKit) per PID without hardcoded app lists.
func enableEnhancedAccessibility(_ root:AXUIElement, bundleID:String?) {
    _ = bundleID
    AXWakeTracker.shared.wakeIfNeeded(root)
}

private let interactiveRoles:Set<String> = [
    "AXButton","AXCheckBox","AXRadioButton","AXLink","AXPopUpButton",
    "AXMenuButton","AXDisclosureTriangle","AXSwitch","AXMenuItem",
    "AXTab","AXTextField","AXTextArea","AXComboBox","AXSearchField",
    "AXDateField","AXDateTimeArea","AXIncrementor","AXSlider","AXColorWell"
]

private func shortRoleName(role:String, subrole:String) -> String {
    if subrole == "AXTabButton" { return "tab" }
    if subrole == "AXSwitch" || subrole == "AXToggle" { return "chk" }
    switch role {
    case "AXButton","AXMenuButton","AXDisclosureTriangle","AXColorWell": return "btn"
    case "AXTextField","AXTextArea","AXSearchField": return "edit"
    case "AXComboBox","AXPopUpButton": return "combo"
    case "AXLink": return "link"
    case "AXCheckBox","AXSwitch": return "chk"
    case "AXRadioButton": return "rad"
    case "AXTab": return "tab"
    case "AXMenuItem","AXMenuBarItem","AXMenu": return "menu"
    case "AXDateField","AXDateTimeArea": return "date"
    case "AXSlider","AXIncrementor": return "slider"
    case "AXRow","AXCell": return "item"
    case "AXGroup","AXImage","AXGenericElement": return "btn"
    default: return "ctrl"
    }
}

private func axHasPressAction(_ el:AXUIElement) -> Bool {
    var namesRef:CFArray?
    guard AXUIElementCopyActionNames(el, &namesRef) == .success,
          let names = namesRef as? [String] else { return false }
    return names.contains("AXPress")
}

private func firstChildText(_ el:AXUIElement, depth:Int = 2) -> String? {
    guard let kids:[AXUIElement] = attr(el, "AXChildren") else { return nil }
    for kid in kids.prefix(6) {
        let role:String = attr(kid, "AXRole") ?? ""
        if role == "AXStaticText" || role == "AXTextField" {
            if let v:String = attr(kid, "AXValue") {
                let t = v.trimmingCharacters(in:.whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(72)) }
            }
        } else if role == "AXImage" || role == "AXHeading" {
            for k in ["AXTitle","AXDescription"] {
                if let v:String = attr(kid, k) {
                    let t = v.trimmingCharacters(in:.whitespacesAndNewlines)
                    if !t.isEmpty { return String(t.prefix(72)) }
                }
            }
        }
        if depth > 0, let nested = firstChildText(kid, depth:depth - 1) {
            return nested
        }
    }
    return nil
}

private struct RawAXSnapshot {
    let role:String
    let subrole:String
    let title:String
    let desc:String
    let valueStr:String
    let valueNum:Double?
    let rect:CGRect?
    let enabled:Bool
    let focused:Bool
    let hidden:Bool
    let selected:Bool?
    let expanded:Bool?
    let help:String

    static func read(_ el:AXUIElement, attrNames:CFArray) -> RawAXSnapshot? {
        var valuesRef:CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, attrNames, [], &valuesRef)
        guard err == .success, let arr = valuesRef as? [AnyObject], arr.count >= 13 else { return nil }

        func str(_ i:Int) -> String {
            guard let s = arr[i] as? String else { return "" }
            return s.trimmingCharacters(in:.whitespacesAndNewlines)
        }
        func boolVal(_ i:Int) -> Bool? {
            if let b = arr[i] as? Bool { return b }
            if let n = arr[i] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            return nil
        }
        func numVal(_ i:Int) -> Double? {
            if let n = arr[i] as? NSNumber { return n.doubleValue }
            return nil
        }
        func pointVal(_ i:Int) -> CGPoint? {
            let obj = arr[i]
            guard CFGetTypeID(obj) == AXValueGetTypeID() else { return nil }
            let axv = obj as! AXValue
            guard AXValueGetType(axv) == .cgPoint else { return nil }
            var pt = CGPoint.zero
            return AXValueGetValue(axv, .cgPoint, &pt) ? pt : nil
        }
        func sizeVal(_ i:Int) -> CGSize? {
            let obj = arr[i]
            guard CFGetTypeID(obj) == AXValueGetTypeID() else { return nil }
            let axv = obj as! AXValue
            guard AXValueGetType(axv) == .cgSize else { return nil }
            var sz = CGSize.zero
            return AXValueGetValue(axv, .cgSize, &sz) ? sz : nil
        }

        let rect:CGRect? = {
            guard let p = pointVal(5), let s = sizeVal(6), s.width >= 2, s.height >= 2 else { return nil }
            return CGRect(origin:p, size:s)
        }()
        return RawAXSnapshot(
            role:str(0),
            subrole:str(1),
            title:str(2),
            desc:str(3),
            valueStr:str(4),
            valueNum:numVal(4),
            rect:rect,
            enabled:boolVal(7) ?? true,
            focused:boolVal(8) ?? false,
            hidden:boolVal(9) ?? false,
            selected:boolVal(10),
            expanded:boolVal(11),
            help:str(12)
        )
    }
}

private func axChildrenFast(_ el:AXUIElement, role:String, cap:Int) -> [AXUIElement] {
    if role == "AXTable" || role == "AXOutline" {
        if let rows:[AXUIElement] = attr(el, "AXVisibleRows"), !rows.isEmpty {
            return Array(rows.prefix(cap))
        }
    } else if role == "AXList" || role == "AXGrid" {
        if let vis:[AXUIElement] = attr(el, "AXVisibleChildren"), !vis.isEmpty {
            return Array(vis.prefix(cap))
        }
    }
    if let kids:[AXUIElement] = attr(el, "AXChildren"), !kids.isEmpty {
        return Array(kids.prefix(cap))
    }
    return []
}

func scan(_ window:AXUIElement) -> [Control] {
    guard let bounds = frameOf(window) else {return []}
    let batchAttrNames:CFArray = [
        "AXRole","AXSubrole","AXTitle","AXDescription","AXValue",
        "AXPosition","AXSize","AXEnabled","AXFocused","AXHidden",
        "AXSelected","AXExpanded","AXHelp"
    ] as CFArray

    var overlayFound:[Control] = []
    var chromeFound:[Control] = []
    var webFound:[Control] = []
    var seen = Set<String>()
    var queue:[(AXUIElement, Bool, String?)] = [(window, false, nil)]
    var webQueue:[(AXUIElement, String?)] = []
    var cursor = 0
    var visited = 0
    let maxNodes = 2400
    let maxChrome = 28
    let maxWeb = 75
    let maxTotal = 90
    let deadline = Date().addingTimeInterval(0.70)

    func resolveName(el:AXUIElement, raw:RawAXSnapshot) -> String? {
        if !raw.title.isEmpty { return String(raw.title.prefix(76)) }
        if !raw.desc.isEmpty { return String(raw.desc.prefix(76)) }
        if !raw.help.isEmpty { return String(raw.help.prefix(76)) }
        if ["AXTextField","AXTextArea","AXSearchField","AXComboBox","AXDateField","AXDateTimeArea"].contains(raw.role) {
            if let ph:String = attr(el, "AXPlaceholderValue") {
                let t = ph.trimmingCharacters(in:.whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(76)) }
            }
            if let titleEl:AXUIElement = attr(el, "AXTitleUIElement") {
                for k in ["AXValue","AXTitle","AXDescription"] {
                    if let v:String = attr(titleEl, k) {
                        let t = v.trimmingCharacters(in:.whitespacesAndNewlines)
                        if !t.isEmpty { return String(t.prefix(76)) }
                    }
                }
            }
            if raw.role == "AXSearchField" { return "Search" }
            if raw.role == "AXDateField" || raw.role == "AXDateTimeArea" { return "Date" }
            return nil
        }
        if !raw.valueStr.isEmpty && raw.role != "AXStaticText" {
            return String(raw.valueStr.prefix(76))
        }
        if let childText = firstChildText(el, depth:2) {
            return childText
        }
        return nil
    }

    @discardableResult
    func record(_ el:AXUIElement, raw:RawAXSnapshot, inWeb:Bool, layer:String?) -> Bool {
        let isStandardInteractive = interactiveRoles.contains(raw.role) || raw.subrole == "AXTabButton"
        let isClickableWebCustom = inWeb
            && (raw.role == "AXGroup" || raw.role == "AXImage" || raw.role == "AXGenericElement")
            && (!raw.title.isEmpty || !raw.desc.isEmpty)
            && axHasPressAction(el)
        guard isStandardInteractive || isClickableWebCustom,
              let rect = raw.rect,
              layer == "Menu" || bounds.intersects(rect),
              raw.enabled,
              let name = resolveName(el:el, raw:raw) else { return false }

        let sRole = shortRoleName(role:raw.role, subrole:raw.subrole)
        var valPreview = ""
        if ["edit","combo","date"].contains(sRole), !raw.valueStr.isEmpty, raw.valueStr != name {
            valPreview = String(raw.valueStr.prefix(40))
        } else if sRole == "slider", let n = raw.valueNum {
            valPreview = n.rounded() == n ? String(Int(n)) : String(format:"%.2f", n)
        }
        var states:[String] = []
        if raw.focused { states.append("focused") }
        if sRole == "chk" {
            states.append((raw.valueNum ?? 0) >= 1.0 ? "checked" : "unchecked")
        }
        let tabOrRadOn = (sRole == "rad" || sRole == "tab") && ((raw.valueNum ?? 0) >= 1.0)
        if raw.selected == true || tabOrRadOn { states.append("selected") }
        if let exp = raw.expanded { states.append(exp ? "expanded" : "collapsed") }

        let effLayer:String? = layer ?? (raw.role == "AXMenuItem" ? "Menu" : nil)
        let control = Control(
            item:el,
            label:name,
            frame:rect,
            windowBounds:bounds,
            inWebArea:inWeb,
            shortRole:sRole,
            valuePreview:valPreview,
            stateTags:states,
            overlayLayer:effLayer
        )
        let dedupKey = "\(effLayer ?? "")|\(sRole)|\(name.lowercased())|\(control.normX/10)|\(control.normY/10)"
        guard seen.insert(dedupKey).inserted else { return true }
        if effLayer != nil {
            if overlayFound.count < 32 { overlayFound.append(control) }
        } else if inWeb {
            if webFound.count < maxWeb { webFound.append(control) }
        } else {
            if chromeFound.count < maxChrome { chromeFound.append(control) }
        }
        return true
    }

    // Pass 0: Inspect any currently open application menu bar menus FIRST (overlay priority).
    var winPID:pid_t = 0
    if AXUIElementGetPid(window, &winPID) == .success, winPID > 0 {
        let appEl = AXUIElementCreateApplication(winPID)
        if let bar:AXUIElement = attr(appEl, "AXMenuBar"),
           let barItems:[AXUIElement] = attr(bar, "AXChildren") {
            for item in barItems.dropFirst().prefix(20) {
                guard Date() < deadline else { break }
                if (attr(item, "AXSelected") as Bool?) == true {
                    queue.insert((item, false, "Menu"), at:0)
                }
            }
        }
    }

    // Pass 1: Walk open menus, dialogs/sheets, and window chrome; locate any AXWebArea roots immediately.
    while !Task.isCancelled && cursor < queue.count && visited < 850 && Date() < deadline {
        let (el, inWeb, curLayer) = queue[cursor]; cursor += 1; visited += 1
        guard let raw = RawAXSnapshot.read(el, attrNames:batchAttrNames) else { continue }
        if raw.subrole == "AXSecureTextField" || raw.role == "AXSecureTextField" || raw.hidden { continue }
        if raw.role == "AXWebArea" {
            webQueue.append((el, curLayer))
            continue
        }
        let nextLayer:String? = {
            if curLayer != nil { return curLayer }
            if raw.role == "AXMenu" { return "Menu" }
            if raw.role == "AXSheet" { return "Sheet" }
            if raw.role == "AXPopover" { return "Popover" }
            if raw.subrole == "AXDialog" || raw.subrole == "AXSystemDialog" { return "Dialog" }
            return nil
        }()
        let recorded = record(el, raw:raw, inWeb:inWeb, layer:nextLayer)
        // Leaf prune: labelled native buttons/links/edits/tabs don't need redundant child walks.
        let isLeaf = ["AXStaticText","AXImage","AXSlider","AXScrollBar","AXTextField","AXTextArea","AXSearchField"].contains(raw.role)
            || (recorded && ["AXButton","AXLink","AXCheckBox","AXRadioButton","AXTab","AXMenuItem"].contains(raw.role))
        if isLeaf { continue }
        if !inWeb && nextLayer == nil && chromeFound.count >= maxChrome && !webQueue.isEmpty { continue }
        let room = 850 - queue.count
        if room > 0 {
            for kid in axChildrenFast(el, role:raw.role, cap:min(room, 180)) {
                queue.append((kid, inWeb, nextLayer))
            }
        }
    }

    // Pass 2: Deep batched scan of visible in-viewport webpage DOM controls inside AXWebArea.
    var wCursor = 0
    while !Task.isCancelled && wCursor < webQueue.count && visited < maxNodes && webFound.count < maxWeb && Date() < deadline {
        let (el, curLayer) = webQueue[wCursor]; wCursor += 1; visited += 1
        guard let raw = RawAXSnapshot.read(el, attrNames:batchAttrNames) else { continue }
        if raw.subrole == "AXSecureTextField" || raw.role == "AXSecureTextField" || raw.hidden { continue }
        // Skip off-screen web subtrees early when rect is completely outside window viewport.
        if let rect = raw.rect, curLayer == nil, !bounds.intersects(rect) { continue }
        let nextLayer:String? = curLayer ?? (raw.role == "AXMenu" ? "Menu" : (raw.subrole == "AXDialog" ? "Dialog" : nil))
        let recorded = record(el, raw:raw, inWeb:true, layer:nextLayer)
        let isLeaf = ["AXStaticText","AXImage","AXSlider","AXScrollBar","AXTextField","AXTextArea","AXSearchField"].contains(raw.role)
            || (recorded && ["AXButton","AXLink","AXCheckBox","AXRadioButton","AXTab"].contains(raw.role))
        if isLeaf { continue }
        let remaining = max(0, (maxNodes - cursor) - webQueue.count)
        if remaining > 0 {
            for kid in axChildrenFast(el, role:raw.role, cap:min(remaining, 220)) {
                webQueue.append((kid, nextLayer))
            }
        }
    }

    // Emit overlay layers (Menus/Popovers/Sheets/Dialogs) FIRST, then webpage controls, then window chrome.
    let combined = overlayFound + webFound + chromeFound
    return Array(combined.prefix(maxTotal))
}

/// Ultra-fast (<25 ms typical) early-exit AX search: returns immediately on first exact match.
func findControlFast(_ window:AXUIElement, matching query:String) -> Control? {
    guard let bounds = frameOf(window) else {return nil}
    let q = query.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
    guard !q.isEmpty else {return nil}
    var queue = [window]
    var cursor = 0
    let deadline = Date().addingTimeInterval(0.09)
    var partial:Control? = nil
    while !Task.isCancelled && cursor < queue.count && cursor < 500 && Date() < deadline {
        let el = queue[cursor]; cursor += 1
        let role:String = attr(el,"AXRole") ?? ""
        if (attr(el,"AXSubrole") as String?) == "AXSecureTextField" || role == "AXSecureTextField" || (attr(el,"AXHidden") as Bool? == true) {continue}
        if interactiveRoles.contains(role),
           let rect = frameOf(el),
           bounds.contains(CGPoint(x:rect.midX,y:rect.midY)),
           let name = labelOf(el),
           attr(el,"AXEnabled") as Bool? != false {
            let low = name.lowercased()
            if low == q {
                return Control(item:el,label:name,frame:rect,windowBounds:bounds,inWebArea:false)
            }
            if partial == nil && low.contains(q) {
                partial = Control(item:el,label:name,frame:rect,windowBounds:bounds,inWebArea:false)
            }
        }
        if queue.count < 500 {
            let kids:[AXUIElement] = attr(el,"AXChildren") ?? []
            queue.append(contentsOf:kids.prefix(500 - queue.count))
        }
    }
    return partial
}

/// App-targeted AX hit test (works even when the app is unfocused in Background Mode).
func elementOrDeepest(at point:CGPoint, in root:AXUIElement) -> AXUIElement? {
    var direct:AXUIElement?
    if AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &direct) == .success, let el = direct {
        let role:String = attr(el, "AXRole") ?? ""
        let containers:Set<String> = ["AXApplication","AXWindow","AXGroup","AXScrollArea","AXSplitGroup","AXLayoutArea"]
        if !containers.contains(role), frameOf(el)?.contains(point) == true {return el}
    }
    var roots:[AXUIElement] = []
    if let wins:[AXUIElement] = attr(root, "AXWindows") {roots.append(contentsOf:wins)}
    if let fw:AXUIElement = attr(root, "AXFocusedWindow"), !roots.contains(where:{CFEqual($0, fw)}) {roots.append(fw)}
    var stack = roots.filter {frameOf($0)?.contains(point) == true}
    var best:(AXUIElement, CGFloat)? = nil
    var seen = 0
    let deadline = Date().addingTimeInterval(0.12)
    while let node = stack.popLast(), seen < 1200 && Date() < deadline {
        seen += 1
        guard let f = frameOf(node), f.contains(point) else {continue}
        let area = f.width * f.height
        if best == nil || area <= best!.1 {best = (node, area)}
        if let kids:[AXUIElement] = attr(node, "AXChildren") {stack.append(contentsOf:kids)}
    }
    return best?.0 ?? direct
}

struct LiveOverlayBadge: Equatable {
    let x:Int
    let y:Int
    let text:String

    var quantized:LiveOverlayBadge {
        LiveOverlayBadge(x:(x / 12) * 12, y:(y / 12) * 12, text:text)
    }
}

@MainActor final class Marks {
    var panels:[NSPanel] = []
    var flashPanels:[NSPanel] = []
    private var lastLiveBounds:CGRect?
    private var lastLiveBadges:[LiveOverlayBadge] = []
    func clear() {
        panels.forEach{$0.orderOut(nil)}
        panels.removeAll()
        lastLiveBounds = nil
        lastLiveBadges = []
    }
    func updateLiveBadges(_ items:[LiveOverlayBadge], in bounds:CGRect) {
        let q = items.map(\.quantized)
        if let lastBounds = lastLiveBounds, lastBounds == bounds, lastLiveBadges == q {
            return
        }
        clear()
        lastLiveBounds = bounds
        lastLiveBadges = q
        for item in items {
            drawLabel(normX:item.x, normY:item.y, text:item.text, in:bounds)
        }
    }
    func draw(_ controls:[Control]) {
        clear()
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        for (i,c) in controls.enumerated() {
            let f = NSRect(x:c.frame.minX-5,y:top-c.frame.minY-15,width:26,height:20)
            let panel = makeOverlayPanel(f)
            let label = NSTextField(labelWithString:String(i+1))
            label.alignment = .center; label.textColor = .black
            label.font = .monospacedDigitSystemFont(ofSize:14,weight:.bold)
            label.wantsLayer = true; label.layer?.backgroundColor = NSColor(red:0.47,green:1,blue:0.79,alpha:1).cgColor
            label.layer?.cornerRadius = 6
            panel.contentView = label; panel.orderFrontRegardless(); panels.append(panel)
        }
    }
    /// Show a brief animated click-ripple ring at the screen point (CG top-left coordinates) where Blueski acted.
    func flash(at point:CGPoint) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let size:CGFloat = 46
        let f = NSRect(x:point.x - size/2, y:top - point.y - size/2, width:size, height:size)
        let panel = makeOverlayPanel(f)
        let view = NSView(frame:NSRect(x:0,y:0,width:size,height:size))
        view.wantsLayer = true

        let inner:CGFloat = 24
        let inset = (size - inner) / 2
        let ring = CAShapeLayer()
        ring.frame = CGRect(x:inset, y:inset, width:inner, height:inner)
        ring.path = CGPath(ellipseIn:CGRect(x:0, y:0, width:inner, height:inner), transform:nil)
        ring.fillColor = NSColor(red:0.42,green:0.86,blue:1.0,alpha:0.22).cgColor
        ring.strokeColor = NSColor(red:0.46,green:0.88,blue:1.0,alpha:0.96).cgColor
        ring.lineWidth = 2.5
        ring.opacity = 0
        view.layer?.addSublayer(ring)

        let scale = CABasicAnimation(keyPath:"transform.scale")
        scale.fromValue = 0.50
        scale.toValue = 1.75
        let fade = CABasicAnimation(keyPath:"opacity")
        fade.fromValue = 0.96
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.42
        group.timingFunction = CAMediaTimingFunction(name:.easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey:"ripple")

        if let glow = MetalInkSurface.shared.renderGlowImage(size:96) {
            let glowLayer = CALayer()
            glowLayer.frame = view.bounds
            glowLayer.contents = glow
            glowLayer.opacity = 0.0
            view.layer?.insertSublayer(glowLayer, below:ring)
            let gAnim = CABasicAnimation(keyPath:"opacity")
            gAnim.fromValue = 0.85
            gAnim.toValue = 0.0
            gAnim.duration = 0.38
            gAnim.timingFunction = CAMediaTimingFunction(name:.easeOut)
            gAnim.fillMode = .forwards
            gAnim.isRemovedOnCompletion = false
            glowLayer.add(gAnim, forKey:"glow")
        }

        panel.contentView = view
        panel.orderFrontRegardless()
        flashPanels.append(panel)
        Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(nanoseconds:460_000_000)
            if let panel {
                panel.orderOut(nil)
                self?.flashPanels.removeAll{$0 === panel}
            }
        }
    }

    private func presentAnimated(_ panel:NSPanel, autoClearAfter:TimeInterval?) {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panels.append(panel)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name:.easeOut)
            panel.animator().alphaValue = 1
        }
        guard let autoClearAfter else {return}
        Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(nanoseconds:UInt64(autoClearAfter * 1_000_000_000))
            guard let panel, let self, self.panels.contains(where:{$0 === panel}) else {return}
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self, weak panel] in
                Task { @MainActor in
                    guard let panel else {return}
                    panel.orderOut(nil)
                    self?.panels.removeAll{$0 === panel}
                }
            }
        }
    }

    private func makeOverlayPanel(_ rect:NSRect) -> NSPanel {
        let panel = NSPanel(contentRect:rect, styleMask:[.borderless,.nonactivatingPanel], backing:.buffered, defer:false)
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.level = .floating
        panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    /// Draw a sleek floating highlight box over a normalized 0..1000 rectangle inside `bounds` (CG top-left coords).
    func drawBox(normX:Int, normY:Int, normW:Int, normH:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let x = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let y = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let w = max(24, bounds.width * CGFloat(min(1000, max(10, normW))) / 1000.0)
        let h = max(20, bounds.height * CGFloat(min(1000, max(10, normH))) / 1000.0)
        let f = NSRect(x:x, y:top - (y + h), width:w, height:h)
        let panel = makeOverlayPanel(f)
        let box = NSView(frame:NSRect(origin:.zero, size:f.size))
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor(red:0.22, green:0.78, blue:1.0, alpha:0.12).cgColor
        box.layer?.borderColor = NSColor(red:0.35, green:0.86, blue:1.0, alpha:0.95).cgColor
        box.layer?.borderWidth = 3
        panel.contentView = box
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:normX, normY:max(0, normY - 28), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }

    /// Draw a floating cyan callout badge at a normalized 0..1000 coordinate inside `bounds`.
    func drawLabel(normX:Int, normY:Int, text:String, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let trimmed = String(text.trimmingCharacters(in:.whitespacesAndNewlines).prefix(96))
        guard !trimmed.isEmpty else {return}
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let px = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let py = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let font = NSFont.systemFont(ofSize:13, weight:.semibold)
        let sz = (trimmed as NSString).size(withAttributes:[.font:font])
        let w = min(360, ceil(sz.width) + 22)
        let h = ceil(sz.height) + 12
        let clampedX = min(max(bounds.minX + 6, px), max(bounds.minX + 6, bounds.maxX - w - 6))
        let clampedY = min(max(bounds.minY + h / 2 + 4, py), max(bounds.minY + h / 2 + 4, bounds.maxY - h / 2 - 4))
        let f = NSRect(x:clampedX, y:top - clampedY - h/2, width:w, height:h)
        let panel = makeOverlayPanel(f)
        let container = NSView(frame:NSRect(origin:.zero, size:f.size))
        container.wantsLayer = true
        container.layer?.cornerRadius = h / 2
        container.layer?.backgroundColor = NSColor(red:0.05, green:0.12, blue:0.22, alpha:0.92).cgColor
        container.layer?.borderColor = NSColor(red:0.42, green:0.86, blue:1.0, alpha:0.95).cgColor
        container.layer?.borderWidth = 1.5
        let lbl = NSTextField(labelWithString:trimmed)
        lbl.font = font
        lbl.textColor = .white
        lbl.alignment = .center
        lbl.frame = NSRect(x:10, y:(h - sz.height) / 2 - 1, width:w - 20, height:sz.height + 2)
        container.addSubview(lbl)
        panel.contentView = container
        presentAnimated(panel, autoClearAfter:autoClearAfter)
    }

    /// Draw a sleek cyan pointing arrow/line from (x1,y1) to (x2,y2) in normalized 0..1000 coordinates.
    func drawLine(x1:Int, y1:Int, x2:Int, y2:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let p1 = CGPoint(x:bounds.minX + bounds.width * CGFloat(min(1000, max(0, x1))) / 1000.0,
                         y:bounds.minY + bounds.height * CGFloat(min(1000, max(0, y1))) / 1000.0)
        let p2 = CGPoint(x:bounds.minX + bounds.width * CGFloat(min(1000, max(0, x2))) / 1000.0,
                         y:bounds.minY + bounds.height * CGFloat(min(1000, max(0, y2))) / 1000.0)
        let minX = min(p1.x, p2.x) - 18
        let maxX = max(p1.x, p2.x) + 18
        let minY = min(p1.y, p2.y) - 18
        let maxY = max(p1.y, p2.y) + 18
        let f = NSRect(x:minX, y:top - maxY, width:max(36, maxX - minX), height:max(36, maxY - minY))
        let panel = makeOverlayPanel(f)
        let localStart = CGPoint(x:p1.x - minX, y:maxY - p1.y)
        let localEnd = CGPoint(x:p2.x - minX, y:maxY - p2.y)
        let view = ArrowOverlayView(frame:NSRect(origin:.zero, size:f.size), start:localStart, end:localEnd)
        panel.contentView = view
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:x1, normY:max(0, y1 - 24), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }

    /// Draw a sleek cyan circle annotation around a normalized 0..1000 center & radius (for Guide mode & ink).
    func drawCircle(normX:Int, normY:Int, normR:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let cx = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let cy = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let r = max(18, min(bounds.width, bounds.height) * CGFloat(min(400, max(15, normR))) / 1000.0)
        let d = r * 2
        let f = NSRect(x:cx - r, y:top - (cy + r), width:d, height:d)
        let panel = makeOverlayPanel(f)
        let ring = NSView(frame:NSRect(origin:.zero, size:f.size))
        ring.wantsLayer = true
        ring.layer?.cornerRadius = r
        ring.layer?.backgroundColor = NSColor(red:0.22, green:0.78, blue:1.0, alpha:0.10).cgColor
        ring.layer?.borderColor = NSColor(red:0.35, green:0.86, blue:1.0, alpha:0.96).cgColor
        ring.layer?.borderWidth = 3.5
        if let glow = MetalInkSurface.shared.renderGlowImage(size:96) {
            let halo = CALayer()
            halo.frame = ring.bounds
            halo.contents = glow
            halo.opacity = 0.65
            ring.layer?.addSublayer(halo)
        }
        panel.contentView = ring
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:normX, normY:max(0, normY - normR - 22), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }
}

private final class ArrowOverlayView: NSView {
    let start:CGPoint
    let end:CGPoint
    init(frame:NSRect, start:CGPoint, end:CGPoint) {
        self.start = start; self.end = end
        super.init(frame:frame)
        wantsLayer = true
    }
    @available(*, unavailable)
    required init?(coder:NSCoder) {fatalError()}
    override func draw(_ dirtyRect:NSRect) {
        let color = NSColor(red:0.28, green:0.82, blue:1.0, alpha:0.96)
        color.setStroke(); color.setFill()
        let line = NSBezierPath()
        line.lineWidth = 4.0
        line.lineCapStyle = .round
        line.move(to:start)
        line.line(to:end)
        line.stroke()

        let angle = atan2(end.y - start.y, end.x - start.x)
        let headLen:CGFloat = 14
        let spread:CGFloat = .pi / 6.5
        let head = NSBezierPath()
        head.move(to:end)
        head.line(to:CGPoint(x:end.x - headLen * cos(angle - spread), y:end.y - headLen * sin(angle - spread)))
        head.line(to:CGPoint(x:end.x - headLen * cos(angle + spread), y:end.y - headLen * sin(angle + spread)))
        head.close()
        head.fill()
    }
}

@MainActor func appURL(_ name:String) -> URL? {
    // Dynamic macOS Spotlight metadata index (MDQuery) — zero hardcoded app alias dictionary.
    if let spotlightMatch = SpotlightIndex.resolveAppURL(name) {
        return spotlightMatch
    }
    // Lightweight filesystem fallback if Spotlight indexing is paused on a volume.
    for dir in ["/Applications","/Applications/Utilities","/System/Applications","/System/Applications/Utilities","/System/Library/CoreServices",NSHomeDirectory()+"/Applications"] {
        let root = URL(fileURLWithPath:dir)
        if let file = (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil))?.first(where:{$0.lastPathComponent.caseInsensitiveCompare(name+".app") == .orderedSame}) {return file}
    }
    return nil
}

/// Arrange/snap the frontmost app window cleanly without browser animation lag.
func arrangeFrontmostWindow(_ layout:WindowTileLayout, visibleBoundsTopLeft:CGRect, app:NSRunningApplication? = NSWorkspace.shared.frontmostApplication) -> Bool {
    guard let app, let appBundle = app.bundleIdentifier?.lowercased(),
          appBundle != Bundle.main.bundleIdentifier?.lowercased() else { return false }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appEl, 0.25)
    guard let win:AXUIElement = attr(appEl, kAXFocusedWindowAttribute as String) else { return false }
    AXUIElementSetMessagingTimeout(win, 0.25)

    let target:CGRect
    switch layout {
    case .leftHalf:
        target = CGRect(x:visibleBoundsTopLeft.minX, y:visibleBoundsTopLeft.minY, width:floor(visibleBoundsTopLeft.width / 2.0), height:visibleBoundsTopLeft.height)
    case .rightHalf:
        let halfW = floor(visibleBoundsTopLeft.width / 2.0)
        target = CGRect(x:visibleBoundsTopLeft.minX + halfW, y:visibleBoundsTopLeft.minY, width:visibleBoundsTopLeft.width - halfW, height:visibleBoundsTopLeft.height)
    case .maximize:
        target = visibleBoundsTopLeft
    }

    var origin = target.origin
    var size = target.size
    guard let posVal = AXValueCreate(.cgPoint, &origin), let sizeVal = AXValueCreate(.cgSize, &size) else { return false }
    let wasEnhanced = (attr(appEl, "AXEnhancedUserInterface") as Bool?) == true
    if wasEnhanced { _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
    defer {
        if wasEnhanced { _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }
    let r1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
    let r2 = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
    _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
    return r1 == .success || r2 == .success
}
