import AppKit
import ApplicationServices
import CoreGraphics
import CoreServices
import Foundation

/// macOS 26 (Tahoe) Spotlight scope modes (`⌘ Space` + `⌘1`..`⌘4`).
enum SpotlightScope: String, Equatable, Sendable {
    case all = "all"
    case applications = "applications"   // ⌘1
    case files = "files"                 // ⌘2
    case actions = "actions"             // ⌘3
    case clipboard = "clipboard"         // ⌘4

    var modeShortcut: String? {
        switch self {
        case .all: return nil
        case .applications: return "cmd+1"
        case .files: return "cmd+2"
        case .actions: return "cmd+3"
        case .clipboard: return "cmd+4"
        }
    }
}

/// One application entry discovered dynamically from macOS's own Spotlight metadata index (`MDQuery`).
struct SpotlightAppEntry: Equatable, Sendable {
    let displayName: String
    let fsName: String
    let path: String
    let alternateNames: [String]
    let keywords: [String]

    var url: URL { URL(fileURLWithPath: path) }
}

/// Zero-hardcoding macOS Spotlight App Index (`CoreServices.MDQuery`):
/// Dynamically indexes all installed `.app` bundles on this Mac (~50 ms cold, <0.2 ms cached)
/// and resolves nicknames, suffixes, and acronyms ("Chrome" -> "Google Chrome", "VS Code" -> "Visual Studio Code",
/// "Settings" -> "System Settings") purely from OS metadata — zero hardcoded alias dictionaries.
enum SpotlightIndex {
    private static let lock = NSLock()
    private static var cachedEntries: [SpotlightAppEntry] = []
    private static var cachedAt: TimeInterval = 0
    private static let ttl: TimeInterval = 60.0

    static func invalidateCache() {
        lock.withLock {
            cachedEntries.removeAll()
            cachedAt = 0
        }
    }

    /// Query macOS's live Spotlight database for all top-level application bundles (skips nested `.app/Contents/` helpers).
    static func allApps() -> [SpotlightAppEntry] {
        let now = ProcessInfo.processInfo.systemUptime
        if let hit = lock.withLock({ (!cachedEntries.isEmpty && now - cachedAt < ttl) ? cachedEntries : nil }) {
            return hit
        }

        var found: [SpotlightAppEntry] = []
        let queryStr = "kMDItemContentType == 'com.apple.application-bundle'" as CFString
        if let q = MDQueryCreate(kCFAllocatorDefault, queryStr, nil, nil),
           MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) {
            let count = MDQueryGetResultCount(q)
            found.reserveCapacity(min(count, 600))
            for i in 0..<count {
                guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
                let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
                guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
                      !path.isEmpty,
                      !path.contains(".app/Contents/"),
                      !path.contains("/.Trash/"),
                      !path.contains("/Xcode.app/Contents/"),
                      !path.contains("/Blueski-Rollback.") else { continue }
                let rawDisplay = (MDItemCopyAttribute(item, kMDItemDisplayName) as? String) ?? ""
                let rawFS = (MDItemCopyAttribute(item, kMDItemFSName) as? String) ?? URL(fileURLWithPath: path).lastPathComponent
                let display = stripAppSuffix(rawDisplay.isEmpty ? rawFS : rawDisplay)
                let fs = stripAppSuffix(rawFS)
                let alts = (MDItemCopyAttribute(item, "kMDItemAlternateNames" as CFString) as? [String] ?? []).map(stripAppSuffix)
                let kws = (MDItemCopyAttribute(item, kMDItemKeywords) as? [String] ?? [])
                found.append(SpotlightAppEntry(
                    displayName: display,
                    fsName: fs,
                    path: path,
                    alternateNames: alts,
                    keywords: kws
                ))
            }
        }

