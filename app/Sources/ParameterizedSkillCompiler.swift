import Foundation

/// One semantic, pixel-independent step captured from a verified execution trace.
/// May contain structural slot placeholders (`{{slot_0}}`, `{{slot_1}}`, ...) substituted at replay time.
struct CompiledSkillStep: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case open
        case visit
        case clickLabel
        case typeInto
        case type
        case menu
        case key
        case scroll
        case spotlight
        case awaitSettle
    }

    let kind: Kind
    /// Primary semantic target (app name, HTTPS URL, button/link label, input field label, menu title, chord, scroll arg, or spotlight scope).
    let target: String
    /// Optional secondary payload (text to type into `target`, spotlight query, or settle ms).
    let value: String

    init(kind: Kind, target: String, value: String = "") {
        self.kind = kind
        self.target = target
        self.value = value
    }

    /// Instantiate this step with concrete slot bindings (`["{{slot_0}}": "swift concurrency"]`).
    func instantiate(bindings: [String: String]) -> CompiledSkillStep {
        var t = target
        var v = value
        for (placeholder, replacement) in bindings {
            t = t.replacingOccurrences(of: placeholder, with: replacement)
            v = v.replacingOccurrences(of: placeholder, with: replacement)
        }
        return CompiledSkillStep(kind: kind, target: t, value: v)
    }
}

/// A compiled parameterized procedural skill distilled automatically from a verified run.
/// Zero hardcoded apps, websites, or verb tables — slots are discovered purely by aligning
/// literal spans shared between the user's request and the executed semantic trace.
struct CompiledSkill: Codable, Equatable, Identifiable, Sendable {
    let id: String
    /// Frontmost app when invoked (empty string means app-independent skill, e.g. starts with `open`/`visit`/`spotlight`).
    let app: String
    /// Browser host when invoked (empty string if native app or host-independent).
    let host: String
    /// Canonical token pattern with `{{slot_0}}`, `{{slot_1}}`, ... placeholders interleaved with literal anchor tokens.
    let patternTokens: [String]
    let slotCount: Int
    let steps: [CompiledSkillStep]
    let exampleIntent: String
    var hits: Int
    var consecutiveFailures: Int
    var createdAt: TimeInterval
    var lastUsed: TimeInterval

    init(
        id: String = UUID().uuidString,
        app: String,
        host: String,
        patternTokens: [String],
        slotCount: Int,
        steps: [CompiledSkillStep],
        exampleIntent: String,
        hits: Int = 1,
        consecutiveFailures: Int = 0,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        lastUsed: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.app = app
        self.host = host
        self.patternTokens = patternTokens
        self.slotCount = slotCount
        self.steps = steps
        self.exampleIntent = exampleIntent
        self.hits = hits
        self.consecutiveFailures = consecutiveFailures
        self.createdAt = createdAt
        self.lastUsed = lastUsed
    }
}

/// Concrete match returned when a new user request matches a compiled parameterized skill.
struct SkillMatch: Equatable, Sendable {
    let skill: CompiledSkill
    let bindings: [String: String]
    let instantiatedSteps: [CompiledSkillStep]
}

/// Zero-hardcoding Parameterized Skill Compiler & Local OS-Speed Cache.
/// Learns generalizable multi-step workflows from verified runs by structurally aligning request spans
/// with executed semantic arguments, lifting shared spans into `{{slot_N}}` variables, and replaying
/// bound steps locally via live AX/OCR/Menu/Spotlight grounding (~40 ms/step, $0 tokens).
final class ParameterizedSkillCompiler: @unchecked Sendable {
    static let shared = ParameterizedSkillCompiler()

    private let lock = NSLock()
    private let fileURL: URL
    private let ttlSeconds: TimeInterval
    private var skills: [CompiledSkill] = []
    private var _enabledOverride: Bool? = nil

    static let maxSteps = 8
    static let maxSlots = 3
    static let maxSlotWords = 12
    static let maxStoredSkills = 120
    static let maxConsecutiveFailures = 2

    /// Polite filler tokens stripped only from pattern anchors (never from captured slot values!).
    private static let politeFillers: Set<String> = [
        "please", "can", "could", "would", "you", "hey", "blueski", "just", "now"
    ]

    init(storagePath: String? = nil, ttlSeconds: TimeInterval = 30 * 24 * 3600) {
        self.ttlSeconds = ttlSeconds
        if let storagePath {
            self.fileURL = URL(fileURLWithPath: storagePath)
            self._enabledOverride = true
        } else {
            let dir = NSHomeDirectory() + "/Library/Application Support/Blueski"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            self.fileURL = URL(fileURLWithPath: dir + "/compiled_skills.json")
        }
        load()
    }

