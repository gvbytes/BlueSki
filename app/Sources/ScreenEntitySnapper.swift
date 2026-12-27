import Foundation

// <2 ms deterministic post-ASR phonetic & fuzzy screen entity snapper.

/// Snaps misheard speech-recognition tokens against live visible screen labels (AX buttons, links,
/// window titles, and browser tabs) without ever altering protected command verbs or everyday English words.
enum ScreenEntitySnapper {
    struct Replacement: Equatable, Sendable {
        let from: String
        let to: String
    }

    struct Result: Equatable, Sendable {
        let text: String
        let replacements: [Replacement]
        var didSnap: Bool { !replacements.isEmpty }
    }

    private static let protectedWords: Set<String> = [
        "open", "close", "click", "press", "tap", "hit", "push", "check", "uncheck", "toggle",
        "select", "highlight", "focus", "switch", "show", "hide", "scroll", "swipe", "drag", "drop",
        "type", "write", "dictate", "say", "tell", "ask", "search", "find", "look", "go", "navigate",
        "play", "pause", "resume", "stop", "wait", "cancel", "abort", "undo", "redo", "back", "forward",
        "next", "previous", "prev", "first", "second", "third", "last", "top", "bottom", "left", "right",
        "up", "down", "new", "tab", "tabs", "window", "windows", "app", "page", "site", "link", "button",
        "save", "run", "start", "quit", "exit", "kill", "sleep", "wake", "mute", "unmute", "louder", "quieter",
        "copy", "paste", "cut", "delete", "remove", "erase", "clear", "change", "replace", "insert", "add",
        "put", "before", "after", "send", "reply", "email", "mail", "message", "call", "text",
        "read", "edit", "view", "help", "home", "file", "folder", "move", "make", "take", "give", "keep",
        "turn", "set", "get", "let", "use", "try", "see", "know", "want", "need", "like", "just", "only",
        "also", "even", "well", "good", "great", "nice", "fine", "sure", "okay", "yeah", "yes", "no", "not",
        "please", "thanks", "thank", "sorry", "hello", "hey", "hi", "bye",
        "the", "and", "then", "that", "this", "these", "those", "with", "from", "into", "onto", "over",
        "under", "about", "for", "to", "in", "on", "at", "of", "by", "as", "or", "if", "so", "but", "yet",
        "my", "your", "our", "his", "her", "its", "their", "me", "you", "him", "them", "us", "we", "they",
        "is", "are", "was", "were", "be", "been", "being", "have", "has", "had", "do", "does", "did",
        "will", "would", "can", "could", "should", "may", "might", "must",
        "what", "where", "when", "who", "why", "how", "which", "here", "there", "now", "all", "some",
        "skill", "skills", "routine", "watch", "watcher", "watchers", "morning", "setup", "build"
    ]

