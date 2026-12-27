# @askjo/camofox-browser publishes built JavaScript and a complete npm lock.
# importNpmLock turns every registry tarball into an immutable store reference,
# so source and dependencies can move together with the upstream revision.
#
# The package's postinstall script downloads Camoufox. Lifecycle
# scripts are deliberately disabled: Camoufox is the separate immutable Nix
# package below, and downloading another copy during either build or runtime
# would be both impure and the wrong architecture-selection boundary.
{
  lib,
  stdenv,
  buildNpmPackage,
  importNpmLock,
  makeWrapper,
  jq,
  camoufox,
  source,
}:

let
  camoufoxExecutable =
    if stdenv.hostPlatform.isDarwin then
      "${camoufox}/Applications/Camoufox.app/Contents/MacOS/camoufox"
    else
      "${camoufox}/lib/camoufox/camoufox-bin";
  package = builtins.fromJSON (builtins.readFile "${source}/package.json");
  rawNpmDeps = importNpmLock { npmRoot = source; };
  npmDeps = rawNpmDeps.overrideAttrs (previous: {
    nativeBuildInputs = (previous.nativeBuildInputs or [ ]) ++ [ jq ];
    # importNpmLock rewrites the lock to store paths, but npm still checks
    # package.json `overrides` against them. Replace every override version
    # that matches the locked top-level package with that store path, so new
    # or bumped upstream overrides follow the lock without editing this file.
    buildCommand = (previous.buildCommand or "") + ''
      jq --slurpfile lock "$out/package-lock.json" '
        $lock[0].packages as $locked
        | def resolve:
            with_entries(
              if (.value | type) == "object" then
                .value |= resolve
              elif (.value | type) == "string"
                and $locked["node_modules/\(.key)"].version == .value then
                .value = $locked["node_modules/\(.key)"].resolved
              else
                .
              end
            );
          .overrides |= resolve
      ' "$out/package.json" > package.json
      mv package.json "$out/package.json"
    '';
  });
