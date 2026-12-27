import Foundation

// Voice-taught skills & "when I say X, do Y" local shortcuts.

/// Natural-language intent for teaching, listing, running, or deleting reusable local voice skills.
/// Persists directly into BlueSki's existing `RoutineStore` ($0 local execution, full safety gate).
enum VoiceSkillIntent: Equatable, Sendable {
    /// "when I say good morning, open Mail then open Calendar" or "make a skill called X: step1 then step2"
    case define(name: String, steps: [String])
    /// "save that as a skill called morning setup"
    case saveRecent(name: String)
    /// "list my skills" / "what skills do I have"
    case list
    /// "delete skill morning setup" / "forget skill good morning"
    case delete(name: String)
}

enum VoiceSkillParser {
    static func parse(_ raw: String) -> VoiceSkillIntent? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?"))
        let cleaned = raw.trimmingCharacters(in: trim)
        let low = cleaned.lowercased()
        guard !low.isEmpty else { return nil }

        // 1. List skills
        let listPhrases: Set<String> = [
            "list skills", "list my skills", "show skills", "show my skills",
            "what skills do i have", "what are my skills", "list routines", "show my routines"
        ]
        if listPhrases.contains(low) {
            return .list
        }

        // 2. Delete / forget skill
        for prefix in ["delete skill ", "remove skill ", "forget skill ", "delete routine ", "forget routine "] {
            if low.hasPrefix(prefix) {
                let name = cleanSkillName(String(cleaned.dropFirst(prefix.count)))
                if !name.isEmpty { return .delete(name: name) }
            }
        }

        // 3. "When I say <trigger>, <step1> then <step2>"
        for lead in ["when i say ", "whenever i say "] where low.hasPrefix(lead) {
            let body = String(cleaned.dropFirst(lead.count)).trimmingCharacters(in: trim)
            let splitters = [",", ":", " please ", " do ", " run ", " -> "]
            for sep in splitters {
                if let range = body.range(of: sep, options: .caseInsensitive) {
                    let trigger = cleanSkillName(String(body[..<range.lowerBound]))
                    let actionText = String(body[range.upperBound...]).trimmingCharacters(in: trim)
                    let steps = splitSteps(actionText)
                    if !trigger.isEmpty, !steps.isEmpty {
                        return .define(name: trigger, steps: steps)
                    }
                }
            }
        }

        // 4. "Make/create a skill called <name>: <step1> then <step2>"
        for lead in ["make a skill called ", "create a skill called ", "add a skill called ", "define a skill called ", "make skill "] {
            if low.hasPrefix(lead) {
                let rest = String(cleaned.dropFirst(lead.count)).trimmingCharacters(in: trim)
                for sep in [":", " to ", " that ", " — ", " - "] {
                    if let r = rest.range(of: sep, options: .caseInsensitive) {
                        let name = cleanSkillName(String(rest[..<r.lowerBound]))
                        let steps = splitSteps(String(rest[r.upperBound...]))
                        if !name.isEmpty, !steps.isEmpty {
                            return .define(name: name, steps: steps)
                        }
                    }
                }
            }
        }

        // 5. "Save that / this / what we just did as a skill called <name>"
        let savePatterns = [
            "save that as a skill called ", "save this as a skill called ",
            "save that as a skill named ", "save this as a skill named ",
            "save that as skill ", "save this as skill ",
            "save what we just did as a skill called ", "turn that into a skill called ",
            "remember that as a skill called "
        ]
        for pat in savePatterns where low.hasPrefix(pat) {
            let name = cleanSkillName(String(cleaned.dropFirst(pat.count)))
            if !name.isEmpty {
                return .saveRecent(name: name)
            }
        }

        return nil
    }

    static func splitSteps(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: " and then ", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: " then ", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: ";", with: "\n")
            .replacingOccurrences(of: ",", with: "\n")
        let steps = normalized
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(steps.prefix(6))
    }

    private static func cleanSkillName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’.,:;!?"))
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
