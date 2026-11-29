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
        "aarch64-darwin" = "herdr-keepd-macos-aarch64.tar.gz";
        "aarch64-linux" = "herdr-keepd-linux-aarch64.tar.gz";
        "x86_64-linux" = "herdr-keepd-linux-x86_64.tar.gz";
      }
      .${stdenvNoCC.hostPlatform.system}
        or (throw "herdr-keepd does not publish a binary for ${stdenvNoCC.hostPlatform.system}");
  };
in
stdenvNoCC.mkDerivation {
  pname = "herdr-keepd";
  inherit (asset) version;

  src = fetchurl { inherit (asset) url hash; };
  sourceRoot = ".";
  # Preserve the upstream binary signature / static musl ELF build-id note.
  dontFixup = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 herdr-keepd "$out/bin/herdr-keepd"
    runHook postInstall
  '';

  doInstallCheck = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/herdr-keepd" version --json | grep -qF "\"version\":\"${asset.version}\""
    runHook postInstallCheck
  '';

  meta = {
    description = "Stateful sidecar daemon, SQLite store, and SSH hub for herdr-keep";
    homepage = "https://github.com/isac322/herdr-keep";
    license = lib.licenses.mit;
    mainProgram = "herdr-keepd";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    maintainers = [ ];
  };
}
