# Keyboard remapping and shortcuts for the Macs, imported from modules/darwin.nix.
#
# Modifier remapping uses hidutil (nix-darwin's `system.keyboard`) rather than
# Karabiner-Elements, because Karabiner cannot be set up without a human at the
# console: its DriverKit extension has to be approved in System Settings and its
# grabber needs an Input Monitoring grant, and the TCC database that records
# that grant is SIP-protected — no CLI, no defaults key, nothing Nix can write.
# Only an MDM profile can pre-authorise it.
#
# hidutil needs none of that. It remaps inside IOKit as root, applies to every
# attached keyboard including the built-in one, and is re-applied on every boot
# by the org.nixos.activate-system LaunchDaemon, so it survives reboots without
# a login item. It only does 1:1 remapping; macOS Services shortcuts are
# separate user preferences and are disabled through pbs below.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.system) primaryUser;

  # With a Korean input source enabled, macOS makes Caps Lock switch to and from
  # the last Latin source, and holding it does the actual caps lock. Turning
  # that off has no defaults key: System Settings calls a private HIToolbox
  # function, which is why nothing appears in any plist when the toggle moves.
  # The Keyboard settings extension imports TISSetRomanSwitchState alongside
  # TISIsRomanSwitchEnabled and TISIsRomanSwitchAllowed, and all three resolve
  # out of Carbon.framework, so this calls them the same way.
  #
  # Being private API, it can disappear in a macOS update. Failure is therefore
  # non-fatal: the program reports and exits 0 so activation is not blocked.
  romanSwitch = pkgs.runCommandCC "roman-switch" { } ''
    cat > roman-switch.c <<'CEOF'
    #include <dlfcn.h>
    #include <stdio.h>
    #include <string.h>

    typedef unsigned char Boolean;

    int main(int argc, char **argv) {
      if (argc != 2 || (strcmp(argv[1], "on") && strcmp(argv[1], "off"))) {
        fprintf(stderr, "usage: roman-switch on|off\n");
        return 2;
      }
      Boolean want = strcmp(argv[1], "on") == 0;

      void *h = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", RTLD_LAZY);
      if (!h) {
        fprintf(stderr, "roman-switch: cannot load Carbon: %s\n", dlerror());
        return 0;
      }

      Boolean (*isAllowed)(void)   = dlsym(h, "TISIsRomanSwitchAllowed");
      Boolean (*isEnabled)(void)   = dlsym(h, "TISIsRomanSwitchEnabled");
      void    (*setState)(Boolean) = dlsym(h, "TISSetRomanSwitchState");

      if (!isAllowed || !isEnabled || !setState) {
        fprintf(stderr, "roman-switch: private API missing, leaving Caps Lock alone\n");
        return 0;
      }

      if (!isAllowed()) return 0;          /* no non-Latin source enabled */
      if (isEnabled() == want) return 0;   /* already there */

      setState(want);
      printf("changed\n");
      return 0;
    }
    CEOF
    mkdir -p $out/bin
    $CC -O2 -o $out/bin/roman-switch roman-switch.c
  '';

  # UserKeyMapping values are 64-bit: the high 32 bits are the HID usage page,
  # the low 32 bits the usage. Keyboard/keypad is page 0x07; the fn key lives on
  # Apple's vendor-defined top case page 0xFF instead.
  keyboardPage = usage: 30064771072 + usage; # 0x700000000 + usage

  keys = {
    leftControl = keyboardPage 224; # 0xE0
    leftOption = keyboardPage 226; # 0xE2
    leftCommand = keyboardPage 227; # 0xE3
    rightCommand = keyboardPage 231; # 0xE7
    f18 = keyboardPage 109; # 0x6D
    fn = 1095216660483; # 0xFF00000003
  };

  remap = src: dst: {
    HIDKeyboardModifierMappingSrc = src;
    HIDKeyboardModifierMappingDst = dst;
  };

  # Cocoa modifier masks, as stored in com.apple.symbolichotkeys.
  shift = 131072;
  control = 262144;
  option = 524288;
  command = 1048576;

  # Apple virtual key codes, which are not the HID usages above.
  vkSpace = 49;
  vkF18 = 79;
  vkLeftArrow = 123;
  vkRightArrow = 124;

  # Symbolic hotkey ids. `defaults read com.apple.symbolichotkeys` lists them.
  # macOS's own table, in KeyboardSettings.appex/Contents/Resources/ko.lproj/
  # DefaultShortcutsTable.xml, names 79 "Move to previous space" and 81 "Move to
  # next space", each with a `slow_sybmolichotkey` partner — the same chord plus
  # shift, which walks the space with the animation slowed. Rebinding one
  # without the other leaves the pair inconsistent, so both move together.
  hotkeyIds = {
    previousInputSource = 60; # 이전 입력 소스 선택
    spotlight = 64;
    previousSpace = 79;
    previousSpaceSlow = 80;
    nextSpace = 81;
    nextSpaceSlow = 82;
    dockHiding = 52; # ⌘⌥D, "Turn Dock hiding on/off"
  };

  # Terminal publishes these through the macOS Services system. `pbs -dump`
  # reports uppercase A and M as their defaults, which Services interprets as
  # command+shift+A/M. The preference keys use Terminal's invariant bundle id,
  # English default menu title and service selector, independent of the current
  # UI language.
  serviceIds = {
    searchManPages = "com.apple.Terminal - Search man Page Index in Terminal - searchManPages";
    openManPage = "com.apple.Terminal - Open man Page in Terminal - openManPage";
  };

  # `-dict-add` rather than a plain write, and therefore an activation script
  # rather than `system.defaults.CustomUserPreferences`: nix-darwin writes a
  # whole key at once, and AppleSymbolicHotKeys is one dictionary holding every
  # shortcut on the system. Writing it wholesale would drop the twenty-odd
  # entries not mentioned here.
  #
  # parameters is (ASCII character, virtual key code, modifier mask), where
  # 65535 means the key has no ASCII equivalent.
  # A system shortcut always wins over an application's, so one that is in the
  # way has to be switched off rather than worked around.
  disableHotkey = id: ''
    /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add ${toString id} "
      <dict><key>enabled</key><false/></dict>"
  '';

  setHotkey = id: params: ''
    /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add ${toString id} "
      <dict>
        <key>enabled</key><true/>
        <key>value</key>
        <dict>
          <key>type</key><string>standard</string>
          <key>parameters</key>
          <array>${lib.concatMapStrings (p: "<integer>${toString p}</integer>") params}</array>
        </dict>
      </dict>"
  '';

  # Match the unchecked state in System Settings > Keyboard > Keyboard
  # Shortcuts > Services. KeyboardSettings saves service actions through
  # AppKit's _NSSaveServiceActions, which writes the pbs domain. Current macOS
  # stores both the legacy enabled_* flags and the presentation modes.
  # `-dict-add` preserves every unrelated service preference.
  disableService = service: ''
    /usr/bin/defaults write pbs NSServicesStatus -dict-add ${lib.escapeShellArg service} "
      <dict>
        <key>enabled_context_menu</key><false/>
        <key>enabled_services_menu</key><false/>
        <key>presentation_modes</key>
        <dict>
          <key>ContextMenu</key><false/>
          <key>ServicesMenu</key><false/>
        </dict>
      </dict>"
  '';

  expectedHotkeysJson = builtins.toJSON {
    "${toString hotkeyIds.dockHiding}" = {
      enabled = false;
    };
    "${toString hotkeyIds.previousInputSource}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkF18
          0
        ];
      };
    };
    "${toString hotkeyIds.spotlight}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkSpace
          option
        ];
      };
    };
    "${toString hotkeyIds.previousSpace}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkLeftArrow
          (command + option)
        ];
      };
    };
    "${toString hotkeyIds.previousSpaceSlow}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkLeftArrow
          (command + option + shift)
        ];
      };
    };
    "${toString hotkeyIds.nextSpace}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkRightArrow
          (command + option)
        ];
      };
    };
    "${toString hotkeyIds.nextSpaceSlow}" = {
      enabled = true;
      value = {
        type = "standard";
        parameters = [
          65535
          vkRightArrow
          (command + option + shift)
        ];
      };
    };
  };
