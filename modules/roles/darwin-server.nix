# A Mac that runs unattended.
#
# The difference from a laptop is not what it looks like — the desktop settings
# in modules/darwin.nix apply here too, and the hardware is a MacBook Pro just
# like the other one — but that nobody is present. It has to stay awake with
# the lid shut while it is on the adapter, sleep like a laptop when it is not,
# and come back on its own.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  # The part `services.openssh.enable = true` turns out not to guarantee.
  #
  # nix-darwin bootstraps the launchd job only when
  # `systemsetup -getremotelogin` reads exactly "Off". On this machine it read
  # "On" while nothing held port 22: the job was registered in the system domain
  # but disabled, so its socket was never bound. That combination is invisible
  # to the guard — it is not "Off", so no switch ever ran the bootstrap, and
  # every switch quietly did nothing while Remote Login looked on.
  #
  # `launchctl enable` alone was what fixed it. `bootstrap` answered "Bootstrap
  # failed: 5: Input/output error", which is launchd for "already loaded".
  #
  # So ask the port rather than asking systemsetup. Nothing listening on 22 is
  # the actual symptom, it is what a person would check, and it is true exactly
  # when there is something to repair — which keeps this silent and idempotent
  # on a machine that is already fine. Testing for a running sshd would not
  # work: the daemon is socket-activated, launchd holds 22 on its behalf, and
  # `state = not running` is its normal resting state.
  sshdEnsureListening = ''
    if ! /usr/sbin/netstat -an -p tcp 2>/dev/null | /usr/bin/grep -Eq '[.:]22[[:space:]].*LISTEN'; then
      /bin/launchctl enable system/com.openssh.sshd

      # Already-loaded is the expected answer whenever `enable` was the missing
      # half, and it is not a failure. Anything else is, and says so rather than
      # aborting a switch that has otherwise finished.
      if ! bootstrapOut=$(/bin/launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist 2>&1); then
        case "$bootstrapOut" in
          *"Input/output error"* | *already*) ;;
          *)
            echo "" >&2
            echo "  sshd is not listening on 22 and could not be started:" >&2
            echo "    $bootstrapOut" >&2
            echo "" >&2
            echo "  This machine is reached over SSH, so that is worth looking at" >&2
            echo "  from its own console before the session you are in ends." >&2
            echo "" >&2
            ;;
        esac
      fi
    fi
  '';

  rustdeskAddressFile = "/var/run/wireguard-addresses";
  rustdeskFirewallReady = "/var/run/rustdesk-firewall-ready";
  rustdeskFirewallAnchor = "com.apple/rustdesk";
  rustdeskFirewallToken = "/var/run/rustdesk-pf-token";

  rustdeskFirewall = pkgs.writeShellScript "rustdesk-firewall" ''
    set -eu

    rules=$(/usr/bin/mktemp /var/run/rustdesk-pf.XXXXXX)
    loadDeny() {
      printf '%s\n' \
        'block drop in quick inet proto tcp from any to any port 21118' \
        'block drop in quick inet6 proto tcp from any to any port 21118' \
        > "$rules"
      /sbin/pfctl -a ${rustdeskFirewallAnchor} -f "$rules"
    }
    cleanup() {
      # Direct IP access can remain enabled while launchd replaces this daemon.
      # Preserve denial across that generation boundary.
      loadDeny >/dev/null 2>&1 || true
      /bin/rm -f ${rustdeskFirewallReady} "$rules"
    }
    trap cleanup EXIT
    trap 'exit 143' TERM INT

    # Install denial before waiting for WireGuard. The user host is separately
    # gated on the ready marker, so no boot ordering can expose port 21118.
    loadDeny
    if [ ! -s ${rustdeskFirewallToken} ] ||
      ! /sbin/pfctl -s info |
        /usr/bin/awk '$1 == "Status:" && $2 == "Enabled" { found = 1 } END { exit !found }'; then
      enableOut=$(/sbin/pfctl -E 2>&1)
      token=$(printf '%s\n' "$enableOut" |
        /usr/bin/awk '$1 == "Token" && $2 == ":" { print $3; exit }')
      if [ -z "$token" ]; then
        echo "rustdesk-firewall: pfctl did not return an enable token." >&2
        exit 1
      fi
      printf '%s\n' "$token" > ${rustdeskFirewallToken}
      /bin/chmod 0600 ${rustdeskFirewallToken}
    fi

    address=""
    interface=""
    waited=0
    while [ "$waited" -lt 60 ]; do
      if [ -s ${rustdeskAddressFile} ]; then
        address=$(/usr/bin/head -n 1 ${rustdeskAddressFile})
        case "$address" in
          *[!0-9.]* | "" | 0.0.0.0) address="" ;;
        esac
        if [ -n "$address" ]; then
          for candidate in $(/sbin/ifconfig -l); do
            if /sbin/ifconfig "$candidate" |
              /usr/bin/awk -v address="$address" '
                $1 == "inet" && $2 == address { found = 1 }
                END { exit !found }
              '; then
              interface=$candidate
              break
            fi
          done
        fi
        [ -n "$interface" ] && break
      fi
      /bin/sleep 2
      waited=$((waited + 2))
    done
    if [ -z "$interface" ]; then
      echo "rustdesk-firewall: no WireGuard IPv4 interface after ''${waited}s." >&2
      exit 1
    fi
    addressFileIdentity=$(/usr/bin/stat -f '%d:%i' ${rustdeskAddressFile}) || exit 1

    printf '%s\n' \
      "pass in quick on $interface inet proto tcp from any to any port 21118" \
      'block drop in quick inet proto tcp from any to any port 21118' \
      'block drop in quick inet6 proto tcp from any to any port 21118' \
      > "$rules"
    /sbin/pfctl -a ${rustdeskFirewallAnchor} -f "$rules"

    printf '%s\t%s\n' "$address" "$interface" > ${rustdeskFirewallReady}
    /bin/chmod 0644 ${rustdeskFirewallReady}
    echo "rustdesk-firewall: allowing direct access only on $interface ($address):21118."
    rustdesk=/Applications/RustDesk.app/Contents/MacOS/RustDesk
    rustdeskUser=${config.system.primaryUser}
    clientConfigured=0

    while true; do
      if [ "$clientConfigured" -eq 0 ] &&
        [ -x "$rustdesk" ] &&
        /usr/bin/pgrep -u "$rustdeskUser" -f \
          "/Applications/RustDesk.app/Contents/MacOS/RustDesk --server" \
          >/dev/null 2>&1; then
        if "$rustdesk" --option custom-rendezvous-server "" >/dev/null &&
          "$rustdesk" --option relay-server "" >/dev/null &&
          "$rustdesk" --option key "" >/dev/null &&
          "$rustdesk" --option direct-access-port 21118 >/dev/null &&
          "$rustdesk" --option direct-server Y >/dev/null; then
          clientConfigured=1
        else
          echo "rustdesk-firewall: could not configure Direct IP Access yet." >&2
        fi
      fi

      currentIdentity=$(/usr/bin/stat -f '%d:%i' ${rustdeskAddressFile} 2>/dev/null || true)
      currentAddress=$(/usr/bin/head -n 1 ${rustdeskAddressFile} 2>/dev/null || true)
      if [ "$currentIdentity" != "$addressFileIdentity" ] ||
        [ "$currentAddress" != "$address" ] ||
        ! /sbin/ifconfig "$interface" |
          /usr/bin/awk -v address="$address" '
            $1 == "inet" && $2 == address { found = 1 }
            END { exit !found }
          '; then
        echo "rustdesk-firewall: WireGuard interface changed; restarting." >&2
        exit 1
      fi
      /bin/sleep 2
    done
  '';

