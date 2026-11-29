# home-manager configuration for the Macs that run unattended.
#
# A server Mac runs the same shell, editor and CLI tools as any other — those
# are in home/common.nix and home/darwin.nix — and the only thing it does not
# want is the desktop applications, which it gets by not importing the laptop
# role. What lands here is tooling this machine alone has a use for.
{
  config,
  lib,
  osConfig,
  pkgs,
  ...
}:

let
  # Declared by system modules. `osConfig` is the system configuration of the
  # host this home-manager generation belongs to — home-manager's nix-darwin
  # module passes it in under that name.
  cfg = osConfig.local.orca;
  autoLogin = osConfig.local.autoLogin;
  tcc = import ../tcc-responsible.nix { inherit (pkgs) writeTextFile; };

  rustToolchain = pkgs.rust-bin.stable.latest.default.override {
    extensions = [
      "rust-analyzer"
      "rust-src"
    ];
    targets = [
      "wasm32-unknown-unknown"
      "wasm32v1-none"
    ];
  };

  # Unattended builds on this shared server run alongside Orca and dozens of
  # agent sessions. Clamp Cargo and Go builds to Utility QoS, nice +10, and low
  # parallel job counts (2 for Cargo, 4 for Go) so concurrent compiler spikes
  # leave P-cores and memory headroom for the runtime while still using full
  # capacity when the host is idle.
  cargoBuildWrapper = lib.hiPrio (
    pkgs.writeShellScriptBin "cargo" ''
      export CARGO_BUILD_JOBS="''${CARGO_BUILD_JOBS:-2}"
      exec /usr/bin/nice -n 10 /usr/sbin/taskpolicy -c utility ${rustToolchain}/bin/cargo "$@"
    ''
  );

  goBuildWrapper = lib.hiPrio (
    pkgs.writeShellScriptBin "go" ''
      subcmd=""
      skipNext=0
      for arg in "$@"; do
        if [ "$skipNext" -eq 1 ]; then
          skipNext=0
          continue
        fi
        case "$arg" in
          -C) skipNext=1 ;;
          -*) ;;
          *) subcmd="$arg"; break ;;
        esac
      done

      case "$subcmd" in
        build | test | install | vet)
          case " ''${GOFLAGS:-} " in
            *" -p "* | *" -p="*) ;;
            *) export GOFLAGS="-p=4''${GOFLAGS:+ $GOFLAGS}" ;;
          esac
          ;;
      esac

      exec /usr/bin/nice -n 10 /usr/sbin/taskpolicy -c utility ${pkgs.go}/bin/go "$@"
    ''
  );

  # The bill for automatic login, and the thing that pays it.
  #
  # When a person types their password at the login window, that keystroke does
  # two jobs: it logs them in and it unlocks their login keychain. An automatic
  # login through /etc/kcpassword does only the first. The keychain stays
  # locked, and everything that needs a secret out of it stops — for this
  # machine that means gpg-agent, whose pinentry-mac holds the GPG passphrase
  # there.
  #
  # The failure is invisible in the worst way. `ssh-add -L` still answers,
  # because listing keys needs no secret; the *signing* step is what blocks. So
  # `ssh -T git@github.com` gets as far as "Server accepts key" and then stops
  # forever, and so does every commit signature. Seen on this machine with a
  # pinentry-mac process 49 minutes old, waiting on a dialog drawn on a console
  # nobody is sitting at.
  #
  # `security -i` takes its command on standard input, so the password is never
  # an argument and never appears in `ps`.
  unlockKeychain = pkgs.writeShellScript "unlock-login-keychain" ''
    set -u

    pwFile=${lib.escapeShellArg autoLogin.passwordFile}
    keychain="$HOME/Library/Keychains/login.keychain-db"

    if [ ! -r "$pwFile" ]; then
      echo "unlock-login-keychain: cannot read $pwFile; keychain left as it is." >&2
      exit 0
    fi
    [ -f "$keychain" ] || exit 0

    # Already unlocked in this session: nothing to do.
    if /usr/bin/security show-keychain-info "$keychain" >/dev/null 2>&1; then
      exit 0
    fi

    # `security -i` splits its input the way a shell would, so a password
    # holding a quote or a backslash has to survive that. Built in perl rather
    # than with shell expansions — the same reason the rest of this repository's
    # secret handling is in perl: it is one place and it is readable.
    /usr/bin/perl -e '
      my $kc = $ARGV[0];
      my $pw = <STDIN>;
      $pw = "" unless defined $pw;
      $pw =~ s/\r?\n\z//;
      for ($pw, $kc) { s/(["\\])/\\$1/g }
      print qq{unlock-keychain -p "$pw" "$kc"\n};
    ' "$keychain" < "$pwFile" |
      /usr/bin/security -i >/dev/null 2>&1

    # Say something only when it did not work, which is the only case a person
    # can do anything about.
    if ! /usr/bin/security show-keychain-info "$keychain" >/dev/null 2>&1; then
      echo "unlock-login-keychain: the login keychain is still locked." >&2
      echo "unlock-login-keychain: gpg-agent will hang on its first signature," >&2
      echo "unlock-login-keychain: which stops commit signing and SSH. Does the" >&2
      echo "unlock-login-keychain: password in $pwFile still match the account?" >&2
    fi
  '';

  # 1Password CLI session keeper for unattended server SSH sessions.
  # Caches a session token in ~/.config/op/session.env (valid for 30 minutes).
  # Sourcing the cached file takes 0ms. When missing or older than 25 minutes,
  # it signs in non-interactively using the master password stored in the login
  # keychain and updates the cache.
  ensureOpSession = pkgs.writeText "ensure-op-session.sh" ''
    _op_session_file="$HOME/.config/op/session.env"
    _op_renew=1
    _op_tmpdir="''${_DARWIN_USER_TEMP_DIR:-$(/usr/bin/getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)}"

    if [ -r "$_op_session_file" ]; then
      _op_mtime=$(/usr/bin/stat -f %m "$_op_session_file" 2>/dev/null || echo 0)
      _op_now=$(/bin/date +%s)
      if [ $(( _op_now - _op_mtime )) -lt 1500 ]; then
        . "$_op_session_file"
        if TMPDIR="$_op_tmpdir" ${pkgs._1password-cli}/bin/op item list >/dev/null 2>&1; then
          _op_renew=0
        fi
      fi
    fi

    if [ "$_op_renew" -eq 1 ]; then
      /bin/mkdir -p "$HOME/.config/op"
      _op_pw=$(/usr/bin/security find-generic-password -s "op-master-password" -a "isac@runbear.io" -w 2>/dev/null || true)
      if [ -n "$_op_pw" ]; then
        _op_out=$(printf '%s\n' "$_op_pw" | TMPDIR="$_op_tmpdir" ${pkgs._1password-cli}/bin/op signin 2>/dev/null || true)
        if [ -n "$_op_out" ]; then
          _op_tmp_file="$_op_session_file.$$.tmp"
          (
            umask 077
            printf '%s\n' "$_op_out" > "$_op_tmp_file"
            echo 'export OP_ACCOUNT="runbear"' >> "$_op_tmp_file"
            _op_val=$(printf '%s\n' "$_op_out" | /usr/bin/sed -n 's/^export OP_SESSION_[^=]*=//p')
            if [ -n "$_op_val" ]; then
              echo "export OP_SESSION_runbear=$_op_val" >> "$_op_tmp_file"
            fi
          )
          /bin/mv -f "$_op_tmp_file" "$_op_session_file"
          . "$_op_session_file"
        elif [ -r "$_op_session_file" ]; then
          . "$_op_session_file"
        fi
      elif [ -r "$_op_session_file" ]; then
        . "$_op_session_file"
      fi
    fi
    unset _op_session_file _op_renew _op_mtime _op_now _op_pw _op_out _op_tmp_file _op_val _op_tmpdir
  '';

  # Both Macs follow Orca's Homebrew cask. The server calls the CLI symlink
  # installed by the cask rather than carrying a separately pinned Nix package.
  orca = "/opt/homebrew/bin/orca";

  # Homebrew installs OrbStack's app and this stable shim. It may not exist yet
  # when the LaunchAgent first runs: nix-darwin does not promise an ordering
  # between its Homebrew activation and home-manager's user activation.
  orb = "/opt/homebrew/bin/orb";
  timeout = lib.getExe' pkgs.coreutils "timeout";
  herdrCoreBase = "${config.home.homeDirectory}/.local/share/herdr-core";
  herdrCoreActiveExe = "${herdrCoreBase}/active/Herdr Core.app/Contents/MacOS/herdr-core";
  herdrCoreCurrentExe = "${herdrCoreBase}/current/Contents/MacOS/herdr-core";

  herdrCoreStart = pkgs.writeShellScript "herdr-core-start" ''
    set -u

    # Start or refresh herdr-core inside the logged-in Aqua session with the
    # server's full PATH rather than letting the first incoming non-login SSH
    # `hc connect` spawn it inside sshd's minimal environment.
    export PATH=/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
    export SSH_AUTH_SOCK=${lib.escapeShellArg "${config.programs.gpg.homedir}/S.gpg-agent.ssh"}
    unset SSH_CONNECTION SSH_CLIENT SSH_TTY

    jq=${lib.getExe pkgs.jq}
    status_json=$(${timeout} -k 5 30 ${lib.escapeShellArg herdrCoreCurrentExe} server start --json) || exit 1
    running=$(printf '%s\n' "$status_json" | "$jq" -r '.version // empty')
    pid=$(printf '%s\n' "$status_json" | "$jq" -r '.pid // empty')
    live=$(printf '%s\n' "$status_json" | "$jq" -r '.live // 0')
    holder_pid=$(printf '%s\n' "$status_json" | "$jq" -r '.holder.pid // empty')
    comm=""
    if [ -n "$pid" ]; then
      comm=$(/bin/ps -p "$pid" -o comm= 2>/dev/null || true)
    fi
    holder_comm=""
    if [ -n "$holder_pid" ]; then
      holder_comm=$(/bin/ps -p "$holder_pid" -o comm= 2>/dev/null || true)
    fi

    if [ "$running" = ${lib.escapeShellArg pkgs.herdr-core.version} ] \
      && [ "$comm" = ${lib.escapeShellArg herdrCoreActiveExe} ] \
      && { [ -z "$holder_pid" ] || [ "$holder_comm" = ${lib.escapeShellArg herdrCoreActiveExe} ]; }; then
      exit 0
    fi

    if [ "$live" = "0" ] && [ -n "$holder_pid" ] && [ "$holder_comm" != ${lib.escapeShellArg herdrCoreActiveExe} ]; then
      echo "herdr-core-start: replacing idle pre-bundle holder (''${holder_comm:-unknown}) with ${herdrCoreActiveExe}." >&2
      ${timeout} -k 5 30 ${lib.escapeShellArg herdrCoreCurrentExe} server stop --json >/dev/null || true
      ${timeout} -k 5 30 ${lib.escapeShellArg herdrCoreCurrentExe} server start --json >/dev/null
      exit 0
    fi

    echo "herdr-core-start: serving ''${running:-unknown} (''${comm:-unknown}), installed ${pkgs.herdr-core.version} — restarting the core (terminals kept)." >&2
    ${timeout} -k 5 30 ${lib.escapeShellArg herdrCoreCurrentExe} server restart --json >/dev/null
  '';
  orbstackDockerConfig = pkgs.writeText "orbstack-docker.json" (
    builtins.toJSON {
      "log-driver" = "local";
      builder.gc = {
        enabled = true;
        policy = [
          {
            all = true;
            reservedSpace = "50GB";
          }
        ];
      };
    }
  );

  orbstackStart = pkgs.writeShellScript "orbstack-start" ''
    set -u

    # launchd supplies almost no PATH. Include OrbStack's Homebrew shim first,
    # then the same declarative profiles used by the other server agents.
    export PATH=/opt/homebrew/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin

    # The cask and home-manager activations have no ordering contract. Missing
    # prerequisites are therefore a clean one-shot deferral, never a retry loop
    # that can keep an unattended login session busy forever.
    if ! command -v orb >/dev/null 2>&1; then
      if [ ! -d /Applications/OrbStack.app ]; then
        echo "orbstack-start: OrbStack is not installed yet; deferred." >&2
        exit 0
      fi

      /usr/bin/open -gj -a OrbStack

      waited=0
      while [ "$waited" -lt 60 ] && ! command -v orb >/dev/null 2>&1; do
        /bin/sleep 1
        waited=$((waited + 1))
      done
    fi

    if ! command -v orb >/dev/null 2>&1; then
      echo "orbstack-start: orb CLI unavailable after 60s; deferred." >&2
      exit 0
    fi

    # Home Manager installs the daemon configuration before it loads user
    # agents. Referencing the generated store file here also changes this
    # script's path when the JSON changes, which makes launchd reload the agent.
    if ! /usr/bin/cmp -s ${orbstackDockerConfig} \
      ${config.home.homeDirectory}/.orbstack/config/docker.json; then
      echo "orbstack-start: Docker engine config is not installed; deferred." >&2
      exit 0
    fi
    # Do not add another spawn attempt behind a helper already stuck in
    # macOS's exit state. `kill -9`, even as root, cannot advance that state.
    if /bin/ps -axo state=,command= |
      /usr/bin/awk '$1 ~ /E/ && index($0, "(OrbStack Helper)") { found = 1 } END { exit !found }'; then
      echo "orbstack-start: stale exiting OrbStack Helper found; deferred until reboot." >&2
      exit 0
    fi

    # OrbStack enables Rosetta by default and otherwise opens a GUI installer
    # that blocks forever on this headless session. softwareupdate is
    # non-interactive with --agree-to-license, and the store-pinned timeout
    # kills its whole command group if Apple’s updater stops making progress.
    if ! /usr/sbin/pkgutil --pkg-info com.apple.pkg.RosettaUpdateAuto >/dev/null 2>&1; then
      if ! ${timeout} -k 5 180 /usr/sbin/softwareupdate \
        --install-rosetta --agree-to-license; then
        echo "orbstack-start: Rosetta installation failed or timed out; deferred." >&2
        exit 0
      fi
    fi

    run_orb() {
      ${timeout} -k 5 30 ${orb} "$@"
    }

    # Leave one CPU and 8 GiB to macOS and its services. Every command is
    # bounded separately; a failed setting leaves a diagnostic and stops this
    # one-shot agent rather than spawning another invisible retry.
    configure_orbstack() {
      run_orb config set setup.use_admin false &&
        run_orb config set cpu 10 &&
        run_orb config set memory_mib 28672 &&
        run_orb config set rosetta true &&
        run_orb config set k8s.enable false &&
        run_orb config set docker.set_context true
    }

    if ! configure_orbstack; then
      echo "orbstack-start: configuration failed or timed out; deferred." >&2
      exit 0
    fi

    # Never stop a running VM from activation. OrbStack can leave its helper in
    # an unkillable macOS exit state when shutdown is interrupted; that blocks
    # every later start until reboot. A running instance keeps serving
    # containers and picks up changed engine settings on its next ordinary
    # reboot.
    if run_orb status >/dev/null 2>&1; then
      echo "orbstack-start: already running; settings apply on the next restart." >&2
      exit 0
    fi


    if ! ${timeout} -k 5 60 ${orb} start; then
      # OrbStack's spawn helper double-forks out of timeout's process group.
      # Remove only that failed start helper so it cannot accumulate behind a
      # later attempt; the VM manager and running containers do not match.
      /usr/bin/pkill -9 -f \
        "/Applications/OrbStack.app/Contents/Frameworks/OrbStack Helper.app/Contents/MacOS/OrbStack Helper spawn-daemon" \
        >/dev/null 2>&1 || true
      echo "orbstack-start: startup failed or timed out." >&2
    fi
  '';

  rustdeskDirectHost = tcc.writeLaunchdScript "rustdesk-direct-host" ''
    set -u

    app=/Applications/RustDesk.app
    marker=/var/run/rustdesk-firewall-ready

    while [ ! -x "$app/Contents/MacOS/RustDesk" ] || [ ! -s "$marker" ]; do
      /bin/sleep 2
    done
    markerIdentity=$(/usr/bin/stat -f '%d:%i' "$marker") || exit 1

    # Launch Services reuses an existing GUI and its embedded host. A separate
    # --server takes over its IPC socket by closing the connected GUI.
    /usr/bin/open -g -W -a "$app" &
    waiterPid=$!
    cleanup() {
      # Stop only our waiter; the firewall owns access across generations.
      /bin/kill "$waiterPid" >/dev/null 2>&1 || true
      wait "$waiterPid" >/dev/null 2>&1 || true
    }
    trap 'cleanup; exit 143' TERM INT

    while /bin/kill -0 "$waiterPid" 2>/dev/null; do
      currentIdentity=$(/usr/bin/stat -f '%d:%i' "$marker" 2>/dev/null || true)
      if [ "$currentIdentity" != "$markerIdentity" ]; then
        echo "rustdesk-direct-host: firewall generation changed; restarting." >&2
        cleanup
        exit 1
      fi
      /bin/sleep 1
    done

    wait "$waiterPid"
    status=$?
    [ "$status" -ne 0 ] || status=1
    exit "$status"
  '';

  orcaServe = tcc.writeLaunchdScript "orca-serve" ''
    set -u

    # A launchd agent inherits almost no PATH, and `orca serve` shells out to
    # everything the agents need — git, claude, codex — from the server's own
    # environment rather than the client's. These are, in order: home-manager's
    # profile, nix-darwin's system profile, Homebrew, and the base system.
    export PATH=/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin

    if [ ! -x ${orca} ]; then
      # Homebrew activation and home-manager user activation have no promised
      # ordering. Fail so KeepAlive retries after the cask installs its CLI.
      echo "orca-serve: ${orca} is missing — retrying later." >&2
      exit 1
    fi

    ${
      if cfg.pairingAddress != null then
        "addr=${lib.escapeShellArg cfg.pairingAddress}"
      else
        ''
          # The address to advertise, read off the tunnel rather than written
          # down twice. The WireGuard daemon publishes it to a readable file
          # after bringing the interfaces up (modules/wireguard.nix) — nothing
          # wg-quick leaves behind is readable without root, so going to the
          # source directly is not an option for an agent that runs as the user.
          #
          # Waiting rather than failing: this agent starts when the session is
          # created and the tunnel comes up at boot, so the order is usually
          # right — but "usually" is not a thing to depend on, and a runtime that
          # advertised the wrong address would look like it worked.
          addr=""
          waited=0
          while [ "$waited" -lt 60 ]; do
            if [ -s /var/run/wireguard-addresses ]; then
              addr=$(/usr/bin/head -n 1 /var/run/wireguard-addresses)
              [ -n "$addr" ] && break
            fi
            sleep 2
            waited=$((waited + 2))
          done

          if [ -z "$addr" ]; then
            # Non-zero on purpose: KeepAlive brings this back, which is the
            # right behaviour for a tunnel that has not come up yet. A runtime
            # advertising nothing would be worse than one that keeps trying.
            echo "orca-serve: no WireGuard address after ''${waited}s, so there is" >&2
            echo "orca-serve: nothing to advertise. See /var/log/wireguard.log." >&2
            exit 1
          fi
        ''
    }

    # Exit 3 means another process already owns the Orca profile. Upstream's own
    # systemd unit refuses to retry that (RestartPreventExitStatus=3) and for the
    # case it means — the desktop app is sharing this machine — refusing is
    # right.
    #
    # But it also happens for a few seconds during our own restart. `launchctl
    # kickstart -k` kills this script; Electron takes longer to let go of the
    # profile lock, so the replacement starts into a profile that is still held.
    # Treating that as terminal leaves the machine with no runtime at all, which
    # is how a restart-on-upgrade turned into an outage.
    #
    # So retry a few times before believing it. A restart clears in seconds; a
    # desktop app that genuinely owns the profile is still there a minute later,
    # and then we stop and say so.
    #
    # The Homebrew shim is `#!/usr/bin/env bash`, which would resolve Nix bash
    # from PATH and make it the responsible process for every privacy check.
    # Run it with /bin/bash so it hands straight to Orca.app (tcc-responsible.nix).
    attempt=0
    while :; do
      /bin/bash ${orca} serve --port ${toString cfg.port} --pairing-address "$addr" --json
      status=$?

      [ "$status" -ne 3 ] && break

      attempt=$((attempt + 1))
      if [ "$attempt" -ge 6 ]; then
        echo "orca-serve: exit 3 after $attempt tries — another process owns the" >&2
        echo "orca-serve: Orca profile and is not letting go. Not restarting." >&2
        exit 0
      fi
      sleep 10
    done

    exit "$status"
  '';

  # Put the running server on the bundle Homebrew installed, without touching
  # the terminal daemon.
  #
  # A switch replaces /Applications/Orca.app and nothing more: the plist of the
  # agent below does not change, so home-manager leaves the job alone, and the
  # runtime keeps serving the version it was started from. The in-app updater
  # cannot close that gap either — a headless runtime reports it as
  # `updater-unavailable`.
  #
  # Restarting the agent is safe for the agents people are running. The PTYs
  # belong to a separate daemon process in its own process group, which
  # `kickstart -k` does not reach; the new runtime adopts it and reattaches the
  # sessions. A daemon that still owns sessions is never replaced, so it keeps
  # the code it was started with until it is empty (daemon-server-lifecycle.ts,
  # daemon-request-router.ts `shutdownIfIdle`).
  #
  # Asked of the runtime rather than inferred from files: the bundle on disk is
  # already the new one, so only `orca status` knows what is actually serving.
  # An unreachable runtime is left alone — it is starting or failing, and a
  # restart would decide neither.
  orcaServeRefresh = pkgs.writeShellScript "orca-serve-refresh" ''
    set -u
    label=gui/$(/usr/bin/id -u)/${config.launchd.agents.orca-serve.config.Label}
    jq=${lib.getExe pkgs.jq}

    running_version() {
      ${timeout} 15 ${orca} status --json 2>/dev/null \
        | "$jq" -r 'select(.result.runtime.state == "ready") | .result.runtime.appVersion // empty' 2>/dev/null
    }

    installed=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
      /Applications/Orca.app/Contents/Info.plist 2>/dev/null) || installed=""
    if [ -z "$installed" ] || [ ! -x ${orca} ]; then
      echo "orca-serve-refresh: Orca.app is not installed; nothing to swap." >&2
      exit 0
    fi

    if ! /bin/launchctl print "$label" >/dev/null 2>&1; then
      # Not loaded: it will start from the installed bundle when it is.
      exit 0
    fi

    running=$(running_version)
    if [ -z "$running" ]; then
      echo "orca-serve-refresh: runtime is not ready; leaving it alone." >&2
      echo "orca-serve-refresh: see ~/Library/Logs/orca-serve.log." >&2
      exit 1
    fi
    [ "$running" = "$installed" ] && exit 0

    echo "orca-serve-refresh: serving $running, installed $installed — restarting the server (terminal daemon kept)." >&2
    /bin/launchctl kickstart -k "$label" || exit 1

    # The wrapper retries while the old Electron process lets go of the profile
    # lock, so allow for a few of its 10-second rounds.
    waited=0
    while [ "$waited" -lt 120 ]; do
      /bin/sleep 3
      waited=$((waited + 3))
      running=$(running_version)
      if [ "$running" = "$installed" ]; then
        echo "orca-serve-refresh: now serving $installed." >&2
        exit 0
      fi
    done

    echo "orca-serve-refresh: not serving $installed after ''${waited}s (last seen: ''${running:-unreachable})." >&2
    exit 1
  '';

  t3Cfg = osConfig.local.t3code;
  t3StableDir = "${config.home.homeDirectory}/.local/libexec/t3";
  t3StableExe = "${t3StableDir}/t3";
  t3StableServe = "${t3StableDir}/t3code-serve";
  t3BaseDir = if t3Cfg.baseDir != null then t3Cfg.baseDir else "${config.home.homeDirectory}/.t3";

  # Keep `t3` at a fixed path outside /nix/store so macOS TCC permissions granted
  # to the Developer ID signed binary (T3 Tools, Inc.) survive Nix upgrades,
  # while `/bin/sh` preserves responsible-process attribution.
  t3StableWrapper = pkgs.runCommand "t3code-cli-launcher" { } ''
    mkdir -p "$out/bin"
    cat > "$out/bin/t3" <<'EOF'
    #!/bin/sh
    if [ -z "''${T3CODE_HOME:-}" ]; then
      export T3CODE_HOME=${lib.escapeShellArg t3BaseDir}
    fi
    exec ${lib.escapeShellArg t3StableExe} "$@"
    EOF
    sed -i 's/^    //' "$out/bin/t3"
    chmod 0755 "$out/bin/t3"
  '';

  t3codeServeText = ''
    set -u

    # A launchd agent inherits almost no PATH, and `t3 serve` shells out to
    # coding agents and developer tools (claude, codex, omp, agy, git) from the
    # server's own environment rather than any client's.
    export PATH=/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
    export SSH_AUTH_SOCK=${lib.escapeShellArg "${config.programs.gpg.homedir}/S.gpg-agent.ssh"}
    unset SSH_CONNECTION SSH_CLIENT SSH_TTY

    t3=${lib.escapeShellArg t3StableExe}
    if [ ! -x "$t3" ]; then
      echo "t3code-serve: $t3 is missing — retrying later." >&2
      exit 1
    fi

    base_dir=${lib.escapeShellArg t3BaseDir}
    base_parent=$(/usr/bin/dirname "$base_dir")
    base_dir_ready() {
      [ -d "$base_dir" ] && [ -w "$base_dir" ] && return 0
      [ ! -e "$base_dir" ] && [ -d "$base_parent" ] && [ -w "$base_parent" ] && return 0
      return 1
    }
    waited=0
    while [ "$waited" -lt 60 ] && ! base_dir_ready; do
      /bin/sleep 2
      waited=$((waited + 2))
    done
    if ! base_dir_ready; then
      echo "t3code-serve: $base_dir is unavailable or not writable after ''${waited}s — retrying later." >&2
      exit 1
    fi

    exec "$t3" serve --port ${toString t3Cfg.port} ${
      if t3Cfg.lan then "--lan" else "--host 127.0.0.1"
    } --base-dir "$base_dir"
  '';

  t3codeServe = tcc.writeLaunchdScript "t3code-serve" t3codeServeText;

  t3codeServeRefresh = pkgs.writeShellScript "t3code-serve-refresh" ''
    set -u
    label=gui/$(/usr/bin/id -u)/${config.launchd.agents.t3code-serve.config.Label}
    jq=${lib.getExe pkgs.jq}
    curl=${lib.getExe pkgs.curl}
    installed=${lib.escapeShellArg pkgs.t3code-cli.version}
    expectedPort=${lib.escapeShellArg (toString t3Cfg.port)}
    expectedLan=${lib.escapeShellArg (if t3Cfg.lan then "true" else "false")}
    runtimeFile=${lib.escapeShellArg "${t3BaseDir}/userdata/server-runtime.json"}
    stableExe=${lib.escapeShellArg t3StableExe}

    if ! /bin/launchctl print "$label" >/dev/null 2>&1; then
      # Not loaded: it will start from the installed binary when loaded.
      exit 0
    fi

    probe_ready() {
      "$curl" -fsS --max-time 3 "http://127.0.0.1:${toString t3Cfg.port}/.well-known/t3/environment" 2>/dev/null \
        | "$jq" -r '.serverVersion // empty' 2>/dev/null || true
    }

    runtime_pid=""
    runtime_port=""
    runtime_lan=""
    runtime_comm=""
    read_runtime() {
      runtime_pid=""
      runtime_port=""
      runtime_lan=""
      runtime_comm=""
      [ -r "$runtimeFile" ] || return 0
      runtime_pid=$("$jq" -r '.pid // empty' "$runtimeFile" 2>/dev/null || true)
      runtime_port=$("$jq" -r '.port // empty' "$runtimeFile" 2>/dev/null || true)
      runtime_lan=$("$jq" -r 'if .privateNetworkOnly == true then "true" else "false" end' "$runtimeFile" 2>/dev/null || true)
      if [ -n "$runtime_pid" ] && /bin/kill -0 "$runtime_pid" 2>/dev/null; then
        runtime_comm=$(/bin/ps -p "$runtime_pid" -o comm= 2>/dev/null || true)
      else
        runtime_pid=""
      fi
    }

    read_runtime
    running=$(probe_ready)

    if [ -n "$runtime_pid" ] && [ "$runtime_comm" = "$stableExe" ] \
      && [ "$runtime_port" = "$expectedPort" ] && [ "$runtime_lan" = "$expectedLan" ] \
      && [ "$running" = "$installed" ]; then
      exit 0
    fi

    if [ -n "$runtime_pid" ] && [ "$runtime_comm" != "$stableExe" ]; then
      case "$runtime_comm" in
        */t3 | */t3-*)
          echo "t3code-serve-refresh: another t3 server (pid $runtime_pid, $runtime_comm) owns ${t3BaseDir}; leaving it alone." >&2
          exit 1
          ;;
      esac
    fi

    echo "t3code-serve-refresh: moving T3 Code server to $installed (port $expectedPort, lan=$expectedLan)." >&2
    /bin/launchctl kickstart -k "$label" || exit 1

    waited=0
    while [ "$waited" -lt 60 ]; do
      /bin/sleep 2
      waited=$((waited + 2))
      read_runtime
      running=$(probe_ready)
      if [ "$running" = "$installed" ] && [ -n "$runtime_pid" ] \
        && [ "$runtime_comm" = "$stableExe" ] \
        && [ "$runtime_port" = "$expectedPort" ] \
        && [ "$runtime_lan" = "$expectedLan" ]; then
        echo "t3code-serve-refresh: now serving $installed on port $expectedPort (lan=$expectedLan)." >&2
        exit 0
      fi
    done

    echo "t3code-serve-refresh: not serving $installed after ''${waited}s (last seen: ''${running:-unreachable}); see ~/Library/Logs/t3code-serve.log." >&2
    exit 1
  '';

in
{
  # OrbStack is a user application, not a root daemon. The server already
  # creates an Aqua session automatically for Orca, so a LaunchAgent
  # is the reliable reboot path here as well. It is deliberately one-shot:
  # every external operation in the wrapper is bounded, and a prerequisite
  # failure waits for the next login or switch instead of retrying forever.
  launchd.agents.orbstack = {
    enable = true;
    config = {
      ProgramArguments = [ "${orbstackStart}" ];
      RunAtLoad = true;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/orbstack.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/orbstack.log";
    };
  };

  # The vendor LaunchAgent is disabled by the system activation. This wrapper
  # is the only unattended host path and cannot start before PF publishes a
  # ready generation for the current WireGuard interface.
  launchd.agents.rustdesk-direct-host = {
    enable = true;
    config = {
      ProgramArguments = [ "${rustdeskDirectHost}" ];
      RunAtLoad = true;
      KeepAlive.SuccessfulExit = false;
      ThrottleInterval = 10;
      ProcessType = "Background";
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/rustdesk-direct-host.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/rustdesk-direct-host.log";
    };
  };

  # OrbStack reads standard dockerd configuration from this path. The local
  # logging driver rotates compact container logs by default, and the BuildKit
  # GC reserve keeps 50 GB of reusable build cache while still allowing the
  # daemon to reclaim everything above it under pressure. `force` replaces the
  # mutable empty file created by OrbStack.
  home.file.".orbstack/config/docker.json" = {
    source = orbstackDockerConfig;
    force = true;
  };

  # The Orca runtime, headless, for the whole time the machine is up.
  #
  # `orca serve` is upstream's answer for a host that should run without a
  # desktop window. The client is only the UI: this side owns the projects,
  # worktrees, terminals and agent processes, and uses this machine's PATH,
  # home directory and credentials rather than the client's.
  #
  # It is an Electron application, so it needs an Aqua session — and a
  # LaunchAgent gets one only at console login. That is the whole reason
  # automatic login is turned on for this role
  # (modules/roles/darwin-server.nix); everything else this machine runs is a
  # root daemon precisely so it does not need any of that.
  #
  # It binds 0.0.0.0. There is no flag to narrow that — --pairing-address only
  # changes the address handed to clients — so what keeps this off other
  # networks is the network, not the runtime. Upstream is explicit that the port
  # must not be forwarded to the public internet.

  launchd.agents.orca-serve = lib.mkIf cfg.enable {
    enable = true;

    # The `gui` domain, which is home-manager's default and so is not written
    # here — this comment is.
    #
    # `domain = "user"` with `LimitLoadToSessionType = "Background"` was the
    # first attempt, on the reasoning that the user domain is not tied to the
    # window server. It loads at switch time and does not survive a reboot:
    # ~/Library/LaunchAgents is read when a session is created, and with nobody
    # logged in there is no session to read it. Verified on the machine — after
    # an unattended reboot the plist was in place and `launchctl print
    # user/<uid>/…orca-serve` found no such service.
    #
    # So the Aqua session has to exist, which is what automatic login is for
    # (modules/roles/darwin-server.nix). Given that it does exist, the default
    # domain is the known-good path: it is where home-manager's own gpg-agent-ssh
    # agent lives and demonstrably works.
    config = {
      # No /bin/wait4path here. home-manager wraps ProgramArguments in exactly
      # that guard already (`waitForNixStore`, on by default), and writing it
      # again nests one inside the other — visible in the gpg-agent-ssh plist
      # this repository generates today, which is double-wrapped for that
      # reason.
      ProgramArguments = [ "${orcaServe}" ];
      RunAtLoad = true;

      # Restart on failure, not on a clean stop. The wrapper turns the one
      # failure worth not retrying into a clean stop.
      KeepAlive.SuccessfulExit = false;
      ThrottleInterval = 10;

      # Without ProcessType, launchd classifies the agent as Standard and
      # applies light CPU/I/O throttling plus timer coalescing. Run Orca as
      # Interactive with uncoalesced timers so contention does not stall PTY
      # and checkpoint loops (user agents cannot raise nice below 0).
      ProcessType = "Interactive";
      LegacyTimers = true;

      # Where the readiness line lands: `orca_server_ready` carries the bound
      # endpoint, the advertised endpoint and the pairing URL, and there is
      # nowhere else to read it on a machine with no window.
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/orca-serve.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/orca-serve.log";
    };
  };

  # Every switch, after the agent itself is in place. nix-darwin runs its
  # Homebrew step before home-manager's activation, so the bundle is final by
  # the time this looks at it, and a switch that installed nothing new finds
  # the versions equal and does nothing. A failed swap is reported, not fatal:
  # the configuration was applied, and what is wrong is a running process.
  home.activation.orcaServeRefresh = lib.mkIf cfg.enable (
    lib.hm.dag.entryAfter [ "setupLaunchAgents" ] ''
      run ${orcaServeRefresh} || warnEcho "Orca server was not moved to the installed version; see above."
    ''
  );

  # Ensure herdr-core is started in the Aqua session at login and smoothly
  # restarted into the current Nix store generation on switch while keeping
  # running terminal holder processes alive.
  launchd.agents.herdr-core = {
    enable = true;
    config = {
      ProgramArguments = [ "${herdrCoreStart}" ];
      RunAtLoad = true;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/herdr-core-start.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/herdr-core-start.log";
    };
  };

  home.activation.herdrCoreRefresh =
    lib.hm.dag.entryAfter
      [
        "setupLaunchAgents"
        "herdrCoreBundle"
      ]
      ''
        run ${herdrCoreStart} || warnEcho "herdr-core server was not moved to the installed version; see ~/Library/Logs/herdr-core-start.log."
      '';

  home.activation.t3codeStableBinary = lib.mkIf t3Cfg.enable (
    lib.hm.dag.entryBetween [ "setupLaunchAgents" ] [ "writeBoundary" ] ''
      src_dir="${pkgs.t3code-cli}/libexec/t3"
      dst_dir=${lib.escapeShellArg t3StableDir}
      dst=${lib.escapeShellArg t3StableExe}

      if ! /usr/bin/cmp -s "$src_dir/t3" "$dst"; then
        run /bin/mkdir -p "$dst_dir"
        run /bin/cp "$src_dir/t3" "$dst.new"
        run /bin/chmod 0755 "$dst.new"
        run /bin/mv -f "$dst.new" "$dst"
      fi

      src_serve="${t3codeServe}"
      dst_serve=${lib.escapeShellArg t3StableServe}
      if ! /usr/bin/cmp -s "$src_serve" "$dst_serve"; then
        run /bin/mkdir -p "$dst_dir"
        run /bin/cp "$src_serve" "$dst_serve.new"
        run /bin/chmod 0755 "$dst_serve.new"
        run /bin/mv -f "$dst_serve.new" "$dst_serve"
      fi

      for entry in client node_modules resource-monitor; do
        target="$src_dir/$entry"
        link="$dst_dir/$entry"
        if [ -e "$link" ] && [ ! -L "$link" ]; then
          run /bin/rm -rf "$link"
        fi
        current=$(/usr/bin/readlink "$link" 2>/dev/null || true)
        if [ "$current" != "$target" ]; then
          run /bin/mkdir -p "$dst_dir"
          run /bin/ln -sfn "$target" "$link"
        fi
      done
    ''
  );

  # Point the plist at the stable copied launcher (~/.local/libexec/t3/t3code-serve)
  # rather than a /nix/store path so nixpkgs updates that rebuild stdenv do not
  # rewrite the plist and bounce a healthy server. Restart only when the script
  # text itself changes (via restartTriggers) or when t3codeServeRefresh detects a
  # version/config mismatch. `/bin/sh -> /bin/bash -> t3` preserves TCC attribution.
  launchd.agents.t3code-serve = lib.mkIf t3Cfg.enable {
    enable = true;
    restartTriggers = [ (builtins.hashString "sha256" t3codeServeText) ];
    config = {
      ProgramArguments = [ t3StableServe ];
      WorkingDirectory = config.home.homeDirectory;
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 10;
      ExitTimeOut = 90;
      ProcessType = "Interactive";
      LegacyTimers = true;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/t3code-serve.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/t3code-serve.log";
    };
  };

  home.activation.t3codeServeRefresh = lib.mkIf t3Cfg.enable (
    lib.hm.dag.entryAfter
      [
        "setupLaunchAgents"
        "t3codeStableBinary"
      ]
      ''
        run ${t3codeServeRefresh} || warnEcho "T3 Code server was not moved to the installed version; see ~/Library/Logs/t3code-serve.log."
      ''
  );

  # A pinentry that can both remember and ask.
  #
  # pinentry-mac is right on a laptop and wrong here. It draws its dialog on the
  # console, so over SSH the prompt is invisible and the request waits forever —
  # `ssh -T git@github.com` stops at "Server accepts key" and a commit stops at
  # nothing at all. Its "Save in Keychain" is its own feature, implemented
  # against Keychain Services; the upstream pinentries have no such code. Losing
  # it is the point of the preset below.
  #
  # pkgs/pinentry-keychain: keychain first, and pinentry-tty behind it. tty
  # rather than curses for that fallback — this machine is only ever a remote
  # shell, and a plain prompt beats a full-screen one there. When there is no
  # terminal at all it fails immediately instead of hanging, which is the
  # failure worth having.
  #
  # `program` is named because `writeScriptBin` sets no `meta.mainProgram`, and
  # home-manager would otherwise look for a binary called `pinentry`.
  services.gpg-agent.pinentry.package = lib.mkForce pkgs.pinentry-keychain;
  services.gpg-agent.pinentry.program = lib.mkForce "pinentry-keychain";

  # Unlock the login keychain that automatic login leaves locked. See the
  # script above for why this is needed at all.
  #
  # An agent rather than a daemon, and in the default `gui` domain: a keychain
  # is unlocked for a session, and the session this has to reach is the Aqua one
  # that automatic login just created. RunAtLoad and nothing else — it is one
  # command, and there is no process to keep alive.
  #
  # Not covered: the keychain locks again on sleep if that setting is on. The
  # machine this runs on is configured never to sleep on power, so that has not
  # come up.
  launchd.agents.unlock-login-keychain = lib.mkIf autoLogin.enable {
    enable = true;
    config = {
      ProgramArguments = [ "${unlockKeychain}" ];
      RunAtLoad = true;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/unlock-login-keychain.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/unlock-login-keychain.log";
    };
  };

  # Unattended server sessions over SSH or interactive zsh sessions get their own
  # security context, separate from the Aqua GUI session. Unlock the login keychain
  # and ensure a valid 1Password CLI session token on shell initialization.
  programs.zsh.envExtra = lib.mkIf autoLogin.enable ''
    if [[ -o interactive ]] || [ -n "''${SSH_CONNECTION:-}''${SSH_CLIENT:-}''${SSH_TTY:-}" ]; then
      ${unlockKeychain}
      . ${ensureOpSession}

      op() {
        TMPDIR="''${_DARWIN_USER_TEMP_DIR:-$(/usr/bin/getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)}" ${pkgs._1password-cli}/bin/op "$@"
      }
    fi
  '';

  # No authorized_keys handling here, of either kind. The file is not declared
  # (`users.users.<name>.openssh.authorizedKeys`) because this repository is
  # public and one key is the SSH identity of every machine — see
  # docs/decisions/0026-sshd-on-the-server-mac.md — and there is no activation
  # notice about it either, because installing your own key on your own machine
  # is not something this configuration has a stake in. sshd is declared here;
  # who is allowed through it is not.

  # Rust uses one official toolchain assembled by the rust-overlay source
  # pinned in flake.lock: `stable.latest` follows the newest stable release
  # the locked overlay knows, so `nix run .#update-packages` moves it with the
  # input rather than a version literal here. The source is imported as a
  # plain overlay, not as another flake package graph, and its checked-in
  # component hashes keep evaluation pure.
  #
  # One combined derivation supplies rustc, cargo, rustfmt, Clippy,
  # rust-analyzer, rust-src, and the two wasm standard-library targets. This
  # prevents separately selected nixpkgs packages from drifting across Rust
  # releases while retaining IDE standard-library navigation and the existing
  # wasm build support.
  #
  # rustup remains intentionally absent: it would download mutable toolchains
  # into ~/.rustup at runtime, outside the version pinned by this repository.
  #
  # terraform-ls is HashiCorp's own and, unlike terraform itself, is still
  # MPL-2.0 — so it needs no allowUnfreePredicate entry. It shells out to
  # `terraform` for validation, and finds the one from home/darwin.nix.
  home.packages = [
    rustToolchain
    cargoBuildWrapper
    goBuildWrapper
    pkgs.terraform-ls
  ]
  ++ lib.optionals t3Cfg.enable [ t3StableWrapper ];
}