    /// Extract clean, deduplicated 1–3 word visible entity labels from live AX controls & window title.
    static func extractEntities(
        axLabels: [String],
        windowTitle: String? = nil,
        extraNames: [String] = [],
        maxEntities: Int = 80
    ) -> [String] {
        guard maxEntities > 0 else { return [] }
        var seen: Set<String> = []
        var out: [String] = []

        func add(_ raw: String, requireDistinctive: Bool = false) {
            guard out.count < maxEntities else { return }
            let redacted = SecretRedactor.redact(raw)
            let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "•·|—–-:,;()[]{}\"'"))
            let cleaned = redacted.trimmingCharacters(in: trimSet)
            guard cleaned.count >= 3, cleaned.count <= 36 else { return }
            let low = cleaned.lowercased()
            if low.contains("redacted") || low.contains("password") { return }
            let words = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty, words.count <= 3 else { return }
            guard cleaned.filter(\.isLetter).count >= 3 else { return }
            if words.count == 1 {
                let single = words[0].lowercased()
                if protectedWords.contains(single) { return }
                if requireDistinctive {
                    let upper = words[0].first?.isUppercase == true
                    let camel = words[0].dropFirst().contains(where: \.isUppercase)
                    guard upper || camel || words[0].count >= 6 else { return }
                }
            }
            if seen.insert(low).inserted {
                out.append(cleaned)
            }
        }

        for label in axLabels {
            add(label)
            let parts = label.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }).map(String.init)
            if parts.count > 3 {
                for p in parts { add(p, requireDistinctive: true) }
            }
        }
        if let wt = windowTitle, !wt.isEmpty {
            let segs = wt.replacingOccurrences(of: " — ", with: "\n")
                .replacingOccurrences(of: " - ", with: "\n")
                .replacingOccurrences(of: " | ", with: "\n")
                .split(separator: "\n").map(String.init)
            for s in segs { add(s, requireDistinctive: true) }
        }
        for name in extraNames {
            add(name)
        }
        return out
    }

    /// Lightweight deterministic Metaphone-inspired English phonetic key (~5 µs).
    static func phoneticKey(_ raw: String) -> String {
        let chars = Array(raw.lowercased().filter(\.isLetter))
        guard !chars.isEmpty else { return "" }
        var out: [Character] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if i == 0 && ((c == "k" && next == "n") || (c == "w" && next == "r") || (c == "p" && next == "s")) {
                i += 1
                continue
            }
            let emitted: Character?
            switch c {
            case "a", "e", "i", "o", "u", "y":
                emitted = (i == 0) ? "a" : nil
                i += 1
            case "p":
                if next == "h" { emitted = "f"; i += 2 } else { emitted = "p"; i += 1 }
            case "c":
                if next == "h" { emitted = "x"; i += 2 }
                else if next == "e" || next == "i" || next == "y" { emitted = "s"; i += 1 }
                else if next == "k" { emitted = "k"; i += 2 }
                else { emitted = "k"; i += 1 }
            case "s":
                if next == "h" { emitted = "x"; i += 2 } else { emitted = "s"; i += 1 }
            case "t":
                if next == "h" { emitted = "0"; i += 2 } else { emitted = "t"; i += 1 }
            case "g":
                if next == "h" { emitted = nil; i += 2 }
                else if next == "e" || next == "i" || next == "y" { emitted = "j"; i += 1 }
                else { emitted = "k"; i += 1 }
            case "q": emitted = "k"; i += 1
            case "v": emitted = "f"; i += 1
            case "w", "h": emitted = nil; i += 1
            case "x": emitted = "s"; i += 1
            case "z": emitted = "s"; i += 1
            default: emitted = c; i += 1
            }
            if let e = emitted, out.last != e {
                out.append(e)
            }
        }
        return String(out)
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let ac = Array(a), bc = Array(b)
        if ac.isEmpty { return bc.count }
        if bc.isEmpty { return ac.count }
        var prev = Array(0...bc.count)
        var curr = Array(repeating: 0, count: bc.count + 1)
        for (i, ca) in ac.enumerated() {
            curr[0] = i + 1
            for (j, cb) in bc.enumerated() {
                let cost = ca == cb ? 0 : 1
                curr[j + 1] = min(prev[j + 1] + 1, min(curr[j] + 1, prev[j] + cost))
            }
            swap(&prev, &curr)
        }
        return prev[bc.count]
    }

    /// Snap misheard tokens (1-word or joined 2-word mis-splits like "get hub" -> "GitHub") to live entities.
    static func snap(_ transcript: String, entities: [String]) -> Result {
        guard !transcript.isEmpty, !entities.isEmpty else {
            return Result(text: transcript, replacements: [])
        }
        let tokens = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return Result(text: transcript, replacements: []) }

        struct Candidate {
            let label: String
            let compact: String
            let phonetic: String
        }
        let cands: [Candidate] = entities.compactMap { e in
            let compact = e.lowercased().filter { $0.isLetter || $0.isNumber }
            guard compact.count >= 4 else { return nil }
            let pk = phoneticKey(compact)
            guard pk.count >= 2 else { return nil }
            return Candidate(label: e, compact: compact, phonetic: pk)
        }
        guard !cands.isEmpty else { return Result(text: transcript, replacements: []) }

        var outTokens: [String] = []
        var replacements: [Replacement] = []
        var i = 0

        func bestMatch(for compact: String, wordCount: Int, strict: Bool = false) -> Candidate? {
            guard compact.count >= 4 else { return nil }
            let pk = phoneticKey(compact)
            var best: (Candidate, Int)? = nil
            for c in cands {
                if c.compact == compact {
                    return wordCount > 1 || c.label != compact ? c : nil
                }
                let dist = editDistance(compact, c.compact)
                if strict {
                    if pk == c.phonetic && dist <= 1 && abs(compact.count - c.compact.count) <= 1 {
                        if best == nil || dist < best!.1 {
                            best = (c, dist)
                        }
                    }
                    continue
                }
                let maxEdit = compact.count >= 7 ? 2 : 1
                let phoneticHit = (pk == c.phonetic && abs(compact.count - c.compact.count) <= 2 && dist <= max(2, maxEdit))
                if dist <= maxEdit || phoneticHit {
                    let score = dist * 2 - (phoneticHit ? 1 : 0)
                    if best == nil || score < best!.1 {
                        best = (c, score)
                    }
                }
            }
            return best?.0
        }

        while i < tokens.count {
            let raw1 = tokens[i]
            let low1 = raw1.lowercased().trimmingCharacters(in: .punctuationCharacters)

            // Try joining 2 adjacent tokens (e.g. "super base" -> "Supabase", "play wright" -> "Playwright", "get hub" -> "GitHub").
            // Never join two protected words; if one word is protected, require strict exact/1-edit phonetic match.
            if i + 1 < tokens.count {
                let raw2 = tokens[i + 1]
                let low2 = raw2.lowercased().trimmingCharacters(in: .punctuationCharacters)
                let p1 = protectedWords.contains(low1)
                let p2 = protectedWords.contains(low2)
                if !(p1 && p2) {
                    let joined = (low1 + low2).filter { $0.isLetter || $0.isNumber }
                    if let hit = bestMatch(for: joined, wordCount: 2, strict: p1 || p2) {
                        let phrase = "\(raw1) \(raw2)"
                        if phrase.lowercased() != hit.label.lowercased() {
                            replacements.append(Replacement(from: phrase, to: hit.label))
                        }
                        outTokens.append(hit.label)
                        i += 2
                        continue
                    }
                }
            }

            if !protectedWords.contains(low1) && low1.count >= 4 {
                let compact = low1.filter { $0.isLetter || $0.isNumber }
                if let hit = bestMatch(for: compact, wordCount: 1) {
                    if low1 != hit.label.lowercased() {
                        replacements.append(Replacement(from: raw1, to: hit.label))
                        outTokens.append(hit.label)
                        i += 1
                        continue
                    }
                }
            }

            outTokens.append(raw1)
            i += 1
        }

        return Result(text: outTokens.joined(separator: " "), replacements: replacements)
    }
}
