import Foundation

/// Output-latency controller across all BlueSki AI brains.
/// Eliminates wasted narration, pre-action JSON note bloat, and slow closing essays on action commands
/// while keeping full, unrestricted responses for questions, summaries, writing, and deep reasoning.
enum OutputBudget {
    /// Returns `true` when the user issued a pure action command (clicking, opening, drawing, gaming,
    /// navigating, toggling) rather than asking a question or requesting written/summarized output.
    static func wantsSilentAction(request: String, pausedQuestionMode: Bool = false) -> Bool {
        guard !pausedQuestionMode else { return false }
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if Planner.isPureQuestion(trimmed) || Planner.isLocateQuery(trimmed) || Command.isGenerativeWrite(trimmed) {
            return false
        }
        return ReplyPolicy.quietCompletion(request: trimmed, response: "Done.", badge: .executed)
    }

    /// Wire-level output token cap (`max_output_tokens` / `maxOutputTokens` / `max_tokens`) for direct APIs.
    /// Returns a tight cap for fast 0-think action commands so the model physically cannot ramble,
    /// and `nil` (unrestricted) for questions, writing, or deep-thinking turns.
    static func maxOutputTokens(
        silentAction: Bool,
        thinkingLevel: ThinkingLevel,
        lineDSL: Bool
    ) -> Int? {
        guard silentAction && thinkingLevel == .off else { return nil }
        return lineDSL ? 160 : 240
    }

    /// Concise zero-prose directive injected into prompts for action-only turns.
    static func promptDirective(silentAction: Bool) -> String {
        guard silentAction else { return "" }
        return "\nZERO-OUTPUT ACTION MODE: Emit ZERO narration, ZERO preamble, and ZERO closing summary. Execute actions directly and end with bare `done` (or empty / `OK`). Never explain what you did."
    }

    /// Safe tail-chatter cutoff for persistent tool-calling sessions (e.g. Codex) after actions already ran:
    /// interrupts runaway post-action closing essays (>= 90 chars of non-question, non-refusal prose)
    /// without ever cutting off short mid-task transitions, questions, or error/blocker explanations.
    static func shouldCutClosingChatter(
        replyText: String,
        rounds: Int,
        inFlightTools: Int,
        silentAction: Bool
    ) -> Bool {
        guard silentAction, rounds > 0, inFlightTools == 0 else { return false }
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 90 else { return false }
        guard !trimmed.contains("?") else { return false }
        guard !TaskVerifier.isIncompleteOrRefusalReply(trimmed) else { return false }
        return true
    }
}
