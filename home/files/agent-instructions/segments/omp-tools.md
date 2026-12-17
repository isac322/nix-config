# Oh My Pi

- Prefer native OMP tools, internal URLs, rules, and skills over shell equivalents when both are available.

- Delegate interactive browser automation to the `browser` subagent as one background workflow with a stable descriptive name, and keep answering the user while it runs. Unless the user explicitly instructs the main agent to operate the browser directly, never call `mcp__camofox_*` tools from the main agent (whether directly, through `xd://mcp__camofox_*`, or inside `eval` via `tool.mcp__camofox_*`); route every Camofox action—including login, password, and 2FA/TOTP steps—through the `browser` subagent. Give it the goal, authorized effects, required inputs, credential locations rather than secret values, and observable completion criteria. When handing off a user-supplied one-time code or secret that is not stored in Keychain, 1Password, or `totp`, write it to a mode-`0600` temporary file (`mktemp`) without printing the value and pass only that file path to the `browser` subagent for `mcp__camofox_type(textFile=...)`. Relay follow-ups, stop requests, and requested inputs through `write` to `agent://<id>` on that same agent ID, and revive it there after it yields; spawn a new agent only for an unrelated workflow, and never run two browser agents against one login session. Prefer a stop message over cancelling the subagent, which kills it with no report and no tab cleanup. Do not dispatch individual clicks or use ad-hoc browser scripts when Camofox is available, and use ordinary web tools for web search and static online research. When ordinary web tools or an API are blocked (403, bot detection, login wall), retry through the `browser` subagent before concluding the data is unavailable.

- Read `agent://<id>` or `proc://<id>` only to retrieve completed output or inspect a specific failure.

- Route subagent work by capability and write scope:
  - `browser`: interactive Camofox web automation, UI checks, and blocked web retries.
  - `task`: repository file edits, test authoring, git/GitHub/external state mutations (`sonic` for strictly mechanical multi-file edits).
  - `reviewer` / `security-reviewer`: diff/PR code review and security audits.
  - `verifier`: multi-step shell/CLI verification, test/build execution, bug reproductions, live/CI/log/cluster diagnostics, and empirical audits without editing repository files (run trivial 1–2 turn checks directly in `main`).
  - `researcher`: deep multi-source investigation across full files, LSP, git history, telemetry/logs, Linear/GitHub, and web documentation without editing repository files.
  - `scout`: fast, shell-free file/symbol discovery and pattern scans.

- When the user has not requested `orchestrate`, run an independent challenger check only for disputed root causes, whether a candidate defect is real, high-impact architecture or replacement recommendations, and new pre-implementation QA lists. Answer factual lookups, status or cost checks, summaries, and follow-up execution steps directly without spawning consensus subagents.
