{
  fetchurl,
  lib,
  stdenvNoCC,
  manifestFile,
}:

let
  release = import ../release-manifest.nix { inherit lib; };
  asset = release.github {
    inherit manifestFile;
    assetName =
      {
        "aarch64-darwin" = "herdr-veil-macos-aarch64.tar.gz";
        "aarch64-linux" = "herdr-veil-linux-aarch64.tar.gz";
        "x86_64-linux" = "herdr-veil-linux-x86_64.tar.gz";
      }
      .${stdenvNoCC.hostPlatform.system}
        or (throw "herdr-veil does not publish a binary for ${stdenvNoCC.hostPlatform.system}");
  };
in
stdenvNoCC.mkDerivation {
  pname = "herdr-veil";
  inherit (asset) version;

  src = fetchurl { inherit (asset) url hash; };
  sourceRoot = "herdr-veil";
  dontFixup = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 herdr-veil "$out/bin/herdr-veil"
    ln -s herdr-veil "$out/bin/herdr-veil-askpass"
    mkdir -p "$out/share/herdr-veil/mods/herdr-veil" "$out/share/herdr-veil/agents"
    cp -r mods/herdr-veil/. "$out/share/herdr-veil/mods/herdr-veil/"
    install -Dm644 agents/SKILL.md "$out/share/herdr-veil/agents/SKILL.md"
    runHook postInstall
  '';

  doInstallCheck = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/herdr-veil" --version | grep -qF "herdr-veil ${asset.version}"
    test -L "$out/bin/herdr-veil-askpass"
    test -f "$out/share/herdr-veil/mods/herdr-veil/main.js"
    test -f "$out/share/herdr-veil/mods/herdr-veil/custom_skins.js"
    test -f "$out/share/herdr-veil/mods/herdr-veil/mod.json"
    test -f "$out/share/herdr-veil/agents/SKILL.md"
    runHook postInstallCheck
  '';

  meta = {
    description = "Ephemeral, zero-storage blind secret handoff for Herdr (herdr-app + herdr-core)";
    homepage = "https://github.com/isac322/herdr-veil";
    license = lib.licenses.mit;
    mainProgram = "herdr-veil";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    maintainers = [ ];
  };
}