    var isEnabled: Bool {
        get {
            if let ov = lock.withLock({ _enabledOverride }) { return ov }
            if UserDefaults.standard.object(forKey: "reflexLearningEnabled") == nil { return true }
            return UserDefaults.standard.bool(forKey: "reflexLearningEnabled")
        }
        set {
            if lock.withLock({ _enabledOverride != nil }) {
                lock.withLock { _enabledOverride = newValue }
            } else {
                UserDefaults.standard.set(newValue, forKey: "reflexLearningEnabled")
            }
        }
    }

    // MARK: - Pure Structural Tokenization & Slot Discovery

    struct WordToken: Equatable {
        let raw: String
        let lower: String
    }

    static func tokenizePreservingCase(_ text: String) -> [WordToken] {
        text.split(whereSeparator: \.isWhitespace).compactMap { sub in
            let trimmed = String(sub).trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "._-+/:@")))
            guard !trimmed.isEmpty else { return nil }
            return WordToken(raw: trimmed, lower: trimmed.lowercased())
        }
    }

    static func stripLeadingPoliteFillers(_ tokens: [WordToken]) -> [WordToken] {
        var idx = 0
        while idx < tokens.count && politeFillers.contains(tokens[idx].lower) {
            idx += 1
        }
        let sliced = Array(tokens.dropFirst(idx))
        return sliced.isEmpty ? tokens : sliced
    }

    static func isPlaceholder(_ token: String) -> Bool {
        token.hasPrefix("{{slot_") && token.hasSuffix("}}")
    }

    /// Structurally compile `(intent, steps)` into a parameterized `CompiledSkill` by discovering
    /// exact contiguous spans shared between `intent` and executed step arguments (`target` / `value`).
    /// Returns `nil` if no safe parameterizable slot exists, no literal anchor remains, or safety checks fail.
    static func compile(
        intent rawIntent: String,
        app: String,
        host: String,
        steps: [CompiledSkillStep],
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> CompiledSkill? {
        let trimmedIntent = rawIntent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedIntent.count >= 4, !steps.isEmpty, steps.count <= maxSteps else { return nil }
        guard !ReflexEngine.containsSensitiveText(trimmedIntent) else { return nil }

        // Strict safety validation on every recorded step before compilation.
        for s in steps {
            guard isStepSafeToCompile(s) else { return nil }
        }

        let intentTokens = stripLeadingPoliteFillers(tokenizePreservingCase(trimmedIntent))
        guard intentTokens.count >= 2 else { return nil }

        // Collect candidate dynamic argument strings from executed steps.
        var candidateValues: [String] = []
        for s in steps {
            switch s.kind {
            case .open, .clickLabel, .menu:
                if s.target.count >= 2 { candidateValues.append(s.target) }
            case .type:
                if s.target.count >= 2 { candidateValues.append(s.target) }
                if s.value.count >= 2 { candidateValues.append(s.value) }
            case .typeInto:
                // Only lift the typed payload (`value`), keeping the UI field label (`target`) as a structural anchor.
                if s.value.count >= 2 { candidateValues.append(s.value) }
            case .spotlight:
                if s.value.count >= 2 { candidateValues.append(s.value) }
            case .visit:
                // Only lift a URL host/path segment if the user literally spoke that exact string.
                if s.target.count >= 4 { candidateValues.append(s.target) }
            case .key, .scroll, .awaitSettle:
                break
            }
        }

        // Deduplicate & sort longest-first so multi-word spans ("rust async") become a single slot.
        var uniqueCandidates: [(raw: String, tokens: [String])] = []
        var seenLow: Set<String> = []
        for cand in candidateValues {
            let toks = tokenizePreservingCase(cand).map(\.lower)
            guard !toks.isEmpty, toks.count <= maxSlotWords else { continue }
            let key = toks.joined(separator: " ")
            guard !seenLow.contains(key) else { continue }
            seenLow.insert(key)
            uniqueCandidates.append((cand, toks))
        }
        uniqueCandidates.sort {
            if $0.tokens.count != $1.tokens.count { return $0.tokens.count > $1.tokens.count }
            return $0.raw.count > $1.raw.count
        }

        // Align candidate spans onto contiguous ranges in `intentTokens` without overlapping.
        // Index 0 is reserved as the leading command anchor so verbs ("search", "message", "launch") are never wildcarded.
        let pattern = intentTokens.map(\.lower)
        var consumed = [Bool](repeating: false, count: pattern.count)
        consumed[0] = true
        struct DiscoveredSlot {
            let range: Range<Int>
            let rawLower: String
            let rawJoined: String
        }
        var foundSlots: [DiscoveredSlot] = []

        for cand in uniqueCandidates {
            guard foundSlots.count < maxSlots else { break }
            let n = cand.tokens.count
            guard n <= pattern.count - 1 else { continue }
            for start in 1...(pattern.count - n) {
                let end = start + n
                if (start..<end).contains(where: { consumed[$0] }) { continue }
                if Array(pattern[start..<end]) == cand.tokens {
                    for i in start..<end { consumed[i] = true }
                    foundSlots.append(DiscoveredSlot(
                        range: start..<end,
                        rawLower: cand.tokens.joined(separator: " "),
                        rawJoined: cand.raw
                    ))
                    break
                }
            }
        }

        guard !foundSlots.isEmpty else { return nil }

        // Sort discovered slots left-to-right so `{{slot_0}}`, `{{slot_1}}` match natural reading order.
        foundSlots.sort { $0.range.lowerBound < $1.range.lowerBound }

        var compiledPattern: [String] = []
        var cursor = 0
        var slotReplacements: [(needle: String, placeholder: String)] = []
        for (slotIdx, slot) in foundSlots.enumerated() {
            while cursor < slot.range.lowerBound {
                compiledPattern.append(pattern[cursor])
                cursor += 1
            }
            let placeholder = "{{slot_\(slotIdx)}}"
            compiledPattern.append(placeholder)
            cursor = slot.range.upperBound
            slotReplacements.append((slot.rawJoined, placeholder))
            if slot.rawLower != slot.rawJoined.lowercased() {
                slotReplacements.append((slot.rawLower, placeholder))
            }
        }
        while cursor < pattern.count {
            compiledPattern.append(pattern[cursor])
            cursor += 1
        }

        // Require at least 1 literal anchor token (never compile a pure wildcard `["{{slot_0}}"]`)
        // AND reject adjacent unseparated slots (`["{{slot_0}}", "{{slot_1}}"]`) which are ambiguous.
        let literalCount = compiledPattern.filter { !isPlaceholder($0) }.count
        guard literalCount >= 1 else { return nil }
        for i in 0..<(compiledPattern.count - 1) {
            if isPlaceholder(compiledPattern[i]) && isPlaceholder(compiledPattern[i + 1]) {
                return nil
            }
        }

        // Lift matched spans inside steps into their `{{slot_k}}` placeholders (case-insensitive whole-phrase).
        var parameterizedSteps: [CompiledSkillStep] = []
        var anyStepParameterized = false
        for s in steps {
            var newTarget = s.target
            var newValue = s.value
            for (needle, placeholder) in slotReplacements {
                if let replacedT = replaceCaseInsensitiveWhole(in: newTarget, needle: needle, with: placeholder) {
                    newTarget = replacedT
                    anyStepParameterized = true
                }
                if let replacedV = replaceCaseInsensitiveWhole(in: newValue, needle: needle, with: placeholder) {
                    newValue = replacedV
                    anyStepParameterized = true
                }
            }
            parameterizedSteps.append(CompiledSkillStep(kind: s.kind, target: newTarget, value: newValue))
        }
        guard anyStepParameterized else { return nil }

        // Skills starting with a global launcher (`open`, `visit`, `spotlight`) are app-independent!
        let isGlobalStarter: Bool = {
            guard let first = parameterizedSteps.first else { return false }
            return first.kind == .open || first.kind == .visit || first.kind == .spotlight
        }()

        return CompiledSkill(
            app: isGlobalStarter ? "" : app.lowercased(),
            host: isGlobalStarter ? "" : host.lowercased(),
            patternTokens: compiledPattern,
            slotCount: foundSlots.count,
            steps: parameterizedSteps,
            exampleIntent: trimmedIntent,
            hits: 1,
            consecutiveFailures: 0,
            createdAt: now,
            lastUsed: now
        )
    }

    private static func replaceCaseInsensitiveWhole(in text: String, needle: String, with replacement: String) -> String? {
        guard !text.isEmpty, !needle.isEmpty else { return nil }
        if text.caseInsensitiveCompare(needle) == .orderedSame {
            return replacement
        }
        guard let range = text.range(of: needle, options: [.caseInsensitive]) else { return nil }
        let beforeOK = range.lowerBound == text.startIndex || !(text[text.index(before: range.lowerBound)].isLetter || text[text.index(before: range.lowerBound)].isNumber)
        let afterOK = range.upperBound == text.endIndex || !(text[range.upperBound].isLetter || text[range.upperBound].isNumber)
        guard beforeOK && afterOK else { return nil }
        return text.replacingCharacters(in: range, with: replacement)
    }

    private static func isStepSafeToCompile(_ step: CompiledSkillStep) -> Bool {
        if ReflexEngine.containsSensitiveText(step.target) || ReflexEngine.containsSensitiveText(step.value) {
            return false
        }
        switch step.kind {
        case .clickLabel, .menu:
            return !SafetyGuard.isRiskyLabel(step.target)
        case .visit:
            if isPlaceholder(step.target) { return false }
            guard let u = URL(string: step.target), !SafetyGuard.isRiskyURL(u) else { return false }
            return true
        case .key:
            guard let sc = Shortcut.parse(step.target), !SafetyGuard.isRiskyShortcut(sc, profile: .strict) else { return false }
            return true
        case .typeInto:
            return !SafetyGuard.isRiskyLabel(step.target)
        case .open, .type, .scroll, .spotlight, .awaitSettle:
            return true
        }
    }

    /// Validate bound steps before OS-speed replay so a newly substituted slot can NEVER bypass `SafetyGuard`.
    static func areBoundStepsSafe(_ steps: [CompiledSkillStep]) -> Bool {
        for s in steps {
            switch s.kind {
            case .clickLabel, .menu:
                if SafetyGuard.isRiskyLabel(s.target) { return false }
            case .visit:
                guard let u = Visit.validateHTTPS(s.target), !SafetyGuard.isRiskyURL(u) else { return false }
            case .key:
                guard let sc = Shortcut.parse(s.target), !SafetyGuard.isRiskyShortcut(sc, profile: .strict) else { return false }
            case .open:
                if s.target.isEmpty || s.target.count > 80 || s.target.contains("/") || s.target.contains(":") { return false }
            case .type:
                if s.target.isEmpty || s.target.count > 1200 { return false }
            case .typeInto:
                if s.target.isEmpty || s.value.isEmpty || s.value.count > 1200 || SafetyGuard.isRiskyLabel(s.target) { return false }
            case .spotlight, .scroll, .awaitSettle:
                break
            }
        }
        return true
    }

    /// Match `patternTokens` (containing `{{slot_k}}` placeholders) against tokenized user input,
    /// returning original-case slot bindings if every literal anchor aligns cleanly.
    static func matchPattern(_ patternTokens: [String], against queryTokens: [WordToken]) -> [String: String]? {
        guard !patternTokens.isEmpty, queryTokens.count >= patternTokens.count else { return nil }
        var bindings: [String: String] = [:]

        func dfs(_ pIdx: Int, _ qIdx: Int) -> Bool {
            if pIdx == patternTokens.count {
                return qIdx == queryTokens.count
            }
            let pat = patternTokens[pIdx]
            if isPlaceholder(pat) {
                let remainingPatternCount = patternTokens.count - pIdx - 1
                let maxEnd = min(queryTokens.count - remainingPatternCount, qIdx + maxSlotWords)
                guard maxEnd >= qIdx + 1 else { return false }
                // Try shortest non-empty capture first so later literal anchors stay exact.
                for end in (qIdx + 1)...maxEnd {
                    let captured = queryTokens[qIdx..<end].map(\.raw).joined(separator: " ")
                    let prev = bindings[pat]
                    if let prev, prev.caseInsensitiveCompare(captured) != .orderedSame {
                        continue
                    }
                    bindings[pat] = captured
                    if dfs(pIdx + 1, end) { return true }
                    if prev == nil { bindings.removeValue(forKey: pat) }
                }
                return false
            } else {
                guard qIdx < queryTokens.count, queryTokens[qIdx].lower == pat else { return false }
                return dfs(pIdx + 1, qIdx + 1)
            }
        }

        return dfs(0, 0) ? bindings : nil
    }

    // MARK: - Store Persistence, Learning, Matching & Self-Healing Eviction

    @discardableResult
    func learn(
        intent rawIntent: String,
        app: String,
        host: String,
        steps: [CompiledSkillStep],
        verified: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> CompiledSkill? {
        guard isEnabled, verified else { return nil }
        guard let compiled = Self.compile(intent: rawIntent, app: app, host: host, steps: steps, now: now) else {
            return nil
        }
        return lock.withLock {
            _ = pruneLocked(now: now)
            if let idx = skills.firstIndex(where: {
                $0.app == compiled.app && $0.host == compiled.host && $0.patternTokens == compiled.patternTokens
            }) {
                var updated = compiled
                updated.hits = skills[idx].hits + 1
                updated.consecutiveFailures = 0
                updated.createdAt = skills[idx].createdAt
                skills[idx] = updated
                persistLocked()
                return updated
            }
            skills.append(compiled)
            if skills.count > Self.maxStoredSkills {
                skills.sort { $0.lastUsed > $1.lastUsed }
                skills = Array(skills.prefix(Self.maxStoredSkills))
            }
            persistLocked()
            return compiled
        }
    }

    /// Match a new request against compiled parameterized skills (<1 ms, $0 tokens).
    /// Prefers app+host-specific matches first, then global app-independent skills.
    func match(
        intent rawIntent: String,
        app: String,
        host: String,
        now: TimeInterval = Date().timeIntervalSince1970,
        recordHit: Bool = true
    ) -> SkillMatch? {
        guard isEnabled else { return nil }
        let queryTokens = Self.stripLeadingPoliteFillers(Self.tokenizePreservingCase(rawIntent))
        guard queryTokens.count >= 2 else { return nil }
        let appLow = app.lowercased()
        let hostLow = host.lowercased()

        return lock.withLock {
            let pruned = recordHit ? pruneLocked(now: now) : false
            // Sort candidates: exact (app, host) > exact app > global, then highest anchor specificity.
            let rankedIndices = skills.indices.sorted { lhs, rhs in
                let a = skills[lhs], b = skills[rhs]
                let aScope = (a.app == appLow && a.host == hostLow && !a.app.isEmpty) ? 3 : ((a.app == appLow && !a.app.isEmpty) ? 2 : (a.app.isEmpty ? 1 : 0))
                let bScope = (b.app == appLow && b.host == hostLow && !b.app.isEmpty) ? 3 : ((b.app == appLow && !b.app.isEmpty) ? 2 : (b.app.isEmpty ? 1 : 0))
                if aScope != bScope { return aScope > bScope }
                let aLiterals = a.patternTokens.filter { !Self.isPlaceholder($0) }.count
                let bLiterals = b.patternTokens.filter { !Self.isPlaceholder($0) }.count
                if aLiterals != bLiterals { return aLiterals > bLiterals }
                return a.hits > b.hits
            }

            for idx in rankedIndices {
                let sk = skills[idx]
                if now - sk.lastUsed > ttlSeconds { continue }
                let scopeOK = sk.app.isEmpty || (sk.app == appLow && (sk.host.isEmpty || sk.host == hostLow))
                guard scopeOK else { continue }
                guard let bindings = Self.matchPattern(sk.patternTokens, against: queryTokens) else { continue }
                let instantiated = sk.steps.map { $0.instantiate(bindings: bindings) }
                guard Self.areBoundStepsSafe(instantiated) else { continue }
                if recordHit {
                    skills[idx].hits += 1
                    skills[idx].lastUsed = now
                    skills[idx].consecutiveFailures = 0
                    persistLocked()
                }
                return SkillMatch(skill: skills[idx], bindings: bindings, instantiatedSteps: instantiated)
            }
            if pruned { persistLocked() }
            return nil
        }
    }

    /// Record a replay failure — auto-evicts brittle skills after `maxConsecutiveFailures` so they self-heal cleanly.
    func recordFailure(id: String) {
        lock.withLock {
            guard let idx = skills.firstIndex(where: { $0.id == id }) else { return }
            skills[idx].consecutiveFailures += 1
            if skills[idx].consecutiveFailures >= Self.maxConsecutiveFailures {
                skills.remove(at: idx)
            }
            persistLocked()
        }
    }

    func allSkills() -> [CompiledSkill] {
        lock.withLock { skills }
    }

    func forget(id: String) {
        lock.withLock {
            skills.removeAll { $0.id == id }
            persistLocked()
        }
    }

    func clearAll() {
        lock.withLock {
            skills.removeAll()
            persistLocked()
        }
    }

    private func pruneLocked(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let before = skills.count
        skills.removeAll {
            (now - $0.lastUsed) > ttlSeconds
                || $0.consecutiveFailures >= Self.maxConsecutiveFailures
                || ReflexEngine.containsSensitiveText($0.exampleIntent)
        }
        return skills.count != before
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([CompiledSkill].self, from: data) else { return }
        lock.withLock {
            skills = decoded
            if pruneLocked() { persistLocked() }
        }
    }

    private func persistLocked() {
        if skills.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(skills) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