in
buildNpmPackage {
  pname = "camofox-browser";
  inherit (package) version;

  src = source;

  # Use the upstream source and lock file as one flake input. importNpmLock
  # consumes every registry integrity from that lock directly, so dependency
  # changes do not require a separately maintained npmDepsHash.
  # Upstream defaults to headless unless its interactive mode is `desktop`.
  # The wrapper selects that mode only on Darwin; Linux keeps the upstream
  # virtual-display path and remains headless if Xvfb is unavailable.
  #
  # Upstream's sessionKey only selected the group used when a tab was created.
  # Listing and every tabId operation still searched all groups under userId,
  # so clients sharing cookies also shared tab visibility and control. Keep the
  # REST compatibility path when no sessionKey is supplied, but make the MCP
  # adapter send it on every operation and enforce that group on the server.
  #
  # Playwright can deliver a click to the page and still time out waiting for
  # its own acknowledgement. Upstream then runs a raw mouse sequence, so the
  # page receives a second click about 130ms later; a save button submits
  # twice. Witness page-level clicks around each attempt and skip the fallback
  # when the click already landed, keeping the fallback for pages where the
  # event never arrives.
  #
  # Upstream 1.19.0 exposes native select and keyboard press tools. Retain
  # their canonical definitions and request options, adding only sessionKey
  # forwarding and enforcement to preserve isolation between MCP clients.
  #
  # Camoufox humanizes every cursor path, which costs seconds per click and is
  # unwanted while measuring UI latency. Keep it on by default and allow
  # CAMOFOX_HUMANIZE=0 to turn it off for a measurement run.
  #
  # Typing a password or TOTP code directly through camofox_type puts the
  # plaintext secret into the tool-call arguments and session transcript.
  # Allow camofox_type to read the text from a local file (textFile) and
  # unlink it immediately so credentials never pass through model context.
  #
  # Upstream closes a session within a minute of its last tab closing. Keep the
  # empty session until SESSION_TIMEOUT_MS (30 minutes here, set on the wrapper
  # below) and save its state when it goes idle instead of tearing down early.
  #
  # Playwright Firefox has no protocol API for offline per-origin localStorage,
  # so both newContext({ storageState }) and context.storageState() open a
  # synthetic browser window and navigate through every stored origin with no
  # timeout. Restore cookies over IPC (origins: []), seed saved top-level
  # localStorage lazily via a disposable Juggler-sandbox init script, capture
  # top-level localStorage in-place on live pages before navigation/close/idle,
  # and filter out loopback/private/local origins, expired cookies, and
  # oversized cache blobs.
  patches = [
    ./session-isolation.patch
    ./click-witness.patch
    ./select-tool.patch
    ./press-tool.patch
    ./type-file.patch
    ./humanize-toggle.patch
    ./keep-empty-session.patch
    ./lazy-storage-persistence.patch
  ];
  postPatch = ''
    # Passing locale/timezoneId to Playwright's browser.newContext() enables
    # Juggler-level emulation on the main frame while cross-origin iframes
    # (such as Cloudflare Turnstile) read Camoufox's C++ CAMOU_CONFIG, causing
    # iframe/main-frame mismatch blocks. Pass directIdentity.timezoneId into
    # camoufox launchOptions(config) at the C++ layer instead.
    substituteInPlace lib/browser-identity.js \
      --replace-fail \
        "  return directIdentity ? { ...directIdentity } : {};" \
        "  return {};"

    # The canvas already renders on this host, so keep Firefox's stock readback:
    # random data matches private browsing and triggers PRIVATE_BROWSING blocks.
    substituteInPlace server.js \
      --replace-fail \
        "locale: launchLocale({ hasProxy: !!proxyPool, directIdentity: CONFIG.directIdentity })," \
        "config: !launchProxy && CONFIG.directIdentity?.timezoneId ? { timezone: CONFIG.directIdentity.timezoneId } : {}, i_know_what_im_doing: true, canvas_noise: false, locale: launchLocale({ hasProxy: !!proxyPool, directIdentity: CONFIG.directIdentity })," \
      --replace-fail \
        "firefox_user_prefs: { 'dom.disable_open_during_load': false }," \
        "firefox_user_prefs: { 'dom.disable_open_during_load': false, 'privacy.baselineFingerprintingProtection': false, 'privacy.fingerprintingProtection': false, 'privacy.fingerprintingProtection.pbmode': false, 'privacy.resistFingerprinting': false, 'privacy.resistFingerprinting.pbmode': false, 'toolkit.cosmeticAnimations.enabled': true },"
  '';

  inherit npmDeps;
  npmConfigHook = importNpmLock.npmConfigHook;

  # --include=optional is intentional. impit supplies its native N-API module
  # through optional platform packages, including both Darwin and Linux arm64.
  # --ignore-scripts keeps those prebuilt artifacts while suppressing every
  # lifecycle hook, especially the Camoufox downloader.
  npmFlags = [
    "--ignore-scripts"
    "--include=optional"
    "--omit=dev"
    "--legacy-peer-deps"
  ];
  dontNpmBuild = true;
  dontBuild = true;
  dontNpmPrune = true;

  nativeBuildInputs = [ makeWrapper ];

  # Only the REST server launches Camoufox. The camoufox package reads the
  # browser's resources beside this executable; the MCP entry point only
  # forwards requests to that server. The one runtime download left is fpgen's
  # fingerprint model, pinned by sha256 upstream and cached under $HOME.
  postInstall = ''
    wrapProgram "$out/bin/camofox-browser" \
      --set CAMOUFOX_EXECUTABLE "${camoufoxExecutable}" \
      --set CAMOFOX_DISABLE_DEFAULT_ADDONS 1 \
      --set CAMOFOX_CRASH_REPORT_ENABLED false \
      --set-default CAMOFOX_LOCALE "en-US" \
      --set-default CAMOFOX_TIMEZONE "Asia/Seoul" \
      --set-default SESSION_TIMEOUT_MS 1800000 \
      ${lib.optionalString stdenv.hostPlatform.isDarwin "--set CAMOFOX_INTERACTIVE desktop \\"}
      --set SENTRY_DSN ""
  '';

  meta = {
    description = "Camofox browser automation server and MCP integration";
    homepage = "https://github.com/jo-inc/camofox-browser";
    license = lib.licenses.mit;
    mainProgram = "camofox-browser";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
    ];
    maintainers = [ ];
  };
}
