{
  runCommand,
  python3,
  src,
}:

let
  herdrCoreDescription = "Use herdr-core (its CLI is hc) to run persistent interactive terminals, background servers, or long-running commands, coordinate across separate terminal sessions or different harnesses, work on another machine, or control the Herdr window, mods, and layouts; prefer it over shell '&', nohup, or tmux. For ordinary sub-agent delegation inside a multi-agent harness, prefer the harness's native sub-agent tool unless the user explicitly asks for a Herdr session or a persistent interactive terminal is needed.";

  localNote = ''
    ## Local delegation preference

    Even when `$HC_TERMINAL_ID` is set, use the current harness's native sub-agent
    tool for ordinary sub-agent delegation. Use `hc` only when the user explicitly
    asks for a Herdr session or when a task needs a persistent interactive terminal,
    a different harness, a background server or long-running process, another
    machine, or Herdr window/layout control.

    ## Session cleanup

    When a `hc` session you started is done and will not be needed again, clean it
    up immediately instead of leaving it idling:

    1. If it is an agent session, first instruct it (`hc send --wait <t>`) to clean
       up any temporary resources it created (cleanup-ledger entries, scratch
       files, worktrees, background processes, containers) and report back. For a
       plain shell/command session, clean up any temporary artifacts it left.
    2. Once cleanup is confirmed (or if it created no temporary resources), close
       and remove the session with `hc kill <t>` followed by `hc rm <t>`.
    3. Only close sessions you started; never touch other terminals in `hc ls`.

    ---
  '';

  scriptText = ''
    import json
    from pathlib import Path
    import re
    import sys

    skill_path = Path(sys.argv[1])
    new_description_json = sys.argv[2]
    local_note = sys.argv[3]

    raw = skill_path.read_text(encoding="utf-8")
    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")

    if not lines or lines[0] != "---":
        sys.exit("herdr-core-skill: SKILL.md is missing opening YAML frontmatter delimiter")

    close_idx = None
    for idx in range(1, len(lines)):
        if lines[idx] == "---":
            close_idx = idx
            break
    if close_idx is None:
        sys.exit("herdr-core-skill: SKILL.md is missing closing YAML frontmatter delimiter")

    fm_lines = lines[1:close_idx]
    body = "\n".join(lines[close_idx + 1 :])

    new_fm = []
    desc_count = 0
    i = 0
    while i < len(fm_lines):
        line = fm_lines[i]
        if re.match(r"^description\s*:", line):
            desc_count += 1
            new_fm.append(f"description: {new_description_json}")
            i += 1
            while i < len(fm_lines):
                nxt = fm_lines[i]
                if nxt.startswith((" ", "\t")):
                    i += 1
                elif nxt == "":
                    j = i + 1
                    while j < len(fm_lines) and fm_lines[j] == "":
                        j += 1
                    if j < len(fm_lines) and fm_lines[j].startswith((" ", "\t")):
                        i = j
                    else:
                        break
                else:
                    break
        else:
            new_fm.append(line)
            i += 1

    if desc_count != 1:
        sys.exit(
            f"herdr-core-skill: expected exactly 1 description field in frontmatter, found {desc_count}"
        )

    trimmed_body = body.lstrip("\n")
    parts = ["---", *new_fm, "---", "", local_note.rstrip("\n")]
    if trimmed_body:
        parts.extend(["", trimmed_body.rstrip("\n")])
    output = "\n".join(parts) + "\n"

    skill_path.write_text(output, encoding="utf-8")
  '';
in
runCommand "herdr-core-skill"
  {
    nativeBuildInputs = [ python3 ];
    passAsFile = [ "transformScript" ];
    transformScript = scriptText;
    descriptionJson = builtins.toJSON herdrCoreDescription;
    localNote = localNote;
  }
  ''
    mkdir -p "$out"
    chmod 0755 "$out"
    cp -rL "${src}/." "$out/"
    chmod -R u+w "$out"
    python3 "$transformScriptPath" "$out/SKILL.md" "$descriptionJson" "$localNote"
    chmod 0644 "$out/SKILL.md"
  ''