in
{
  system.keyboard.enableKeyMapping = true;

  # A four-way rotation, plus the right command key as the Korean toggle:
  #
  #   fn -> left command -> left option -> left control -> fn
  #
  # hidutil reads every Src against the original hardware key, so writing a
  # cycle is well defined; the entries are not applied in sequence.
  #
  # Consequence worth knowing: with fn now acting as command, the media
  # functions of F1-F12 move to the physical left control key, which is what
  # sends fn after the rotation. That pairs with the fnState default in
  # modules/darwin.nix, which makes F1-F12 function keys to begin with.
  #
  # Right command becomes F18 rather than lang1. lang1 is the usage Apple's own
  # Korean keyboards send for 한/영, and hidutil accepts it, but macOS does not
  # act on it from a remapped key. The recipe that does work is to send an
  # otherwise unused key and bind it to the input-source shortcut below.
  # This option is `internal = true` in nix-darwin, so it carries no
  # compatibility promise and could change without the usual rename shim. There
  # is no public alternative: the documented options (swapLeftCtrlAndFn,
  # swapLeftCommandAndLeftAlt, ...) are fixed pairs and cannot express a
  # four-way rotation. Worth re-checking whenever the nix-darwin input moves.
  system.keyboard.userKeyMapping = [
    (remap keys.fn keys.leftCommand)
    (remap keys.leftCommand keys.leftOption)
    (remap keys.leftOption keys.leftControl)
    (remap keys.leftControl keys.fn)
    (remap keys.rightCommand keys.f18)
  ];

  # And again at every boot, because activation is the only place nix-darwin
  # applies the mapping and `hidutil property --set` does not survive one.
  #
  # hidutil writes into IOKit at run time. There is no file it persists to, so
  # the mapping lives exactly as long as the machine stays up: activation sets
  # it, a reboot drops it, and nothing puts it back until the next switch. On a
  # laptop that switches often the gap is easy to miss. On a Mac that reboots
  # unattended and is then driven over SSH, the keyboard is simply wrong until
  # someone notices — which is how this was found.
  #
  # A daemon rather than an agent: hidutil as root sets the mapping for the
  # whole machine including the login window, and there is no user session to
  # wait for. RunAtLoad with no KeepAlive, because the command sets a property
  # and exits — there is nothing to supervise.
  #
  # `config.system.keyboard.userKeyMapping` rather than a second copy of the
  # list, so this and nix-darwin's own activation cannot drift apart.
  #
  # What it still does not cover: the mapping is per matching device and is
  # dropped when one re-enumerates, so an external keyboard plugged in after
  # boot starts unmapped. Nothing short of a watcher fixes that, and there is no
  # external keyboard here.
  launchd.daemons.keyboard-mapping = lib.mkIf config.system.keyboard.enableKeyMapping {
    serviceConfig = {
      ProgramArguments = [
        "/usr/bin/hidutil"
        "property"
        "--set"
        ''{"UserKeyMapping":${builtins.toJSON config.system.keyboard.userKeyMapping}}''
      ];
      RunAtLoad = true;
      KeepAlive = false;
    };
  };

  system.activationScripts.postActivation.text = ''
    launchctl asuser "$(id -u -- ${primaryUser})" sudo --user=${primaryUser} -- /bin/bash -e -s -- "''${userDefaultsChanged:-0}" <<'KEYBOARD_EOF'
      userDefaultsChanged="$1"
      keyboardChanged=0

      # Check all managed symbolic hotkeys at once before writing.
      if ! (
        /usr/bin/defaults export com.apple.symbolichotkeys - 2>/dev/null \
          | /usr/bin/plutil -convert json -o - - 2>/dev/null \
          | ${lib.getExe pkgs.jq} -e --argjson expected ${lib.escapeShellArg expectedHotkeysJson} \
            '(.AppleSymbolicHotKeys? // {}) as $cur | ($expected | to_entries | all(.key as $k | $cur[$k] == .value))' \
            >/dev/null 2>&1
      ); then
        # 한/영. Right command sends F18 (see userKeyMapping), and F18 selects the
        # previous input source, which with one Latin and one Korean source is a
        # straight toggle.
        ${setHotkey hotkeyIds.previousInputSource [
          65535
          vkF18
          0
        ]}

        ${setHotkey hotkeyIds.spotlight [
          65535
          vkSpace
          option
        ]}

        # ⌘⌥D is the terminal's split-down binding (home/roles/darwin-laptop.nix),
        # and macOS claims it for toggling Dock hiding. Nothing is lost by giving
        # it up: `system.defaults.dock.autohide` is set here, so activation would
        # undo whatever the toggle did anyway.
        ${disableHotkey hotkeyIds.dockHiding}

        # Spaces move on command+option+arrow. The slow partners take the same
        # chord plus shift, matching how macOS pairs them by default.
        ${setHotkey hotkeyIds.previousSpace [
          65535
          vkLeftArrow
          (command + option)
        ]}
        ${setHotkey hotkeyIds.previousSpaceSlow [
          65535
          vkLeftArrow
          (command + option + shift)
        ]}
        ${setHotkey hotkeyIds.nextSpace [
          65535
          vkRightArrow
          (command + option)
        ]}
        ${setHotkey hotkeyIds.nextSpaceSlow [
          65535
          vkRightArrow
          (command + option + shift)
        ]}
        keyboardChanged=1
      fi

      # Terminal's Services claim ⌘⇧A for searching the man-page index and ⌘⇧M
      # for opening a man page. Disable the services through the same pbs
      # preferences System Settings owns; no resident key broker is involved.
      if ! (
        /usr/bin/defaults export pbs - 2>/dev/null \
          | /usr/bin/plutil -convert json -o - - 2>/dev/null \
          | ${lib.getExe pkgs.jq} -e \
            --arg s1 ${lib.escapeShellArg serviceIds.searchManPages} \
            --arg s2 ${lib.escapeShellArg serviceIds.openManPage} \
            'def disabled: (type == "object" and .enabled_context_menu == false and .enabled_services_menu == false and .presentation_modes?.ContextMenu == false and .presentation_modes?.ServicesMenu == false); (.NSServicesStatus?[$s1]? | disabled) and (.NSServicesStatus?[$s2]? | disabled)' \
            >/dev/null 2>&1
      ); then
        ${disableService serviceIds.searchManPages}
        ${disableService serviceIds.openManPage}
        /System/Library/CoreServices/pbs -flush
        keyboardChanged=1
      fi

      # Caps Lock stays Caps Lock; 한/영 is the right command key above.
      romanOut=$(${romanSwitch}/bin/roman-switch off)
      if [ "$romanOut" = "changed" ]; then
        keyboardChanged=1
      fi

      # nix-darwin writes the `system.defaults` plists but never asks macOS to
      # re-read them, so keyboard and trackpad changes would sit in the preference
      # files until the next login. This is the same refresh System Settings
      # itself performs, run as the user because the defaults are in the user
      # domain. Shortcut changes are read by the WindowServer and may still want
      # a log out.
      if [ "$userDefaultsChanged" -eq 1 ] || [ "$keyboardChanged" -eq 1 ]; then
        /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
      fi
    KEYBOARD_EOF
  '';
}