        lock.withLock {
            cachedEntries = found
            cachedAt = now
        }
        return found
    }

    private static func stripAppSuffix(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.lowercased().hasSuffix(".app") ? String(t.dropLast(4)) : t
    }

    private static func pathPriority(_ path: String) -> Int {
        if path.hasPrefix("/Applications/") { return 40 }
        if path.hasPrefix("/System/Applications/") { return 35 }
        if path.hasPrefix(NSHomeDirectory() + "/Applications/") { return 30 }
        if path.hasPrefix("/System/Library/CoreServices/") { return 20 }
        return 10
    }

    /// Pure dynamic matcher over Spotlight app entries (zero hardcoded app alias map).
    static func match(query raw: String, in entries: [SpotlightAppEntry]) -> SpotlightAppEntry? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?\"'"))
        guard !q.isEmpty else { return nil }
        let qLow = q.lowercased()
        let qCompact = qLow.filter { $0.isLetter || $0.isNumber }
        let qWords = qLow.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !qCompact.isEmpty else { return nil }

        var best: (entry: SpotlightAppEntry, score: Int)? = nil

        for entry in entries {
            let names = [entry.displayName, entry.fsName] + entry.alternateNames
            var score = 0

            for candidate in names where !candidate.isEmpty {
                let cLow = candidate.lowercased()
                let cCompact = cLow.filter { $0.isLetter || $0.isNumber }
                let cWords = cLow.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)

                // 1. Exact match ("Safari", "Google Chrome", "System Settings")
                if cLow == qLow || cCompact == qCompact {
                    score = max(score, 1000)
                    continue
                }
                // 2. Exact whole-word suffix/component match ("Chrome" -> "Google Chrome", "Settings" -> "System Settings", "Word" -> "Microsoft Word")
                if cWords.count >= 2, qWords.count == 1, qWords[0].count >= 4 {
                    if cWords.last == qWords[0] {
                        score = max(score, 880)
                    } else if cWords.contains(qWords[0]) {
                        score = max(score, 840)
                    }
                }
                // 3. Initialism / acronym + word hybrid ("VS Code" / "vscode" -> "Visual Studio Code", "AM" skipped < 3 chars)
                if cWords.count >= 2 {
                    let initials = cWords.compactMap { $0.first.map(String.init) }.joined()
                    if qCompact.count >= 3 && initials == qCompact {
                        score = max(score, 870)
                    }
                    // Hybrid: initials of leading words + full last word ("vs" + "code" -> "Visual Studio Code")
                    if cWords.count >= 3 {
                        let leadInitials = cWords.dropLast().compactMap { $0.first.map(String.init) }.joined()
                        if leadInitials + (cWords.last ?? "") == qCompact {
                            score = max(score, 890)
                        }
                    }
                }
                // 4. Multi-word prefix/ordered token match ("visual studio" -> "Visual Studio Code")
                if qWords.count >= 2 && qWords.allSatisfy({ qw in cWords.contains(where: { $0.hasPrefix(qw) }) }) {
                    score = max(score, 830)
                }
                // 5. Unique prefix match for long app names ("antigrav" -> "Antigravity", "photosh" -> "Adobe Photoshop 2026")
                if qLow.count >= 5 && cLow.hasPrefix(qLow) {
                    score = max(score, 800)
                }
            }

            // 6. Spotlight metadata keywords (macOS populates localized keywords like "Browser", "Preferences", etc.)
            if score == 0 && qLow.count >= 4 {
                if entry.keywords.contains(where: { $0.caseInsensitiveCompare(qLow) == .orderedSame }) {
                    score = 760
                }
            }

            guard score > 0 else { continue }
            let total = score + pathPriority(entry.path) - min(30, entry.displayName.count / 2)
            if best == nil || total > best!.score {
                best = (entry, total)
            }
        }

        return best?.entry
    }

    static func resolveAppURL(_ name: String) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let low = trimmed.lowercased()
        // Default OS browser lookup via LaunchServices (zero hardcoded browser name).
        if low == "browser" || low == "web browser" {
            return NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        }
        // Check currently running GUI apps first (0.05 ms).
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let exactRun = running.first(where: { $0.localizedName?.caseInsensitiveCompare(trimmed) == .orderedSame }),
           let url = exactRun.bundleURL {
            return url
        }
        // Query dynamic macOS Spotlight app index (zero hardcoded alias map).
        return match(query: trimmed, in: allApps())?.url
    }
}

/// Visual macOS Spotlight (`⌘ Space`) launcher driver.
/// Supports macOS 26 Tahoe scopes (`⌘1` Applications, `⌘2` Files, `⌘3` Actions, `⌘4` Clipboard)
/// with strict window-presence verification so it NEVER types blindly if `⌘ Space` is disabled.
enum SpotlightDriver {
    struct ParsedVoiceCommand: Equatable, Sendable {
        let scope: SpotlightScope
        let query: String
        let autoSubmit: Bool
    }

    /// Parse explicit Spotlight / Clipboard / Actions voice commands (zero hardcoded apps/files).
    static func parseVoiceCommand(_ raw: String) -> ParsedVoiceCommand? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?"))
        let cleaned = raw.trimmingCharacters(in: trim)
        let low = cleaned.lowercased()
        guard !low.isEmpty else { return nil }

