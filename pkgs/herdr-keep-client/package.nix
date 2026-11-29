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
    assetName = "herdr-keep-client.tar.gz";
  };
in
stdenvNoCC.mkDerivation {
  pname = "herdr-keep-client";
  inherit (asset) version;

  src = fetchurl { inherit (asset) url hash; };
  sourceRoot = "herdr-keep";
  dontFixup = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/share/herdr-keep"
    cp -R . "$out/share/herdr-keep/"
    runHook postInstall
  '';

  meta = {
    description = "Multi-machine workspace layout, themes, mods, and hooks for herdr-keep";
    homepage = "https://github.com/isac322/herdr-keep";
    license = lib.licenses.mit;
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    maintainers = [ ];
  };
}
