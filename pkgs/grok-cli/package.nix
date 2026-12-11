# xAI's Grok Build CLI. The upstream installer downloads the stable channel
# from https://x.ai/cli and rewrites the shell profile. This package fetches
# the same zstd artifact. On macOS the bytes stay untouched so the Developer
# ID signature survives.
{
  fetchurl,
  lib,
  stdenvNoCC,
  writableTmpDirAsHomeHook,
  zstd,
  manifestFile,
}:
let
  release = import ../release-manifest.nix { inherit lib; };
  asset = release.github {
    inherit manifestFile;
    assetName =
      {
        "aarch64-darwin" = "grok-macos-aarch64.zst";
        "aarch64-linux" = "grok-linux-aarch64.zst";
        "x86_64-linux" = "grok-linux-x86_64.zst";
      }
      .${stdenvNoCC.hostPlatform.system}
        or (throw "grok-cli does not publish a binary for ${stdenvNoCC.hostPlatform.system}");
  };
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "grok-cli";
  inherit (asset) version;

  src = fetchurl { inherit (asset) url hash; };
  strictDeps = true;
  dontUnpack = true;
  dontBuild = true;
  # The macOS binary is Developer ID signed. Fixup would rewrite it.
  dontFixup = true;
  dontStrip = true;

  nativeBuildInputs = [ zstd ];

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    zstd -q -dc "$src" > "$out/bin/grok"
    chmod 755 "$out/bin/grok"
    runHook postInstall
  '';

  nativeInstallCheckInputs = [ writableTmpDirAsHomeHook ];
  doInstallCheck = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/grok" --version | grep -qF "grok ${finalAttrs.version}"
    runHook postInstallCheck
  '';

  meta = {
    description = "Grok Build, xAI's terminal coding agent";
    homepage = "https://x.ai/cli";
    license = lib.licenses.unfree;
    mainProgram = "grok";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    maintainers = [ ];
  };
})