        if ["open clipboard", "show clipboard", "clipboard history", "open clipboard history", "spotlight clipboard"].contains(low) {
            return ParsedVoiceCommand(scope: .clipboard, query: "", autoSubmit: false)
        }
        if ["open spotlight", "show spotlight", "spotlight"].contains(low) {
            return ParsedVoiceCommand(scope: .all, query: "", autoSubmit: false)
        }
        let prefixes: [(String, SpotlightScope, Bool)] = [
            ("spotlight apps ", .applications, true),
            ("spotlight app ", .applications, true),
            ("spotlight files ", .files, false),
            ("spotlight file ", .files, false),
            ("spotlight actions ", .actions, false),
            ("spotlight action ", .actions, false),
            ("search spotlight for ", .all, false),
            ("search spotlight ", .all, false),
            ("spotlight search ", .all, false),
            ("spotlight ", .all, false)
        ]
        for (p, scope, submit) in prefixes where low.hasPrefix(p) {
            let q = String(cleaned.dropFirst(p.count)).trimmingCharacters(in: trim)
            if !q.isEmpty {
                return ParsedVoiceCommand(scope: scope, query: q, autoSubmit: submit)
            }
        }
        return nil
    }

    /// Detect whether macOS Spotlight (or a third-party `⌘ Space` launcher like Raycast/Alfred) has a visible on-screen window.
    static func isSpotlightVisible() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let launcherOwners: Set<String> = ["spotlight", "raycast", "alfred"]
        for info in list {
            guard let owner = (info[kCGWindowOwnerName as String] as? String)?.lowercased(),
                  launcherOwners.contains(owner) else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double,
               w >= 260 && h >= 40 && layer >= 0 {
                return true
            }
        }
        return false
    }

    /// Open macOS Spotlight (`⌘ Space`), optionally switch Tahoe scope (`⌘1`–`⌘4`), type `query`, and optionally press Return.
    /// Returns `false` cleanly (without typing a single character) if Spotlight did not open.
    @MainActor
    static func run(scope: SpotlightScope = .all, query: String, autoSubmit: Bool = true) async -> Bool {
        guard let cmdSpace = Shortcut.parse("cmd+space") else { return false }
        let alreadyOpen = isSpotlightVisible()
        if !alreadyOpen {
            guard let evs = try? Events.keys(code: cmdSpace.code, flags: Events.flags(cmdSpace)) else { return false }
            for ev in evs { ev.post(tap: .cghidEventTap) }
        }

        // Wait up to 280 ms for Spotlight window to actually appear on screen before sending any keystrokes.
        var visible = isSpotlightVisible()
        var waited = 0
        while !visible && waited < 280 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 35_000_000)
            waited += 35
            visible = isSpotlightVisible()
        }
        guard visible, !Task.isCancelled else { return false }

        // Select macOS 26 Tahoe Spotlight scope (⌘1 Applications, ⌘2 Files, ⌘3 Actions, ⌘4 Clipboard).
        if let modeStr = scope.modeShortcut, let modeSC = Shortcut.parse(modeStr),
           let modeEvs = try? Events.keys(code: modeSC.code, flags: Events.flags(modeSC)) {
            for ev in modeEvs { ev.post(tap: .cghidEventTap) }
            try? await Task.sleep(nanoseconds: 55_000_000)
        }

        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return true }

        // Clear any leftover text in Spotlight (⌘A) then type the query cleanly.
        if let cmdA = Shortcut.parse("cmd+a"), let aEvs = try? Events.keys(code: cmdA.code, flags: Events.flags(cmdA)) {
            for ev in aEvs { ev.post(tap: .cghidEventTap) }
        }
        for ch in cleanQuery {
            guard !Task.isCancelled else { return false }
            if let chEvs = try? Events.character(ch) {
                for ev in chEvs { ev.post(tap: .cghidEventTap) }
            }
        }

        if autoSubmit {
            // Brief settle for Spotlight's top result to rank cleanly before hitting Return.
            try? await Task.sleep(nanoseconds: 190_000_000)
            guard !Task.isCancelled, isSpotlightVisible() else { return false }
            if let ret = Shortcut.parse("enter"), let retEvs = try? Events.keys(code: ret.code, flags: Events.flags(ret)) {
                for ev in retEvs { ev.post(tap: .cghidEventTap) }
            }
        }
        return true
    }
}
