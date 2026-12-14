# home-manager configuration for every Mac.
#
# Desktop applications are not here — they belong to the laptop role, in
# home/roles/darwin-laptop.nix.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  googleCloudSdk = pkgs.google-cloud-sdk.withExtraComponents [
    pkgs.google-cloud-sdk.components.gke-gcloud-auth-plugin
  ];

  # OMP's upstream binary carries a Developer ID signature, so its code
  # identity is already stable across releases. Its path is not: TCC records a
  # command-line tool by the real path it resolves to, and every release lands
  # in a new /nix/store directory. Where omp is itself the responsible process
  # (the server logged such prompts for 18.4.0 and again for 18.4.1), each
  # update therefore asked again.
  # Activation copies the binary to this fixed file and the `omp` on PATH
  # (home/omp-launcher.nix) execs that file, so one grant keeps matching the
  # next release too.
  ompStablePath = "${config.home.homeDirectory}/.local/libexec/omp/omp";
  ompStable = import ./omp-launcher.nix {
    inherit (pkgs) writeText writeTextFile;
    inherit (pkgs.stdenv.hostPlatform) isDarwin;
    sops = lib.getExe pkgs.sops;
  } ompStablePath;
  # Moving the binary out of /nix/store hides Nix ownership from OMP's path
  # check (`update-cli.ts`), making OMP treat the copy as a self-updating
  # standalone install. OMP also checks `<prefix>/manager.json` two levels above
  # `realpath(process.execPath)`, which for `~/.local/libexec/omp/omp` is
  # `~/.local/libexec/manager.json`.

  # herdr-core's macOS release ships `Herdr Core.app` signed with Developer ID
  # (`dev.herdr.core`, team 2W9652Q7QR) and uses `responsibility_spawnattrs_setdisclaim`
  # so the core and holder processes own TCC permissions independently of the
  # launching app or sshd. Activation installs the signed bundle into its
  # upstream fixed path (`~/.local/share/herdr-core/active/Herdr Core.app`) via
  # `--hc-install-bundle`, and `herdr-core`/`hc` on PATH exec that bundle.
  herdrCoreBase = "${config.home.homeDirectory}/.local/share/herdr-core";
  herdrCoreEntry = "${config.home.homeDirectory}/.local/libexec/herdr-core/herdr-core";
  herdrCoreActiveExe = "${herdrCoreBase}/active/Herdr Core.app/Contents/MacOS/herdr-core";
  herdrCoreCurrentExe = "${herdrCoreBase}/current/Contents/MacOS/herdr-core";
  herdrCoreStable = pkgs.runCommand "herdr-core-launcher" { } ''
    mkdir -p "$out/bin"
    cat > "$out/bin/herdr-core" <<'EOF'
    #!/bin/sh
    exec ${lib.escapeShellArg herdrCoreCurrentExe} "$@"
    EOF
    sed -i 's/^    //' "$out/bin/herdr-core"
    chmod 0755 "$out/bin/herdr-core"
    ln -s herdr-core "$out/bin/hc"
  '';

  # One key does everything: SSH authentication, git commit signing, and the
  # PGP signing that Arch packaging needs. The GPG key's authentication subkey
  # is served to SSH by gpg-agent, so there is no separate SSH keypair to
  # create, back up or register per machine — moving the key moves all three.
  #
  # The cost is that macOS points everything at its own ssh-agent. launchd
  # publishes that socket through SSH_AUTH_SOCK to every process in the login
  # session, GUI apps included, so redirecting it takes three measures below —
  # the same three every guide to this setup lists, only declared rather than
  # pasted into a shell profile.
  #
  # This is the socket gpg-agent actually listens on: GnuPG keeps it in the
  # home directory, and `gpgconf --list-dirs agent-ssh-socket` is how the world
  # finds it. Spelled out here rather than asked at run time because it has to
  # go into files at build time.
  #
  # Explicitly *not* home-manager's socket. `services.gpg-agent` on darwin
  # defines a LaunchAgent that runs `gpg-agent --supervised` behind launchd
  # sockets under /private/var/run — but --supervised implements systemd's
  # socket activation protocol, which wants LISTEN_FDS in the environment and a
  # listening socket on file descriptor 3. launchd hands sockets over its own
  # API instead, so the job dies the moment it starts, every time:
  #
  #   Fatal: file descriptor 3 must be valid in --supervised mode
  #          if LISTEN_FDNAMES is not set
  #
  # and launchd, having created the socket files before running the job, leaves
  # them sitting there answering nothing. Pointing at them does not fail — it
  # hangs, which is the worst way for this to be wrong. That job is turned off
  # below and GnuPG's own startup path used instead.
  sshAuthSock = "${config.programs.gpg.homedir}/S.gpg-agent.ssh";

  keepAlwaysOn = config.local.herdrKeep.alwaysOnDaemon;
  herdrKeepdStableDir = "${config.home.homeDirectory}/.local/libexec/herdr-keepd";
  herdrKeepdStableExe = "${herdrKeepdStableDir}/herdr-keepd";
  herdrKeepdStableSupervisor = "${herdrKeepdStableDir}/herdr-keepd-supervisor";
  herdrKeepdStableServe = "${herdrKeepdStableDir}/herdr-keepd-serve";

  # Immutable single-purpose native supervisor installed once at
  # `~/.local/libexec/herdr-keepd/herdr-keepd-supervisor`.
  # It links only `/usr/lib/libSystem.B.dylib`, hardcodes spawning
  # `<pw_dir>/.local/libexec/herdr-keepd/herdr-keepd serve --session default`,
  # and stays the parent process so macOS TCC attributes `herdr-keepd` (and
  # its child `git`/`gh`/`hc` processes) to this unchanged supervisor binary
  # even across future `herdr-keepd` and `nixpkgs` updates.
  herdrKeepdSupervisor =
    pkgs.runCommand "herdr-keepd-supervisor" { nativeBuildInputs = [ pkgs.stdenv.cc ]; }
      ''
        cat > main.c <<'EOF'
        #include <errno.h>
        #include <limits.h>
        #include <pwd.h>
        #include <signal.h>
        #include <spawn.h>
        #include <stdio.h>
        #include <string.h>
        #include <sys/wait.h>
        #include <unistd.h>

        extern char **environ;

        static volatile sig_atomic_t g_child_pid = -1;

        static void forward_signal(int sig) {
          pid_t child = (pid_t)g_child_pid;
          if (child > 0) {
            (void)kill(child, sig);
          }
        }

        int main(void) {
          struct passwd *pw = getpwuid(getuid());
          if (!pw || !pw->pw_dir || pw->pw_dir[0] != '/') {
            fprintf(stderr, "herdr-keepd-supervisor: failed to resolve pw_dir\n");
            return 111;
          }

          char exe_path[PATH_MAX];
          int n = snprintf(exe_path, sizeof(exe_path), "%s/.local/libexec/herdr-keepd/herdr-keepd", pw->pw_dir);
          if (n <= 0 || (size_t)n >= sizeof(exe_path)) {
            fprintf(stderr, "herdr-keepd-supervisor: executable path too long\n");
            return 111;
          }

          static char arg_serve[] = "serve";
          static char arg_flag[] = "--session";
          static char arg_sess[] = "default";
          char *child_argv[] = { exe_path, arg_serve, arg_flag, arg_sess, NULL };

          static const int kSignals[] = { SIGTERM, SIGINT, SIGHUP, SIGUSR1, SIGUSR2 };
          sigset_t block_set, prev_set;
          sigemptyset(&block_set);
          for (size_t i = 0; i < sizeof(kSignals) / sizeof(kSignals[0]); i++) {
            sigaddset(&block_set, kSignals[i]);
          }
          if (sigprocmask(SIG_BLOCK, &block_set, &prev_set) != 0) {
            perror("herdr-keepd-supervisor: sigprocmask(SIG_BLOCK)");
            return 111;
          }

          posix_spawnattr_t attr;
          int rc = posix_spawnattr_init(&attr);
          if (rc != 0) {
            fprintf(stderr, "herdr-keepd-supervisor: posix_spawnattr_init: %s\n", strerror(rc));
            (void)sigprocmask(SIG_SETMASK, &prev_set, NULL);
            return 111;
          }
          rc = posix_spawnattr_setsigmask(&attr, &prev_set);
          if (rc == 0) {
            rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK);
          }
          if (rc != 0) {
            fprintf(stderr, "herdr-keepd-supervisor: posix_spawnattr setup: %s\n", strerror(rc));
            (void)posix_spawnattr_destroy(&attr);
            (void)sigprocmask(SIG_SETMASK, &prev_set, NULL);
            return 111;
          }

          pid_t child = -1;
          rc = posix_spawn(&child, exe_path, NULL, &attr, child_argv, environ);
          (void)posix_spawnattr_destroy(&attr);
          if (rc != 0 || child <= 0) {
            fprintf(stderr, "herdr-keepd-supervisor: posix_spawn(%s): %s\n", exe_path, strerror(rc));
            (void)sigprocmask(SIG_SETMASK, &prev_set, NULL);
            return 127;
          }

          g_child_pid = (sig_atomic_t)child;

          struct sigaction sa;
          memset(&sa, 0, sizeof(sa));
          sa.sa_handler = forward_signal;
          sigemptyset(&sa.sa_mask);
          sa.sa_flags = 0;
          for (size_t i = 0; i < sizeof(kSignals) / sizeof(kSignals[0]); i++) {
            (void)sigaction(kSignals[i], &sa, NULL);
          }

          if (sigprocmask(SIG_SETMASK, &prev_set, NULL) != 0) {
            perror("herdr-keepd-supervisor: sigprocmask(SIG_SETMASK)");
          }

          int status = 0;
          for (;;) {
            pid_t w = waitpid(child, &status, 0);
            if (w == child) break;
            if (w < 0 && errno == EINTR) continue;
            fprintf(stderr, "herdr-keepd-supervisor: waitpid failed: %s\n", strerror(errno));
            return 111;
          }

          if (WIFEXITED(status)) return WEXITSTATUS(status);
          if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
          return 1;
        }
        EOF
        sed -i 's/^      //' main.c
        mkdir -p "$out/bin"
        "$CC" -O2 -Wall -Wextra -Werror main.c -o "$out/bin/herdr-keepd-supervisor"
      '';

  # Keep `herdr-keepd` and its launchd wrapper at fixed paths outside /nix/store so
  # macOS TCC Full Disk Access grants attach permanently to the immutable
  # ~/.local/libexec/herdr-keepd/herdr-keepd-supervisor via `/bin/bash -> exec supervisor`,
  # and neither nixpkgs updates nor herdr-keepd bumps lose TCC attribution.
  herdrKeepdStable = pkgs.runCommand "herdr-keepd-launcher" { } ''
    mkdir -p "$out/bin"
    cat > "$out/bin/herdr-keepd" <<'EOF'
    #!/bin/sh
    exec ${lib.escapeShellArg herdrKeepdStableExe} "$@"
    EOF
    sed -i 's/^    //' "$out/bin/herdr-keepd"
    chmod 0755 "$out/bin/herdr-keepd"
  '';

  tcc = import ./tcc-responsible.nix { inherit (pkgs) writeTextFile; };
  herdrKeepdServeText = ''
    set -u

    export PATH=/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
    export SSH_AUTH_SOCK=${lib.escapeShellArg sshAuthSock}
    unset SSH_CONNECTION SSH_CLIENT SSH_TTY

    if [ -S "$HOME/.local/state/herdr-keepd/default/daemon.sock" ] || [ -f "$HOME/.local/state/herdr-keepd/default/ws.json" ]; then
      ${lib.escapeShellArg herdrKeepdStableExe} stop --session default >/dev/null 2>&1 || true
    fi
    exec ${lib.escapeShellArg herdrKeepdStableSupervisor}
  '';
  herdrKeepdServe = tcc.writeLaunchdScript "herdr-keepd-serve" herdrKeepdServeText;

  herdrKeepdRefresh = pkgs.writeShellScript "herdr-keepd-refresh" ''
    set -u
    label=gui/$(/usr/bin/id -u)/${
      config.launchd.agents.herdr-keepd.config.Label or "org.nix-community.home.herdr-keepd"
    }
    jq=${lib.getExe pkgs.jq}
    installed=${lib.escapeShellArg pkgs.herdr-keepd.version}
    stableExe=${lib.escapeShellArg herdrKeepdStableExe}
    supervisorExe=${lib.escapeShellArg herdrKeepdStableSupervisor}
    stampDir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
    verifiedStamp="$stampDir/herdr-keepd-verified"

    lcPrint=$(/bin/launchctl print "$label" 2>/dev/null) || exit 0
    lcPid=$(printf '%s\n' "$lcPrint" | /usr/bin/awk '/pid = / { print $3; exit }')
    if [ -n "$lcPid" ] && [ -r "$verifiedStamp" ]; then
      IFS='|' read -r sLcPid sPid sRest < "$verifiedStamp" || true
      if [ "$sLcPid" = "$lcPid" ] && [ -n "$sPid" ] && /bin/kill -0 "$sPid" 2>/dev/null \
        && [ "$sRest" = "$installed|$stableExe|$supervisorExe" ]; then
        exit 0
      fi
    fi

    read_status() {
      st_json=$("$stableExe" status --json 2>/dev/null || true)
      running=$(printf '%s\n' "$st_json" | "$jq" -r '.running // false' 2>/dev/null || true)
      ver=$(printf '%s\n' "$st_json" | "$jq" -r '.ws.version // empty' 2>/dev/null || true)
      pid=$(printf '%s\n' "$st_json" | "$jq" -r '.ws.pid // .pid // empty' 2>/dev/null || true)
      comm=""
      ppid=""
      pcomm=""
      if [ -n "$pid" ] && /bin/kill -0 "$pid" 2>/dev/null; then
        comm=$(/bin/ps -p "$pid" -o comm= 2>/dev/null | /usr/bin/sed 's/^ *//' || true)
        ppid=$(/bin/ps -p "$pid" -o ppid= 2>/dev/null | /usr/bin/tr -d ' ' || true)
        if [ -n "$ppid" ] && /bin/kill -0 "$ppid" 2>/dev/null; then
          pcomm=$(/bin/ps -p "$ppid" -o comm= 2>/dev/null | /usr/bin/sed 's/^ *//' || true)
        fi
      fi
    }

    write_verified() {
      if [ -n "$lcPid" ] && [ -n "$pid" ]; then
        /bin/mkdir -p "$stampDir"
        printf '%s\n' "$lcPid|$pid|$installed|$stableExe|$supervisorExe" > "$verifiedStamp"
      fi
    }

    read_status
    if [ "$running" = "true" ] && [ "$ver" = "$installed" ] && [ "$comm" = "$stableExe" ] && [ "$pcomm" = "$supervisorExe" ]; then
      write_verified
      exit 0
    fi

    echo "herdr-keepd-refresh: moving herdr-keepd to $installed ($stableExe via $supervisorExe)." >&2
    "$stableExe" stop --session default >/dev/null 2>&1 || true
    /bin/launchctl kickstart -k "$label" || exit 1
    lcPrint=$(/bin/launchctl print "$label" 2>/dev/null || true)
    lcPid=$(printf '%s\n' "$lcPrint" | /usr/bin/awk '/pid = / { print $3; exit }')

    waited=0
    while [ "$waited" -lt 20 ]; do
      /bin/sleep 1
      waited=$((waited + 1))
      read_status
      if [ "$running" = "true" ] && [ "$ver" = "$installed" ] && [ "$comm" = "$stableExe" ] && [ "$pcomm" = "$supervisorExe" ]; then
        write_verified
        echo "herdr-keepd-refresh: now serving $installed via $supervisorExe -> $stableExe." >&2
        exit 0
      fi
    done

    echo "herdr-keepd-refresh: not serving $installed from $supervisorExe -> $stableExe after ''${waited}s; see ~/Library/Logs/herdr-keepd.log." >&2
    exit 1
  '';

  # gpg-agent holds every secret key but offers only the ones it has been told
  # to offer, and what it wants is a keygrip — a value that comes into being
  # when the key lands on the machine, so it can never be written down here.
  # Reading it back out of the keyring is what removes the last manual step:
  # whichever authentication-capable key is present gets marked, and a second
  # run changes nothing.
  #
  # The mark lives in the private key file as a `Use-for-ssh` attribute, set
  # through gpg-connect-agent's KEYATTR. Appending the keygrip to
  # ~/.gnupg/sshcontrol still works and is what most guides say, but GnuPG's
  # own manual has called that file "deprecated in favor of the "Use-for-ssh"
  # attribute in the key files" since 2.3.7.
  gpgSshAuthorize = pkgs.writeShellApplication {
    name = "gpg-ssh-authorize";
    # writeShellApplication builds PATH out of runtimeInputs alone, so every
    # command the script uses has to be named here — gawk and gnugrep included.
    # Leaving them out is not a build error: shellcheck does not resolve
    # commands, so the first sign is `awk: command not found` at run time.
    runtimeInputs = [
      pkgs.gnupg
      pkgs.gawk
      pkgs.gnugrep
    ];
    text = ''
      # Two steps rather than one pipeline. gpg exits non-zero when the keyring
      # holds no secret key at all, which is an ordinary outcome and has to be
      # tolerated — but `|| true` over the whole pipeline would tolerate awk
      # failing too, and an empty result then reads as "no key found" and sends
      # the reader off to import a key they already have. Only gpg is excused.
      keys=$(gpg --list-secret-keys --with-keygrip --with-colons 2>/dev/null || true)

      # Field 12 of a sec/ssb record is that key's capabilities, where `a` means
      # authentication; the grp record following it carries its keygrip. So this
      # prints the keygrip of every key allowed to authenticate, and nothing else.
      grips=$(printf '%s\n' "$keys" |
        awk -F: '$1 == "sec" || $1 == "ssb" { auth = ($12 ~ /a/) }
                 $1 == "grp" && auth        { print $10 }')

      if [ -z "$grips" ]; then
        echo "gpg-ssh-authorize: no authentication-capable secret key found." >&2
        echo "gpg-ssh-authorize: import one, then run this again." >&2
        exit 0
      fi

      while IFS= read -r grip; do
        [ -n "$grip" ] || continue

        # The attribute name keeps its trailing colon: KEYATTR addresses the
        # raw field name as it appears in the key file. Reading it first means
        # a run with nothing to do writes nothing.
        if gpg-connect-agent "KEYATTR $grip Use-for-ssh:" /bye 2>/dev/null |
          grep -q '^D yes'; then
          continue
        fi

        gpg-connect-agent "KEYATTR $grip Use-for-ssh: yes" /bye >/dev/null
      done <<<"$grips"
    '';
  };

  # `grok` reads GROK_XAI_API_BASE_URL and XAI_API_KEY from the environment.
  # A shell gets them from ~/.config/agents/env.sh via .zshenv. launchd and
  # other scrubbed parents do not, so load that file when neither variable
  # is already set, then exec the signed binary.
  grok = pkgs.writeShellScriptBin "grok" ''
    if [ -z "''${GROK_XAI_API_BASE_URL+set}" ] && [ -z "''${XAI_API_KEY+set}" ] \
      && [ -n "''${HOME:-}" ] && [ -r "$HOME/.config/agents/env.sh" ]; then
      . "$HOME/.config/agents/env.sh"
    fi
    exec ${lib.getExe pkgs.grok-cli} "$@"
  '';
in
{
  imports = [
    ./camofox.nix
    ./keyboard.nix
  ];

  # Keep Coder's generated host stanzas out of Home Manager's ~/.ssh/config.
  # The absolute path also works for non-interactive Coder invocations.
  home.sessionVariables.CODER_SSH_CONFIG_FILE = "${config.home.homeDirectory}/.ssh/coder-config";

  # Reclaim ~/.ssh/config without colliding with an existing backup even if an
  # external tool (e.g. Coder) replaced the managed symlink with a regular file.
  home.file.".ssh/config".force = true;

  home.file.".local/libexec/manager.json".text = ''
    {"manager":"nix"}
  '';

  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;

    # OrbStack and Coder own dynamic SSH fragments. Including their files keeps
    # ~/.ssh/config exclusively Home Manager-owned; Coder otherwise replaces
    # the managed symlink when `coder config-ssh` updates its host stanzas.
    includes = [
      "~/.orbstack/ssh/config"
      "~/.ssh/coder-config"
    ];

    settings."*" = {
      # Measure one. ssh reads this file no matter who launched it, so this
      # covers anything that shells out to the ssh binary — including the GUI
      # applications that never see a shell's environment.
      IdentityAgent = sshAuthSock;

      # Upstream's defaults, kept verbatim. AddKeysToAgent and UseKeychain are
      # gone: they belong to macOS's ssh-agent, which is no longer in the path.
      ForwardAgent = false;
      Compression = false;
      ServerAliveInterval = 0;
      ServerAliveCountMax = 3;
      HashKnownHosts = false;
      UserKnownHostsFile = "~/.ssh/known_hosts";
      ControlMaster = "no";
      ControlPath = "~/.ssh/master-%r@%n:%p";
      ControlPersist = "no";

      # Forward the same UTF-8 locale when this Mac connects to another SSH
      # server. Managed Macs pin their own value server-side with SetEnv.
      SendEnv = [
        "LANG"
        "LC_*"
      ];
    };
  };

  # Home Manager session variables cover shells. Publish the same Coder path
  # through launchd so GUI and other non-shell invocations inherit it too.
  launchd.agents.coder-ssh-config-environment = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/launchctl"
        "setenv"
        "CODER_SSH_CONFIG_FILE"
        "${config.home.homeDirectory}/.ssh/coder-config"
      ];
      RunAtLoad = true;
    };
  };

  launchd.agents.herdr-keepd = lib.mkIf keepAlwaysOn {
    enable = true;
    restartTriggers = [ (builtins.hashString "sha256" herdrKeepdServeText) ];
    config = {
      ProgramArguments = [ herdrKeepdStableServe ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 5;
      ProcessType = "Interactive";
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/herdr-keepd.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/herdr-keepd.log";
    };
  };

  # Measures two and three, which have to happen together and in this order.
  #
  # Two: start the agent. Nothing else will. gpg starts it on demand, but ssh
  # has no idea gpg-agent exists — it opens the socket or gives up — so at
  # login, before any gpg command has run, there is nothing to connect to.
  # `gpgconf --launch` is GnuPG's own answer to this and is what every writeup
  # of this setup puts in a shell profile; a LaunchAgent is where it belongs
  # when the goal is for it to hold for the whole session, not per terminal.
  #
  # Three: publish the socket. home-manager exports SSH_AUTH_SOCK from shell
  # init, which reaches terminals and nothing else, because launchd-started
  # applications never read a shell profile. `launchctl setenv` sets it for the
  # login session, so whatever reads the variable directly finds gpg-agent too.
  #
  # wait4path because /nix/store is on a volume that need not be mounted yet
  # when LaunchAgents start — the same guard home-manager puts on its own.
  launchd.agents.gpg-agent-ssh = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        "/bin/wait4path /nix/store && exec ${pkgs.writeShellScript "gpg-agent-ssh-bootstrap" ''
          ${pkgs.gnupg}/bin/gpgconf --launch gpg-agent
          /bin/launchctl setenv SSH_AUTH_SOCK ${sshAuthSock}
        ''}"
      ];
      RunAtLoad = true;
    };
  };

  # Periodically verify Google Cloud ADC token validity every 6 hours
  launchd.agents.gcloud-adc-check = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        "/bin/wait4path /nix/store && exec ${pkgs.writeShellScript "gcloud-adc-check" ''
          if ${googleCloudSdk}/bin/gcloud auth application-default print-access-token >/dev/null 2>&1; then
            exit 0
          fi
          /usr/bin/osascript -e 'display notification "Google Cloud ADC 인증이 만료되었습니다. 터미널에서 갱신을 진행해주세요." with title "Google Cloud ADC"'
        ''}"
      ];
      RunAtLoad = true;
      StartInterval = 21600;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gcloud-adc-check.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gcloud-adc-check.log";
    };
  };

  # See the note on sshAuthSock: this LaunchAgent cannot work on macOS, and its
  # sockets are worse than absent because connecting to one hangs. Everything
  # else services.gpg-agent does — writing gpg-agent.conf, exporting
  # SSH_AUTH_SOCK from shell init — is unaffected and still wanted.
  launchd.agents.gpg-agent.enable = lib.mkForce false;

  programs.gpg.enable = true;

  # enableSshSupport is what makes the authentication subkey available over the
  # ssh-agent protocol. pinentry_mac is the GPGTools build, so the passphrase
  # goes into the login keychain and is asked for once — covering SSH and
  # signing alike, since they are now the same key.
  services.gpg-agent = {
    enable = true;
    enableSshSupport = true;
    pinentry.package = pkgs.pinentry_mac;
    # These only govern the window before the passphrase reaches the keychain,
    # or if "Save in Keychain" is declined. Once stored, pinentry fetches it
    # silently on every expiry and the TTLs stop being observable — GPGTools
    # stores it with "always allow", which is why people running
    # default-cache-ttl 0 still get asked only once.
    defaultCacheTtl = 28800;
    maxCacheTtl = 86400;
    # The SSH path has its own pair of timers, and setting only the two above
    # leaves it on gpg-agent's defaults of 1800 and 7200 seconds — which, with
    # enableSshSupport being the point of this block, is the path that matters
    # most. Same values, so the key behaves the same whichever way it is used.
    defaultCacheTtlSsh = 28800;
    maxCacheTtlSsh = 86400;
  };

  targets.darwin.defaults."org.gpgtools.pinentry-mac" = {
    UseKeychain = true;
    DisableKeychain = false;
  };

  # Nothing is generated here. The key is created once, elsewhere, and carried
  # between machines as an exported .asc — which is the whole point of using
  # one key for everything. An activation script cannot prompt for a
  # passphrase, so importing stays manual; everything after the import does
  # not, and is done here. Importing a key and switching, in either order,
  # ends up in the same place.
  home.activation.gpgKey = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    stamp_dir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
    gpg_stamp="$stamp_dir/gpg-ssh-auth.stamp"
    gpg_home=${lib.escapeShellArg config.programs.gpg.homedir}
    gpg_verified=0
    gpg_expected=""
    if [ -d "$gpg_home/private-keys-v1.d" ]; then
      key_files=("$gpg_home/private-keys-v1.d"/*.key)
      if [ -e "''${key_files[0]}" ]; then
        gpg_meta=$(/usr/bin/stat -f '%N:%m:%z' "$gpg_home/pubring.kbx" "$gpg_home/private-keys-v1.d" "''${key_files[@]}" 2>/dev/null | /usr/bin/tr '\n' '|')
        gpg_expected="$gpg_meta${lib.getExe gpgSshAuthorize}"
        if [ -r "$gpg_stamp" ] && [ "$(<"$gpg_stamp")" = "$gpg_expected" ]; then
          gpg_verified=1
        fi
      fi
    fi

    if [ "$gpg_verified" -eq 1 ]; then
      :
    elif ${pkgs.gnupg}/bin/gpg --list-secret-keys --with-colons 2>/dev/null | grep -q '^sec'; then
      ${lib.getExe gpgSshAuthorize}
      if [ -n "$gpg_expected" ] && [ -z "''${DRY_RUN:-}" ]; then
        /bin/mkdir -p "$stamp_dir"
        printf '%s\n' "$gpg_expected" > "$gpg_stamp"
      fi
    else
      echo "" >&2
      echo "  No GPG secret key. Commit signing is on and SSH authenticates" >&2
      echo "  through gpg-agent, so both are inert until a key is imported." >&2
      echo "" >&2
      echo "  Importing an existing key from a backup:" >&2
      echo "" >&2
      echo "    gpg --import secret.asc            # the private key" >&2
      echo "    gpg --import-ownertrust trust.asc  # optional, restores trust" >&2
      echo "" >&2
      echo "  Then mark it ultimately trusted, so gpg treats it as yours:" >&2
      echo "" >&2
      echo "    gpg --edit-key bhyoo@bhyoo.com     # then: trust, 5, y, quit" >&2
      echo "" >&2
      echo "  And hand its authentication subkey to SSH. This finds the key on" >&2
      echo "  its own — there is no keygrip to read off a screen:" >&2
      echo "" >&2
      echo "    gpg-ssh-authorize" >&2
      echo "" >&2
      echo "  Check it took: ssh-add -L should list the key." >&2
      echo "" >&2
      echo "  If there is no key yet, create one with an [A] subkey:" >&2
      echo "" >&2
      echo "    gpg --full-generate-key            # ed25519; the user id must be" >&2
      echo "                                       # Byeonghoon Yoo <bhyoo@bhyoo.com>," >&2
      echo "                                       # or git will not find the key" >&2
      echo "    gpg --edit-key bhyoo@bhyoo.com     # addkey, ECC, Authenticate" >&2
      echo "    gpg-ssh-authorize                  # same step as above" >&2
      echo "" >&2
      echo "  Export it for the other machines:" >&2
      echo "" >&2
      echo "    gpg --armor --export-secret-keys bhyoo@bhyoo.com > secret.asc" >&2
      echo "    gpg --export-ownertrust > trust.asc" >&2
      echo "" >&2
    fi
  '';

  # Replace the file whole, and only when the release changed: running omp
  # processes keep the old inode, and an unchanged file keeps its grant.
  home.activation.herdrKeepdStableBinary =
    lib.hm.dag.entryBetween
      [
        "setupLaunchAgents"
      ]
      [
        "writeBoundary"
      ]
      ''
        stamp_dir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
        sync_stable_bin() {
          local src="$1"
          local dst="$2"
          local stamp="$stamp_dir/$3"
          local src_size expected
          src_size=$(/usr/bin/stat -f '%z' "$src" 2>/dev/null || true)
          expected="$src:$src_size"
          if [ -x "$dst" ] && [ -r "$stamp" ] && [ "$(<"$stamp")" = "$expected" ] \
            && [ "$(/usr/bin/stat -f '%z' "$dst" 2>/dev/null || true)" = "$src_size" ]; then
            return 0
          fi
          if [ ! -x "$dst" ] || ! /usr/bin/cmp -s "$src" "$dst"; then
            run /bin/mkdir -p "$(/usr/bin/dirname "$dst")"
            run /bin/cp "$src" "$dst.new"
            run /bin/chmod 0755 "$dst.new"
            run /bin/mv -f "$dst.new" "$dst"
          fi
          if [ -z "''${DRY_RUN:-}" ]; then
            /bin/mkdir -p "$stamp_dir"
            printf '%s\n' "$expected" > "$stamp"
          fi
        }
        sync_stable_bin ${pkgs.herdr-keepd}/bin/herdr-keepd ${lib.escapeShellArg herdrKeepdStableExe} herdr-keepd.stamp
        ${lib.optionalString keepAlwaysOn ''
          sync_stable_bin ${herdrKeepdServe} ${lib.escapeShellArg herdrKeepdStableServe} herdr-keepd-serve.stamp

          # Install the immutable TCC supervisor once so its Mach-O bytes and
          # ad-hoc cdhash never change across herdr-keepd or nixpkgs updates.
          src_sup=${herdrKeepdSupervisor}/bin/herdr-keepd-supervisor
          dst_sup=${lib.escapeShellArg herdrKeepdStableSupervisor}
          if [ ! -x "$dst_sup" ]; then
            run /bin/mkdir -p ${lib.escapeShellArg herdrKeepdStableDir}
            run /bin/cp "$src_sup" "$dst_sup.new"
            run /bin/chmod 0755 "$dst_sup.new"
            run /bin/mv -f "$dst_sup.new" "$dst_sup"
          fi
        ''}
      '';

  home.activation.herdrKeepdRefresh = lib.mkIf keepAlwaysOn (
    lib.hm.dag.entryAfter
      [
        "setupLaunchAgents"
        "herdrKeepdStableBinary"
        "herdrKeepClient"
      ]
      ''
        run ${herdrKeepdRefresh} || warnEcho "herdr-keepd was not moved to the installed version; see ~/Library/Logs/herdr-keepd.log."
      ''
  );

  home.activation.ompStableBinary = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    stamp_dir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
    src=${pkgs.omp-bin}/bin/omp
    dst=${lib.escapeShellArg ompStablePath}
    stamp="$stamp_dir/omp-bin.stamp"
    src_size=$(/usr/bin/stat -f '%z' "$src" 2>/dev/null || true)
    expected="$src:$src_size"
    if [ -x "$dst" ] && [ -r "$stamp" ] && [ "$(<"$stamp")" = "$expected" ] \
      && [ "$(/usr/bin/stat -f '%z' "$dst" 2>/dev/null || true)" = "$src_size" ]; then
      :
    else
      if [ ! -x "$dst" ] || ! /usr/bin/cmp -s "$src" "$dst"; then
        run /bin/mkdir -p "$(/usr/bin/dirname "$dst")"
        run /bin/cp "$src" "$dst.new"
        run /bin/chmod 0755 "$dst.new"
        run /bin/mv -f "$dst.new" "$dst"
      fi
      if [ -z "''${DRY_RUN:-}" ]; then
        /bin/mkdir -p "$stamp_dir"
        printf '%s\n' "$expected" > "$stamp"
      fi
    fi
  '';

  home.activation.herdrCoreBundle = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    stamp_dir=${lib.escapeShellArg "${config.xdg.stateHome}/nix-managed-agent"}
    src_bundle="${pkgs.herdr-core}/share/herdr-core/bundle"
    src="$src_bundle/Contents/MacOS/herdr-core"
    dst=${lib.escapeShellArg herdrCoreActiveExe}
    entry=${lib.escapeShellArg herdrCoreEntry}
    current=${lib.escapeShellArg herdrCoreCurrentExe}
    stamp="$stamp_dir/herdr-core-bundle.stamp"
    src_size=$(/usr/bin/stat -f '%z' "$src" 2>/dev/null || true)
    expected="$src:$src_size"
    if [ -x "$current" ] && [ -x "$dst" ] && [ -r "$stamp" ] && [ "$(<"$stamp")" = "$expected" ] \
      && [ "$(/usr/bin/stat -f '%z' "$dst" 2>/dev/null || true)" = "$src_size" ]; then
      :
    else
      if [ ! -x "$current" ] || ! /usr/bin/cmp -s "$src" "$dst"; then
        run /bin/mkdir -p "$(/usr/bin/dirname "$entry")"
        if [ -z "''${DRY_RUN:-}" ]; then
          tmp_dir=$(/usr/bin/mktemp -d "/tmp/herdr-core-bundle.XXXXXX")
          /usr/bin/ditto "$src_bundle" "$tmp_dir/Herdr Core.app"
          /bin/chmod -R u+w "$tmp_dir/Herdr Core.app"
          "${pkgs.herdr-core}/bin/herdr-core" --hc-install-bundle \
            "$tmp_dir/Herdr Core.app/Contents/MacOS/herdr-core" "$entry"
          /bin/rm -rf "$tmp_dir"
        else
          echo "would install $src_bundle via herdr-core --hc-install-bundle"
        fi
      fi
      if [ -z "''${DRY_RUN:-}" ]; then
        /bin/mkdir -p "$stamp_dir"
        printf '%s\n' "$expected" > "$stamp"
      fi
    fi
  '';

  # Commits are signed with the same GPG key. `user.signingkey` is left unset
  # on purpose: with no key configured and the default openpgp format, git
  # passes the committer identity itself to gpg (`-u "Name <email>"`), which
  # selects the secret key whose user id matches. So the key is found by who
  # the commit says it is from, and no key id — which differs per machine and
  # changes on rotation — has to appear in the configuration. The catch is that
  # the key's user id must be created to match: `Byeonghoon Yoo
  # <bhyoo@bhyoo.com>`, exactly the name and email set in home/common.nix.
  #
  # GitHub over HTTPS takes its credential from gh rather than from the
  # osxkeychain helper that nixpkgs' git turns on in its system gitconfig.
  # That helper is a Nix build, so it is ad-hoc signed, and the keychain items
  # it creates trust exactly one cdhash. Every git update moves it to a new
  # store path, the items stop recognising it, and the next fetch draws a
  # keychain password dialog — on the server, on a console nobody watches,
  # while the fetch hangs. gh keeps its token through /usr/bin/security, whose
  # Apple signature survives every update. The leading "" clears the inherited
  # helper for these URLs only. docs/decisions/0033.
  programs.git.settings = {
    commit.gpgsign = true;
    tag.gpgsign = true;
    credential =
      let
        helper = [
          ""
          "!${lib.getExe pkgs.gh} auth git-credential"
        ];
      in
      {
        "https://github.com" = { inherit helper; };
        "https://gist.github.com" = { inherit helper; };
      };
  };

  # gpg-ssh-authorize is on PATH as well as wired into activation, so a key
  # imported between switches can be put to work immediately.
  #
  # The shared Zsh configuration now owns the CLIs its plugins invoke: gh, Go,
  # Node/npm, pnpm, cloud CLIs, Helm, Terraform, Python and archive tools live
  # in home/common.nix. This list is only for Mac-specific workflow tools or
  # tools intentionally requested on the Macs.
  #
  # golangci-lint is the Go project linter: one binary running govet,
  # staticcheck, errcheck and several dozen others from .golangci.yml. Version
  # 2 cannot read a v1 configuration; `golangci-lint migrate` converts one.
  #
  # hadolint statically checks Dockerfiles and embedded RUN shell fragments. It
  # needs neither a daemon nor network access.
  #
  # bun vendors its own JavaScriptCore and remains alongside Node rather than
  # replacing it. pkgs/overlay.nix pins the requested upstream binary version.
  #
  # uv remains the per-project Python runtime manager. The shared shell now has
  # a Nix-pinned Python for its Python, pip, virtualenv and aliases plugins, but
  # `uv python install` deliberately manages separate project runtimes under
  # ~/.local/share/uv.
  #
  # vercel-cli is packaged locally from its published npm tarball and
  # authenticates under the user's own configuration directory.
  home.packages = [
    pkgs.bun
    pkgs.golangci-lint
    gpgSshAuthorize
    pkgs.hadolint
    herdrCoreStable
    herdrKeepdStable
    ompStable
    pkgs.sops
    pkgs.stern
    pkgs.uv
    pkgs.vercel-cli
    # xAI's Grok Build CLI. Not Homebrew's unmaintained regex tool named grok.
    # The wrapper loads ~/.config/agents/env.sh when the gateway variables
    # are not already in the environment.
    grok
  ];
}
