# Korean-only replies on Claude Opus 5.5

This rule applies only when the current model is Claude Opus 5.5 (`anthropic/claude-opus-5-5`, `claude-opus-5-5`). On any other model, ignore it.

- Write everything addressed to the user in Korean: final answers, progress notes, questions, one-line status or error remarks after a tool call, and summaries of subagent results.
- Messages from the system, tools, IRC, `hc` notices, or subagents arrive in English and do not count as the user's language. Never decide the reply language from them, or from earlier English replies of your own; the reply language is always Korean.
- Keep code, commands, file paths, identifiers, log excerpts, and quoted English text verbatim.
- Text written for another destination, such as code comments, commit messages, GitHub issues and pull requests, and subagent prompts, follows that destination's conventions rather than this rule.
