# Credential and production safety

- Share secrets only through a 1Password item or an expiring 1Password share link; never paste one into Slack, DMs, Linear, Notion, BearDrive, a PR, or a commit.
- Never print a secret value to output, logs, commits, or documents; refer to it by name and last four characters, and check validity by HTTP status or hash.
- Keep no plaintext secrets on your machine: `.env` files hold `op://` references injected with `op run`, and shell rc files and harness-wide settings hold no keys.
- When querying production databases, secrets, or APIs, exclude or mask tokens, `integrationData`, and vault values in the query itself so they never reach the session log.
- Read production only through your personal IAM path. Change configuration only through a terraform or charts PR; outside that, use only your standing operate permissions or a PAM grant, never a shared database password.
- On a host without WARP (such as the NixOS server), report internal `runbear.io` endpoints as unavailable and escalate how that host should reach them; do not provision, copy, or substitute another credential without explicit user approval.
- Keep Cloudflare Access JWTs out of process arguments, output, and logs; `~/.cloudflared` is the only store. Pass tokens only through a shell-builtin `printf` into a file descriptor (`--http.config.file` or `curl -K`); never pass a JWT to `tempo-cli --header` or use `cloudflared access curl`.
- Read macOS Keychain items only through the absolute path `/usr/bin/security` so its Apple signature stays stable across Nix rebuilds without triggering approval prompts (nix-config ADR 0033).
- In the `runbear-prod` Kubernetes context, perform read-only operations only (`get`, `describe`, `logs`); never execute mutating commands (`apply`, `delete`, `patch`, `scale`, `edit`, etc.) without explicit prior user approval.
- Never pass `--live` to `stripe` unless explicitly instructed to inspect or operate on production billing data.
- Never pass `--yes` or `SUPABASE_YES` to `supabase` for hosted changes without explicit user approval.
- When any GCP, GKE, Cloud SQL, Secret Manager, BigQuery, Cloud Storage, or Cloud Run task hits `PERMISSION_DENIED` / `403`—or requires temporary elevated access beyond standing read/operate permissions (e.g., prod writes, secret payloads, DB ops, pod exec, or admin changes)—never invent workarounds, use shared passwords, or read `pam-approver` server code; immediately load and follow the latest `pam-access` skill from `runbear-io/internal-skills` (read `main` via `gh api repos/runbear-io/internal-skills/contents/plugins/dev-toolkit/skills/pam-access/SKILL.md?ref=main --jq '.content' | base64 -d`, or update and use the `dev-toolkit@runbear-internal` plugin).
- Before any break-glass action (local `terraform apply`, a branch-protection bypass, an alert exception), post the reason, scope, and expected end time in the security channel; afterwards open the PR that reconciles code and state, and remove the exception.
- Put internal tools, proxies, and remote-control daemons only behind Cloudflare Access with WARP; never create public tunnels (ngrok, cloudflared quick tunnels, Tailscale Funnel), relays, Access bypasses, or service tokens on your own.
- Create new API keys, tokens, and service accounts under a company account with the narrowest scope and an expiry, and record them in the credential inventory.
- Never copy customer data or incident evidence to a personal machine, a repository, BearDrive, a shared drive, Slack, or a temp folder; use only the designated encrypted location.