in

{
  # Bound Nix evaluation/build parallelism so system builds do not starve the
  # unattended Orca runtime on this 11-core, 36 GiB host.
  determinateNix.customSettings = {
    max-jobs = 4;
    cores = 4;
  };

  # The way in. Everything else in this file assumes a machine nobody is sitting
  # at, and this is what makes that true rather than merely unattended.
  #
  # nix-darwin does not touch `systemsetup -setremotelogin`, which needs Full
  # Disk Access and so cannot be driven from a switch. It enables the launchd
  # job directly instead — `launchctl enable system/com.openssh.sshd` and
  # `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` — which
  # is the same daemon System Settings' Remote Login toggle starts. Apple's sshd
  # is the one that runs; this decides whether it is loaded and hands it a
  # fragment in /etc/ssh/sshd_config.d.
  #
  # Not in modules/darwin.nix. The laptop should not answer on 22 — it is on
  # networks this machine never sees — and leaving `enable` unset there is not
  # the same as setting it false: null means "leave it to macOS", which is what
  # a machine whose Remote Login is a personal decision wants.
  services.openssh = {
    enable = true;

    # The same posture as the NixOS server (modules/nixos.nix): keys only, and
    # not as root. `sudo` is how anything privileged happens here, which keeps
    # the audit trail attached to a person.
    #
    # All three matter, because macOS leaves all three at the upstream default —
    # /etc/ssh/sshd_config carries them commented out, so it is
    # `prohibit-password`, `yes` and `yes` that apply until something says
    # otherwise.
    #
    # KbdInteractiveAuthentication is the one that is easy to miss. macOS sets
    # `UsePAM yes`, and PAM offers password authentication a second time through
    # keyboard-interactive, so turning off PasswordAuthentication alone leaves a
    # password prompt reachable.
    #
    # These land in 100-nix-darwin.conf, which is read after Apple's
    # 100-macos.conf — and for these three that is harmless, because
    # 100-macos.conf sets only UsePAM, AcceptEnv and an include of crypto.conf.
    # It is not harmless for anything crypto.conf names, which is why the
    # algorithm lists are not here but in a 010- file written directly from
    # modules/darwin.nix. That file explains the ordering; this one only has to
    # stay clear of it.
    #
    # Only the authentication policy is role-specific. What the daemon would
    # speak if it were listening is not — that is the same answer on any Mac,
    # and applying it to a machine whose sshd is off costs nothing.
    extraConfig = ''
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
    '';
  };

  # Log in without someone being there to do it.
  #
  # For the two application stacks that need Aqua: Orca is Electron, and
  # native Camofox owns Camoufox and DeskPad in one LaunchAgent. The other
  # machine services are root daemons on purpose — sshd, WireGuard,
  # and the keyboard mapping need none of this. That is the general rule; these
  # are the exceptions to it, not the pattern.
  #
  # What it costs, and the one file that has to exist for it to work, is in
  # modules/auto-login.nix.
  local.autoLogin.enable = true;

  # The tunnel this machine is reached through, as a root daemon rather than the
  # App Store client — see
  # docs/decisions/0029-wireguard-as-a-daemon-on-the-server-mac.md. Which
  # tunnels exist is decided by which configuration files are on the machine,
  # not by anything here.
  local.wireguard.enable = true;

  # The Orca runtime. The address it advertises is not written here — it is read
  # off the tunnel above at run time, because that is where the answer is
  # already decided (0028).
  local.orca.enable = true;

  # The headful browser API and its dedicated display belong to the logged-in
  # Aqua session.
  local.camofox = {
    enable = true;
    virtualDisplay = true;
  };

  # Come back without someone pressing the button.
  #
  # `power.restartAfterPowerFailure` is deliberately absent. Apple Silicon
  # notebooks do not have the capability — `pmset -g cap` lists no
  # `autorestart`, and `systemsetup -getRestartPowerFailure` answers "Not
  # supported". nix-darwin checks for exactly that before activating and exits
  # 2, so setting it does not merely no-op: it aborts every switch on this
  # machine. Nothing is lost by dropping it. A notebook does not see a power
  # failure — the adapter going away is a source change, which the daemon below
  # handles, and the machine only powers off once the battery is flat. Attaching
  # the adapter to a flat Mac powers it on by itself.
  #
  # `restartAfterFreeze` stays. It is not the same case: `strings
  # /usr/sbin/systemsetup` carries a "Not supported on this machine" line for
  # wake-on-modem, wake-on-network, restart-after-power-failure and the power
  # button, and none for freeze — `-getRestartFreeze` can only answer On or Off.
  # It cannot abort a switch either. nix-darwin greps that string rather than
  # reading `$?` because systemsetup exits 0 even when it refuses, so an
  # unsupported setting can never trip the activation script's `set -e`.
  power.restartAfterFreeze = true;

  # Camofox renders on a dedicated virtual display, but its windows still
  # belong to the logged-in Aqua session. A screen saver or login-window lock
  # would replace those windows even though the browser processes stay healthy.
  # Keep the unattended session unlocked and its displays awake while
  # the machine is acting as a server.
  system.defaults.screensaver = {
    askForPassword = false;
    askForPasswordDelay = 0;
  };
  # Remote RustDesk and Aqua session tuning: keep the Dock active for app
  # switching, but prune animations and static app caches.
  system.defaults.dock = {
    static-only = true;
    show-recents = false;
    launchanim = false;
  };
  system.defaults.WindowManager = {
    GloballyEnabled = false;
    EnableStandardClickToShowDesktop = false;
  };
  system.defaults.NSGlobalDomain = {
    NSAutomaticWindowAnimationsEnabled = false;
  };

  system.defaults.CustomUserPreferences = {
    "com.apple.screensaver".idleTime = 0;
    "com.apple.loginwindow".DisableScreenLockImmediate = true;

    # Siri and user habit profiling are unneeded.
    "com.apple.assistant.support"."Assistant Enabled" = false;
    "com.apple.assistant.backedup"."Use konser" = false;
    "com.apple.Siri".StatusMenuVisible = false;
    "com.apple.Siri".UserHasDeclinedEnable = true;

    # Disable incoming AirPlay screen/audio casting. AirDrop remains active.
    "com.apple.airplay".AirPlayReceiverEnabled = false;

    # Crash and diagnostic reporting telemetry
    "com.apple.SubmitDiagInfo".AutoSubmit = false;
  };

  system.defaults.CustomSystemPreferences = {
    "com.apple.airplay".DisableAirPlayReceiver = true;
  };

  # RustDesk Direct IP Access listens on its upstream port. PF admits it only
  # on the current WireGuard interface.
  launchd.daemons.rustdesk-firewall = {
    command = "${rustdeskFirewall}";
    serviceConfig = {
      RunAtLoad = true;
      KeepAlive.SuccessfulExit = false;
      ThrottleInterval = 10;
      StandardOutPath = "/var/log/rustdesk-firewall.log";
      StandardErrorPath = "/var/log/rustdesk-firewall.log";
    };
  };

  # Idle timers, written per power source.
  #
  # nix-darwin's `power.sleep.*` options are deliberately not used here. They
  # drive `systemsetup -setComputerSleep` and friends, which take one value and
  # have no power-source dimension at all — and the whole point below is that
  # the adapter and the battery have to differ. pmset is the interface that
  # does: `-c` is the adapter's dictionary, `-b` the battery's.
  #
  # On the adapter it is a server and never sleeps. On battery it behaves like
  # a laptop, because on battery that is what it is — see the daemon below.
  # `ttyskeepawake` is on by default and counts an active SSH session as
  # activity, so the battery timer does not cut a session short.
  # Several unrelated things share this block because `postActivation.text`
  # can only be assigned once per module, and all belong to this server role.
  system.activationScripts.postActivation.text = ''
    /usr/bin/pmset -c sleep 0 disksleep 0 displaysleep 0
    /usr/bin/pmset -b sleep 10 disksleep 10 displaysleep 2

    ${sshdEnsureListening}

    rustdeskUid=$(/usr/bin/id -u ${config.system.primaryUser})
    disabledAgents=$(/bin/launchctl print-disabled "gui/$rustdeskUid" 2>/dev/null || true)
    loadedAgents=$(/bin/launchctl asuser "$rustdeskUid" /bin/launchctl list 2>/dev/null || true)
    if [ -n "$loadedAgents" ]; then
      loadedAgents="$loadedAgents"$'\n'
    fi
    disableAndBootoutAgent() {
      local agent="$1"
      local wasDisabled=0
      case "$disabledAgents" in
        *"\"$agent\" => disabled"*) wasDisabled=1 ;;
        *) /bin/launchctl disable "gui/$rustdeskUid/$agent" ;;
      esac
      if [ "$wasDisabled" -eq 1 ]; then
        case "$agent" in
          com.apple.*) return 0 ;;
        esac
      fi
      if [ -z "$loadedAgents" ]; then
        /bin/launchctl bootout "gui/$rustdeskUid/$agent" >/dev/null 2>&1 || true
      else
        case "$loadedAgents" in
          *$'\t'"$agent"$'\n'*)
            /bin/launchctl bootout "gui/$rustdeskUid/$agent" >/dev/null 2>&1 || true
            ;;
        esac
      fi
    }

    disableAndBootoutAgent com.carriez.RustDesk_server

    # An unattended server Mac has no user sitting in front of Spotlight
    # search, and indexing developer workspaces, node_modules, and build
    # artifacts causes severe CPU and I/O load (mdworker_shared storms).
    # Keep Spotlight indexing disabled across all volumes.
    if /usr/bin/mdutil -s -a 2>/dev/null | /usr/bin/grep -q "Indexing enabled"; then
      /usr/bin/mdutil -a -i off >/dev/null 2>&1
      /usr/bin/mdutil -a -E >/dev/null 2>&1 || true
    fi
    # An unattended server on AC power does not need to dump RAM to SSD.
    # Reclaim 2.0GB of SSD storage and eliminate SSD write wear.
    /usr/bin/pmset -a hibernatemode 0
    if [ -f /var/vm/sleepimage ]; then
      /bin/rm -f /var/vm/sleepimage >/dev/null 2>&1 || true
    fi

    # Disable unused consumer desktop LaunchAgents to reclaim RAM and avoid
    # background CPU/IO wakeups on an unattended server.
    # Note: sharingd and bluetooth remain active so AirDrop continues to work.
    for agent in \
      com.apple.chronod \
      com.apple.photoanalysisd \
      com.apple.mediaanalysisd \
      com.apple.cloudphotod \
      com.apple.siriknowledged \
      com.apple.suggestd \
      com.apple.assistantd \
      com.apple.corespeechd \
      com.apple.homed \
      com.apple.tipsd \
      com.apple.SafariBookmarksSyncAgent \
      com.apple.searchpartyuseragent \
      com.apple.findmylocateagent \
      com.apple.AirPlayUIAgent \
      com.apple.WallpaperAerialsExtension
    do
      disableAndBootoutAgent "$agent"
    done

    # Diagnostic telemetry and spindump
    /usr/bin/defaults write "/Library/Application Support/CrashReporter/DiagnosticReporting" AutoSubmit -bool false >/dev/null 2>&1 || true
    /bin/launchctl disable system/com.apple.spindump >/dev/null 2>&1 || true
    /bin/launchctl disable system/com.apple.tailspind >/dev/null 2>&1 || true
  '';

  # Clamshell — keep running with the lid shut, but only while on power.
  #
  # The timers above do not cover this. Closing the lid is a separate path into
  # sleep: the lid switch asks IOPMrootDomain to sleep directly, so a machine
  # with `sleep 0` still goes down the moment the lid meets the case.
  # `caffeinate` does not help either — it takes a power assertion, and
  # assertions are what the idle timer consults, not the lid.
  #
  # Apple's own clamshell mode is gated on an external display plus power plus
  # an input device. This machine has none of the three and is reached over
  # SSH, so that route is closed.
  #
  # What is left is SleepDisabled, a kernel flag IOPMrootDomain treats as a veto
  # on sleep from any source, lid included. `pmset -a disablesleep 1` is the
  # only way to set it, and there is no nix-darwin option for it.
  #
  # It is also the one power setting with no per-source form. The others live in
  # the adapter and battery dictionaries — `pmset -g cap` lists what each source
  # accepts, and disablesleep is in neither, nor in pmset's own man page —
  # while SleepDisabled is a single key under SystemPowerSettings in
  # /Library/Preferences/com.apple.PowerManagement.plist. `pmset -c disablesleep
  # 1` is accepted and writes exactly that global key; the -c is cosmetic.
  #
  # So the condition cannot be declared, and is watched for instead. This is a
  # daemon rather than an activation script because the power source changes
  # long after activation has finished, and it is what the third-party tools
  # for this do too.
  #
  # `pmset -g pslog` is an event stream — it prints the current source at
  # startup and then one line per change, and it line-buffers through a pipe, so
  # a read loop reacts within a second and there is nothing to poll. The other
  # `Now drawing from` case is the initial one, which sets the flag and stops
  # there: sleeping a machine the moment this daemon starts would be wrong, and
  # would land in the middle of the switch that installed it.
  #
  # The sleepnow is what makes losing power act on a lid that is already shut.
  # Clearing SleepDisabled only removes the veto; it does not re-deliver the lid
  # event that the veto swallowed, so without this the machine would sit awake
  # on battery until an idle timer got to it. AppleClamshellState is
  # IOPMrootDomain's own view of the lid.
  #
  # One thing this cannot do: once the machine is asleep, the daemon is asleep
  # with it, so it is macOS that decides whether reconnecting power wakes it.
  # `acwake` is the setting that used to govern that and it is inert on Apple
  # Silicon — absent from `pmset -g cap`, and writing it changes nothing.
  # Behaviour is wired into the hardware and differs by model. If this machine
  # turns out not to wake on the adapter, an outage that outlasts the battery
  # timer needs someone to open the lid.
  launchd.daemons.clamshell-on-power = {
    serviceConfig = {
      RunAtLoad = true;
      KeepAlive = true;
      # Empty in the normal case. A daemon that fails silently and leaves the
      # machine asleep behind a shut lid is the failure worth being able to see.
      StandardErrorPath = "/var/log/clamshell-on-power.err.log";
    };
    script = ''
      set -u

      # Off for the startup call, on for every change after it.
      sleep_if_lid_shut=0

      apply() {
        case "$1" in
          *"'AC Power'"*) want=1 ;;
          *) want=0 ;;
        esac

        # `pmset -g` omits the line entirely while the flag is off, so the empty
        # case has to read as 0 rather than as "unknown".
        have=$(/usr/bin/pmset -g | /usr/bin/awk '$1 == "SleepDisabled" { print $2 }')
        [ -n "$have" ] || have=0
        [ "$have" = "$want" ] || /usr/bin/pmset -a disablesleep "$want"

        [ "$sleep_if_lid_shut" = 1 ] || return 0
        [ "$want" = 0 ] || return 0
        /usr/sbin/ioreg -r -k AppleClamshellState -d 4 |
          /usr/bin/grep -q '"AppleClamshellState" = Yes' || return 0
        /usr/bin/pmset sleepnow
      }

      apply "$(/usr/bin/pmset -g ps | /usr/bin/head -n 1)"
      sleep_if_lid_shut=1

      /usr/bin/pmset -g pslog | while IFS= read -r line; do
        case "$line" in
          "Now drawing from "*) apply "$line" ;;
        esac
      done
    '';
  };
}
