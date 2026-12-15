---
name: gws-camofox-reauth
description: Use when the Google Workspace CLI `gws` fails with exit code 2, `invalid_rapt`, `reauth related error`, `token_valid: false`, or `403 Request had insufficient authentication scopes`, or when its OAuth login must be renewed through Camofox for isac@runbear.io.
---

# gws reauthentication through Camofox

`gws` keeps its own OAuth refresh token in `~/.config/gws/credentials.enc`, encrypted with a key that the Nix wrapper reads from the keychain item `gws-cli` (`pkgs/gws/package.nix`). The Runbear Workspace reauthentication policy expires that token about every 24 hours, and Google then answers every refresh with `invalid_rapt`. Renewing it always needs one browser consent; this skill makes the agent do it.

## 1. Classify the failure

Run `gws auth status` and read `token_valid` and `token_error`.

- `token_valid: false` with `invalid_rapt` or `reauth related error`, or any `gws` command exiting with code 2: the login expired. Continue with step 2.
- `token_valid: true` but an API call returns `403 Request had insufficient authentication scopes`: the call needs a scope outside the set below. Stop and report the service and scope to the user; add a scope only when the user asks for it, then record it in this skill's scope set.
- `accessNotConfigured` or `API ... has not been used in project`: the Google Cloud API is disabled in project `runbear`. Report it; enabling an API there needs the user's approval.
- `token_valid: true` and the failing command shows none of the errors above: the login is not the cause. Do not log in again; investigate the command's own error.

Never run `gws auth logout`, `gws auth setup`, or delete files under `~/.config/gws`; the login below replaces the credentials in place.

## 2. Start the login with the fixed scope set

Always request exactly this set. Logging in with `-s`, `--readonly`, `--full`, or no flag grants a different set and silently drops scopes such as `gmail.modify`.

```bash
GWS_SCOPES="openid,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/userinfo.profile,https://www.googleapis.com/auth/gmail.readonly,https://www.googleapis.com/auth/gmail.modify,https://www.googleapis.com/auth/drive,https://www.googleapis.com/auth/calendar,https://www.googleapis.com/auth/spreadsheets,https://www.googleapis.com/auth/documents,https://www.googleapis.com/auth/presentations"
```

Create a mode-`0700` scratch directory and record it, and the login process, in the cleanup ledger before starting them. Run the login with the harness's native background-task facility, with `BROWSER=true` so no desktop browser opens and stdin closed:

```bash
(umask 077; BROWSER=true gws auth login --scopes "$GWS_SCOPES" > "$dir/login.log" 2>&1 < /dev/null) &
```

`gws` prints `https://accounts.google.com/o/oauth2/auth?...` and waits on a random `http://localhost:<port>` redirect. Copy only that URL into a mode-`0600` file in the scratch directory; do not echo it.

## 3. Approve the consent in Camofox

In OMP and agy, hand the URL file path to the `browser` subagent; in Claude Code and Codex, use the Camofox MCP tools. The only authorized effect is approving this consent for `isac@runbear.io`.

1. Open a new tab on the URL and pick `isac@runbear.io` in the account chooser. Click Continue on "You're signing back in to Runbear".
2. If a password is asked, write it from `/usr/bin/security find-generic-password -s google-login -a isac@runbear.io -w` into a mode-`0600` temporary file and pass that path as `textFile` to `camofox_type`. If a second factor is asked, choose the authenticator app and pass a fresh `totp code "Google:isac@runbear.io"` the same way.
3. On "Runbear wants additional access to your Google Account", click Allow. The screen has no per-scope checkboxes.
4. The tab lands on `http://localhost:<port>/` showing "You may now close this window." Close only the tab you opened.

## 4. Verify

The login process exits 0 and prints `"status": "success"` with the granted scopes. Then confirm:

```bash
gws auth status 2>/dev/null | jq '{token_valid, token_error, scopes}'
gws drive files list --params '{"pageSize":1}'
gws calendar calendarList list --params '{"maxResults":1}'
gws gmail users labels list --params '{"userId":"me"}'
```

`token_valid` must be `true`, `scopes` must contain every scope in the set, and each call must return data without an `error` object. Then retry the command that originally failed.

## 5. Clean up

Delete the scratch directory, mark the ledger entries removed, and run the ledger sweep, following the temporary resource cleanup policy.
