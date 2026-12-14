# Shared by every Mac. Host-specific bits live in hosts/<name>/default.nix.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  caches = import ../lib/caches.nix;
  sshAudit = import ../lib/ssh-audit.nix;
  brewfileHash = builtins.hashString "sha256" config.homebrew.brewfile;

  cfgDefaults = config.system.defaults;
  defaultsEntriesFor =
    domain: attrs:
    lib.mapAttrsToList (key: value: {
      inherit domain key;
      xml = lib.generators.toPlist { escape = true; } value;
    }) (lib.filterAttrs (_: v: v != null) attrs);

  # Mirror nix-darwin modules/system/defaults-write.nix domain order and names
  # so batched evaluation preserves exact overwrite precedence (including
  # CustomUserPreferences after typed domains).
  userDefaultsEntries = lib.concatLists [
    (defaultsEntriesFor "-g" cfgDefaults.NSGlobalDomain)
    (defaultsEntriesFor ".GlobalPreferences" cfgDefaults.".GlobalPreferences")
    (defaultsEntriesFor "com.apple.LaunchServices" cfgDefaults.LaunchServices)
    (defaultsEntriesFor "com.apple.menuextra.clock" cfgDefaults.menuExtraClock)
    (defaultsEntriesFor "com.apple.desktopservices" cfgDefaults.desktopservices)
    (defaultsEntriesFor "com.apple.dock" (
      builtins.removeAttrs cfgDefaults.dock [ "expose-group-by-app" ]
    ))
    (defaultsEntriesFor "com.apple.finder" cfgDefaults.finder)
    (defaultsEntriesFor "com.apple.HIToolbox" cfgDefaults.hitoolbox)
    (defaultsEntriesFor "com.apple.iCal" cfgDefaults.iCal)
    (defaultsEntriesFor "com.apple.AppleMultitouchMouse" cfgDefaults.magicmouse)
    (defaultsEntriesFor "com.apple.driver.AppleMultitouchMouse.mouse" cfgDefaults.magicmouse)
    (defaultsEntriesFor "com.apple.screencapture" cfgDefaults.screencapture)
    (defaultsEntriesFor "com.apple.screensaver" cfgDefaults.screensaver)
    (defaultsEntriesFor "com.apple.spaces" cfgDefaults.spaces)
    (defaultsEntriesFor "com.apple.AppleMultitouchTrackpad" cfgDefaults.trackpad)
    (defaultsEntriesFor "com.apple.driver.AppleBluetoothMultitouch.trackpad" cfgDefaults.trackpad)
    (defaultsEntriesFor "com.apple.universalaccess" cfgDefaults.universalaccess)
    (defaultsEntriesFor "com.apple.ActivityMonitor" cfgDefaults.ActivityMonitor)
    (lib.concatLists (lib.mapAttrsToList defaultsEntriesFor cfgDefaults.CustomUserPreferences))
    (defaultsEntriesFor "com.apple.WindowManager" cfgDefaults.WindowManager)
    (defaultsEntriesFor "~${config.system.primaryUser}/Library/Preferences/ByHost/com.apple.controlcenter" cfgDefaults.controlcenter)
  ];

  userDefaultsSpec = pkgs.writeText "user-defaults-spec.json" (builtins.toJSON userDefaultsEntries);

  # Guard against upstream nix-darwin adding new system.defaults scopes that
  # userDefaultsEntries would otherwise miss.
  knownDefaultsAttrs = [
    ".GlobalPreferences"
    "ActivityMonitor"
    "CustomSystemPreferences"
    "CustomUserPreferences"
    "LaunchServices"
    "NSGlobalDomain"
    "SoftwareUpdate"
    "WindowManager"
    "alf"
    "controlcenter"
    "desktopservices"
    "dock"
    "finder"
    "hitoolbox"
    "iCal"
    "loginwindow"
    "magicmouse"
    "menuExtraClock"
    "screencapture"
    "screensaver"
    "smb"
    "spaces"
    "trackpad"
    "universalaccess"
  ];

  applyUserDefaults = pkgs.writeScript "apply-user-defaults.py" ''
    #!${pkgs.python3}/bin/python3
    from concurrent.futures import ThreadPoolExecutor
    import json
    import math
    import os
    import plistlib
    import subprocess
    import sys

    def plist_equal(a, b):
        # bool is a subclass of int in Python; macOS plists distinguish them.
        if type(a) is not type(b):
            return False
        if isinstance(a, dict):
            return len(a) == len(b) and all(
                k in b and plist_equal(v, b[k]) for k, v in a.items()
            )
        if isinstance(a, list):
            return len(a) == len(b) and all(plist_equal(x, y) for x, y in zip(a, b))
        if isinstance(a, float):
            return (math.isnan(a) and math.isnan(b)) or a == b
        return a == b

    def export_domain(domain):
        target = os.path.expanduser(domain)
        proc = subprocess.run(
            ["/usr/bin/defaults", "export", target, "-"],
            capture_output=True,
        )
        if proc.returncode != 0 or not proc.stdout:
            return domain, {}
        try:
            data = plistlib.loads(proc.stdout)
        except Exception:
            return domain, {}
        return domain, (data if isinstance(data, dict) else {})

    def main():
        if len(sys.argv) != 2:
            print("usage: apply-user-defaults.py <spec.json>", file=sys.stderr)
            return 2

        with open(sys.argv[1], "r", encoding="utf-8") as f:
            entries = json.load(f)

        if not entries:
            return 0

        domains = list(dict.fromkeys(entry["domain"] for entry in entries))
        with ThreadPoolExecutor(max_workers=8) as pool:
            current_by_domain = dict(pool.map(export_domain, domains))

        any_changed = False
        dock_changed = False

        for entry in entries:
            domain = entry["domain"]
            key = entry["key"]
            xml = entry["xml"]
            desired = plistlib.loads(xml.encode("utf-8"))
            current = current_by_domain.setdefault(domain, {})

            if key in current and plist_equal(current[key], desired):
                continue

            target = os.path.expanduser(domain)
            proc = subprocess.run(
                ["/usr/bin/defaults", "write", target, key, xml],
                capture_output=True,
                text=True,
            )
            if proc.returncode != 0:
                sys.stderr.write(proc.stderr)
                return proc.returncode

            current[key] = desired
            any_changed = True
            if domain == "com.apple.dock":
                dock_changed = True

        if any_changed:
            print("USER_DEFAULTS_CHANGED=1")
        if dock_changed:
            print("DOCK_CHANGED=1")
        return 0

    if __name__ == "__main__":
        sys.exit(main())
  '';

  # sshd_config takes one directive per line, values comma-joined. Integers pass
  # through as themselves. NixOS renders this for us; macOS does not, because
  # nothing here goes through a NixOS-style `settings` option — see below.
  sshdConfigText = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      name: value:
      "${name} ${if lib.isList value then lib.concatStringsSep "," value else toString value}"
    ) sshAudit.sshdSettings
  );

  # `nix-collect-garbage --delete-older-than` only ages out Nix profiles (`system-*`,
  # `per-user/root/*`). Indirect roots registered in `/nix/var/nix/gcroots/auto` by
  # `nix build` or `darwin-rebuild build` (`result`, `result-*`, `/tmp/*`, `/private/tmp/*`)
  # remain live forever while their target symlink exists on disk, and running as
  # root skips `/Users/<primaryUser>/.local/state/nix/profiles`. Prune both before
  # running `nix-collect-garbage`.
  nixGc = pkgs.writeShellScript "nix-gc" ''
    set -euo pipefail

    for root in /nix/var/nix/gcroots/auto/*; do
      [ -L "$root" ] || continue
      target=$(/usr/bin/readlink "$root" || true)
      case "$target" in
        */cache/nix/flake-registry.json)
          continue
          ;;
        /tmp/* | /private/tmp/* | */result | */result-*)
          if [ ! -L "$target" ]; then
            /bin/rm -f "$root"
          elif [ -n "$(/usr/bin/find "$target" -maxdepth 0 -mtime +3 2>/dev/null)" ]; then
            /bin/rm -f "$target" "$root"
          fi
          ;;
      esac
    done

    userProfilesDir="/Users/${config.system.primaryUser}/.local/state/nix/profiles"
    if [ -d "$userProfilesDir" ]; then
      for profile in "$userProfilesDir"/*; do
        [ -L "$profile" ] || continue
        case "$profile" in
          *-link) continue ;;
        esac
        ${pkgs.nix}/bin/nix-env --profile "$profile" --delete-generations 3d || true
      done
    fi

    exec ${pkgs.nix}/bin/nix-collect-garbage --delete-older-than 3d
  '';
in
{
  imports = [
    ./keyboard.nix
    ./finder.nix
    ./appearance.nix
    ./warp.nix

    # Options and conditional services. Every Mac knows the shape of these
    # settings; only the server role enables either runtime.
    ./orca.nix
    ./camofox.nix

    ./mas-apps.nix
    ./wireguard.nix
    ./auto-login.nix
  ];

  # Determinate Nix owns the Nix install, the nix-daemon and /etc/nix/nix.conf,
  # so nix-darwin must not manage them; this module sets `nix.enable = false`
  # for us and renders /etc/nix/nix.custom.conf from `customSettings`.
  # NixOS needs none of this — it manages Nix itself, see modules/nixos.nix.
  determinateNix = {
    enable = true;

    # Determinate Nixd manages background garbage collection based on disk pressure.
    determinateNixd.garbageCollector.strategy = "automatic";

    customSettings = {
      extra-substituters = caches.substituters;
      extra-trusted-public-keys = caches.trustedPublicKeys;
      tarball-ttl = 86400;
    };
  };

  # Garbage collection on macOS.
  #
  # Determinate Nixd natively handles background garbage collection based on disk
  # pressure (`determinateNixd.garbageCollector.strategy = "automatic"`), but does
  # not prune system profile generations (/nix/var/nix/profiles/system-*).
  #
  # nix-darwin's built-in `nix.gc.automatic` is unavailable because `nix.enable = false`
  # is enforced by Determinate Nix (see docs/decisions/0003-determinate-owns-nix-on-macos.md).
  # We define a dedicated launchd daemon to prune system generations older than 3 days,
  # dropping stale GC roots so unreferenced store paths can be reclaimed.
  #
  # Automated store optimisation (`nix-store --optimise` via launchd) is deliberately
  # omitted on macOS: background hardlinking on APFS during active builds risks Nix
  # store corruption (NixOS/nix#14599). Store optimisation should be run manually
  # when the system is idle.
  launchd.daemons.nix-gc = {
    command = "${nixGc}";
    serviceConfig = {
      RunAtLoad = false;
      ProcessType = "Background";
      StartCalendarInterval = [
        {
          Hour = 3;
          Minute = 15;
        }
      ];
    };
  };

  # There is deliberately no `environment.etc."nix/nix.custom.conf"
  # .knownSha256Hashes` here. The determinate module wants to replace the file
  # the installer wrote, and nix-darwin refuses to overwrite an /etc file whose
  # contents it does not recognise — so a whitelist would have to name every
  # installer variant, and be extended for each new one. The bootstrap moves the
  # file aside instead (README, 맥 5번), which leaves nothing to recognise and
  # nothing to maintain. Nothing is lost either way: the old file is renamed,
  # not deleted, and this module declares its contents anyway.

  system.primaryUser = "bhyoo";

  users.users.bhyoo = {
    name = "bhyoo";
    home = "/Users/bhyoo";
  };

  homebrew = {
    enable = true;
    onActivation.cleanup = "zap";
    onActivation.upgrade = true;
    # Keep Homebrew's index fresh before upgrading managed packages.
    onActivation.autoUpdate = true;
    # Upgrade every declared cask on switch, including `auto_updates` and
    # `version :latest` ones. `brew bundle` only consults the per-cask
    # `greedy:` Brewfile option — HOMEBREW_UPGRADE_GREEDY never reaches it —
    # and this default lands on every cask below and any added later, so a
    # new declaration is covered without remembering a flag.
    greedyCasks = true;
    taps = [
      {
        name = "stablyai/orca";
        trusted = true;
      }
    ];

    casks = [
      # Headless Orca has no in-app updater, so the switch upgrade is the
      # only update path it has.
      "stablyai/orca/orca"

      # Karabiner-Elements deliberately absent: it cannot be brought up without
      # a console session approving its driver extension and Input Monitoring.
      # The remapping it would have done is in modules/keyboard.nix via hidutil.

      # OrbStack is the Docker engine on both Macs. The server starts it from
      # its automatically-created Aqua session in home/roles/darwin-server.nix;
      # the laptop lets the application manage its own interactive lifecycle.
      "orbstack"

      # RustDesk is installed on both Macs; only the server role enables
      # Direct IP services.
      "rustdesk"
    ];
  };

  # Fail closed on the two ways "upgrade every declared cask" could silently
  # not happen. nix-darwin's homebrew activation only echoes "skipping" when
  # the brew binary is absent and still exits 0, so check it ourselves. This
  # lives in the homebrew activation at order 600 — after nix-homebrew's
  # setup-homebrew (mkBefore) has had its chance to create bin/brew, before
  # the macFUSE bootstrap (750) and the bundle itself (1000) — so a first
  # activation that installs Homebrew is not failed by its own check.
  system.activationScripts.homebrew.text = lib.mkMerge [
    (lib.mkOrder 600 ''
      if [ ! -x "${config.homebrew.prefix}/bin/brew" ]; then
        echo "" >&2
        echo "  homebrew.enable is set but ${config.homebrew.prefix}/bin/brew does" >&2
        echo "  not exist after Homebrew setup ran. The nix-homebrew prefix" >&2
        echo "  setup above should have created it; read its output for why." >&2
        echo "" >&2
        exit 1
      fi
    '')
    (lib.mkOrder 650 ''
      # nix-homebrew recreates .homebrew-is-managed-by-nix/.git on every switch
      # without FETCH_HEAD, causing brew to auto-update every run. Restore
      # FETCH_HEAD within 1 hour when Brewfile is unchanged so rapid repeat
      # switches skip duplicate index fetches while preserving greedy upgrades.
      homebrewUpdateStamp=/var/lib/nix-darwin/homebrew-auto-update-stamp
      homebrewBrewfileStamp=/var/lib/nix-darwin/homebrew-brewfile-hash
      homebrewGitDir=${lib.escapeShellArg "${config.homebrew.prefix}/Library/.homebrew-is-managed-by-nix/.git"}
      homebrewFetchHead="$homebrewGitDir/FETCH_HEAD"
      homebrewCurrentBrewfileHash=${lib.escapeShellArg brewfileHash}
      homebrewStampRestored=0
      if [ -d "$homebrewGitDir" ] && [ -f "$homebrewUpdateStamp" ] && [ -f "$homebrewBrewfileStamp" ] \
        && [ "$(<"$homebrewBrewfileStamp")" = "$homebrewCurrentBrewfileHash" ]; then
        homebrewStampMtime=$(/usr/bin/stat -f '%m' "$homebrewUpdateStamp" 2>/dev/null || echo 0)
        homebrewStampAge=$(( $(/bin/date +%s) - homebrewStampMtime ))
        if [ "$homebrewStampAge" -ge 0 ] && [ "$homebrewStampAge" -lt 3600 ]; then
          /usr/bin/touch -r "$homebrewUpdateStamp" "$homebrewFetchHead"
          /usr/sbin/chown ${lib.escapeShellArg config.system.primaryUser} "$homebrewFetchHead"
          homebrewStampRestored=1
        fi
      fi
    '')
    (lib.mkOrder 1100 ''
      if [ "''${homebrewStampRestored:-0}" -eq 0 ] \
        && [ -d "$homebrewGitDir" ]; then
        [ -d /var/lib/nix-darwin ] || /usr/bin/install -d -m 0700 /var/lib/nix-darwin
        /usr/bin/touch "$homebrewUpdateStamp"
        printf '%s\n' "$homebrewCurrentBrewfileHash" > "$homebrewBrewfileStamp"
        /usr/bin/touch -r "$homebrewUpdateStamp" "$homebrewFetchHead"
        /usr/sbin/chown ${lib.escapeShellArg config.system.primaryUser} "$homebrewFetchHead"
      fi
    '')
  ];

  assertions = [
    {
      assertion = lib.all (cask: cask.greedy == true) config.homebrew.casks;
      message = "every homebrew.casks entry must resolve greedy == true; do not set greedy = false on a cask";
    }
    {
      assertion = lib.subtractLists knownDefaultsAttrs (builtins.attrNames cfgDefaults) == [ ];
      message = "unknown system.defaults attribute(s) detected; update modules/darwin.nix knownDefaultsAttrs and userDefaultsEntries";
    }
  ];

  system.activationScripts.userDefaults.text = lib.mkForce (
    lib.optionalString (userDefaultsEntries != [ ]) ''
      # Set defaults
      echo >&2 "user defaults..."
      userDefaultsChanged=0
      dockChanged=0
      userDefaultsOut=$(launchctl asuser "$(id -u -- ${lib.escapeShellArg config.system.primaryUser})" sudo --user=${lib.escapeShellArg config.system.primaryUser} -- ${applyUserDefaults} ${userDefaultsSpec})
      case "$userDefaultsOut" in
        *"USER_DEFAULTS_CHANGED=1"*) userDefaultsChanged=1 ;;
      esac
      case "$userDefaultsOut" in
        *"DOCK_CHANGED=1"*) dockChanged=1 ;;
      esac
      if [ "$dockChanged" -eq 1 ]; then
        echo >&2 "restarting Dock..."
        killall -qu ${lib.escapeShellArg config.system.primaryUser} Dock || true
      fi
    ''
  );

  # Why a switch asks for a password a second time, after the one that started
  # it. Homebrew refuses to run as root, so nix-darwin's activation — which is
  # root by then — drops back to the primary user for the brew step:
  #
  #   sudo --preserve-env=PATH --user=bhyoo --set-home env brew bundle …
  #
  # Casks whose artifact is a `pkg` rather than an `app` have to run
  # /usr/sbin/installer as root, so Homebrew, now unprivileged, calls sudo
  # again. Root's authority does not flow down into a de-escalated child, and
  # the timestamp from the first sudo has a five-minute life (sudoers(5),
  # `timestamp_timeout`, default 5), which a build outlasts. So the prompt
  # appears exactly when brew has work to do — which `onActivation.upgrade`
  # above makes often.
  #
  # Thirty minutes covers a rebuild without leaving the terminal authenticated
  # for the rest of the day. The record is per-terminal (`timestamp_type` is
  # `tty` by default), so this does not hand the window to another session.
  # The laptop layers Touch ID on top; see modules/roles/darwin-laptop.nix.
  security.sudo.extraConfig = ''
    Defaults timestamp_timeout=30
  '';

  # mkDefault throughout: these are a baseline every Mac starts from, and a host
  # that wants something else says so in hosts/<name>/default.nix. Without it
  # the two definitions collide at equal priority and evaluation fails.
  system.defaults = {
    dock.autohide = lib.mkDefault true;
    finder.AppleShowAllExtensions = lib.mkDefault true;
    NSGlobalDomain.InitialKeyRepeat = lib.mkDefault 15;
    NSGlobalDomain.KeyRepeat = lib.mkDefault 2;

    # F1-F12 act as function keys; the media functions move behind fn. After the
    # rotation in modules/keyboard.nix, fn is the physical left control key, so
    # that is what reaches brightness and volume.
    NSGlobalDomain."com.apple.keyboard.fnState" = lib.mkDefault true;

    # Three-finger drag, which is what moves a window by its title bar. It is an
    # Accessibility setting rather than a Trackpad one, and nix-darwin writes it
    # to both com.apple.AppleMultitouchTrackpad and the Bluetooth domain, so it
    # covers the built-in trackpad and a Magic Trackpad alike.
    trackpad.TrackpadThreeFingerDrag = lib.mkDefault true;

    # Three-finger swipes have to give up their gestures for the drag to be
    # unambiguous; macOS expects those to move to four fingers.
    trackpad.TrackpadThreeFingerHorizSwipeGesture = lib.mkDefault 0;
    trackpad.TrackpadThreeFingerVertSwipeGesture = lib.mkDefault 0;
    trackpad.TrackpadFourFingerHorizSwipeGesture = lib.mkDefault 2;
    trackpad.TrackpadFourFingerVertSwipeGesture = lib.mkDefault 2;

    # Spaces keep the order they were created in. The default is to reorder them
    # by most recent use, which moves a space out from under the shortcut that
    # was just used to reach it.
    dock.mru-spaces = lib.mkDefault false;

    # No hot corners. macOS assigns one out of the box — bottom right opens a
    # Quick Note — and leaves the other three unset, which is not the same as
    # off: an unset corner is one a later release is free to assign. `1` is the
    # value for "no action", so all four are named rather than left to a
    # default.
    #
    # nix-darwin has no wvous-*-modifier options and none are needed here: a
    # modifier only gates a corner that has an action to gate.
    dock.wvous-tl-corner = lib.mkDefault 1;
    dock.wvous-tr-corner = lib.mkDefault 1;
    dock.wvous-bl-corner = lib.mkDefault 1;
    dock.wvous-br-corner = lib.mkDefault 1;

    # Recents stay. They sit to the right of the pinned list in
    # modules/roles/darwin-laptop.nix and never reorder it, so the two are
    # independent: the pinned tiles keep their positions and recents fill in
    # beside them. This matches Apple's default and is declared anyway, so that
    # pinning the Dock does not read as a decision about recents too.
    dock.show-recents = lib.mkDefault true;

    # Nothing on the desktop. This takes two owners: Finder draws the icons,
    # while widgets belong to WindowManager, so hiding one leaves the other.
    #
    # CreateDesktop hides every Finder icon, files included; the four
    # Show*OnDesktop keys decide which volumes would appear and are set anyway
    # so the desktop stays empty if icons are ever turned back on.
    finder.CreateDesktop = lib.mkDefault false;
    finder.ShowHardDrivesOnDesktop = lib.mkDefault false;
    finder.ShowExternalHardDrivesOnDesktop = lib.mkDefault false;
    finder.ShowMountedServersOnDesktop = lib.mkDefault false;
    finder.ShowRemovableMediaOnDesktop = lib.mkDefault false;

    # The WindowManager half, once for the ordinary desktop and once for Stage
    # Manager, which keeps its own copy of both toggles.
    WindowManager.StandardHideWidgets = lib.mkDefault true;
    WindowManager.StageManagerHideWidgets = lib.mkDefault true;
    WindowManager.StandardHideDesktopIcons = lib.mkDefault true;
    WindowManager.HideDesktop = lib.mkDefault true;
  };

  # Keep the POSIX locale explicit for every Mac. `AppleLocale` controls macOS
  # user-facing locale defaults; these variables cover shells and non-login SSH
  # commands, where Home Manager session variables are not read.
  environment.variables = {
    LANG = "ko_KR.UTF-8";
    LC_ALL = "ko_KR.UTF-8";
  };

  # Apple's 100-macos.conf accepts client locale variables, but accepting them
  # alone leaves the result dependent on the connecting machine. Set the Mac's
  # own UTF-8 locale for every sshd child; SetEnv deliberately wins over
  # client-supplied AcceptEnv values.
  environment.etc."ssh/sshd_config.d/011-locale.conf".text = ''
    SetEnv LANG=ko_KR.UTF-8 LC_ALL=ko_KR.UTF-8
  '';

  # The POSIX form is what shells and libc consume; macOS defaults use the
  # language/region identifier without the encoding suffix. This key is not in
  # nix-darwin's typed NSGlobalDomain schema, so use its arbitrary preference
  # escape hatch.
  system.defaults.CustomUserPreferences."NSGlobalDomain".AppleLocale = lib.mkDefault "ko_KR";

  # The crypto half of the sshd configuration, on every Mac. Whether sshd
  # actually answers is a separate question decided per role — the laptop leaves
  # `services.openssh.enable` at null, which hands the daemon back to macOS.
  # These two settings are about what it does when it is on, no matter who
  # turned it on, and a laptop whose Remote Login someone flips in System
  # Settings should not be weaker than the server for it.
  #
  # Dropping ECDSA from the default rsa/ecdsa/ed25519 triple is what stops it
  # being offered. nix-darwin writes one `HostKey` line per entry into
  # 099-host-keys.conf and generates any key that is missing — but only missing
  # ones, never a replacement for a key already there, which is why the RSA size
  # below is a message rather than a regeneration.
  services.openssh.hostKeys = lib.attrValues sshAudit.hostKeys;

  # And this is why the algorithm lists are not in `services.openssh.extraConfig`
  # where they visibly belong.
  #
  # sshd_config's first line is `Include /etc/ssh/sshd_config.d/*`, the glob
  # expands in lexical order, and sshd keeps the **first** value it sees for a
  # keyword. Apple ships 100-macos.conf, which includes /etc/ssh/crypto.conf,
  # which sets Ciphers, KexAlgorithms and MACs with a leading `^` — prepend to
  # the defaults. nix-darwin writes `extraConfig` to 100-nix-darwin.conf, and
  # "100-macos" sorts before "100-nix-darwin".
  #
  # So the obvious placement loses, silently and only for the directives that
  # matter. Written as extraConfig, `sshd -T` reports kexalgorithms starting
  # with ecdh-sha2-nistp256 and includes vendor defaults we did not choose.
  # The identical text under this name yields exactly the explicit compatibility
  # list in lib/ssh-audit.nix, beginning with sntrup761x25519-sha512@openssh.com.
  #
  # 010- rather than 000- leaves room to wedge something in front, and sits
  # clear of 099-host-keys.conf, which nix-darwin owns.
  environment.etc."ssh/sshd_config.d/010-ssh-audit-hardening.conf".text = sshdConfigText + "\n";

  # nix-darwin generates a missing host key but never regenerates an existing
  # one, which is the right call — replacing a host key breaks every client's
  # known_hosts and no switch should do that on its own. The consequence is that
  # a machine that made its RSA key before this profile existed keeps whatever
  # ssh-keygen defaulted to at the time, and macOS's default is 3072. That
  # passes RequiredRSASize and fails the ssh-audit policy, which checks the size
  # of the key actually presented.
  #
  # Only said where sshd is actually on: on the laptop this is nobody's problem
  # until they turn Remote Login on, and at that point the switch after it says
  # so. `enable` is `nullOr bool`, so the comparison has to be against true
  # rather than a truth test.
  system.activationScripts.postActivation.text =
    lib.optionalString (config.services.openssh.enable == true)
      ''
        if [ -f /etc/ssh/ssh_host_rsa_key.pub ]; then
          rsaBits=$(/usr/bin/ssh-keygen -l -f /etc/ssh/ssh_host_rsa_key.pub 2>/dev/null | /usr/bin/awk '{print $1}')
          if [ -n "$rsaBits" ] && [ "$rsaBits" -lt 4096 ]; then
            echo "" >&2
            echo "  The RSA host key is $rsaBits bits, and the hardening profile wants" >&2
            echo "  4096. It predates the profile, and a switch will not replace a host" >&2
            echo "  key that already exists — that is a decision with consequences for" >&2
            echo "  every client that has ever connected." >&2
            echo "" >&2
            echo "  Deleting it and switching again regenerates it at 4096:" >&2
            echo "" >&2
            echo "    sudo rm /etc/ssh/ssh_host_rsa_key /etc/ssh/ssh_host_rsa_key.pub" >&2
            echo "    sudo darwin-rebuild switch --flake /etc/nix-darwin" >&2
            echo "" >&2
            echo "  Every client that trusted the old key will refuse to connect until" >&2
            echo "  the stale line is out of its known_hosts. Do it from the console, or" >&2
            echo "  from a session you can afford to lose." >&2
            echo "" >&2
            echo "  The ED25519 key is preferred over RSA and is unaffected, so an" >&2
            echo "  ordinary OpenSSH client will not notice either way. This is about" >&2
            echo "  what the machine still offers, not what it uses." >&2
            echo "" >&2
          fi
        fi
      '';

  system.activationScripts.extraActivation.text = ''
    if ! /usr/bin/xcode-select -p &>/dev/null; then
      # softwareupdate --verbose narrates the download itself, so nothing is
      # printed here beyond what it says.
      touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
      PROD=$(softwareupdate -l 2>/dev/null | grep "\*.*Command Line" | tail -n 1 | sed 's/^[^C]* //')
      softwareupdate -i "$PROD" --verbose
      rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    fi
  '';

  # nix-darwin types this as an integer; NixOS uses a string. Hence per-platform.
  system.stateVersion = 7;
}
