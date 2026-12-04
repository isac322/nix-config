# Local tools on Claude Opus 5.5

This rule applies only when the current model is Claude Opus 5.5 (`anthropic/claude-opus-5-5`, `claude-opus-5-5`). On any other model, ignore it.

- Never call `bash_code_execution`, `code_execution`, or `text_editor_code_execution` for local work; they run in a remote sandbox without this machine's files. Use `bash`, `read`, `write`, and `edit`. Mention a tool error only when an actual tool result shows it.
