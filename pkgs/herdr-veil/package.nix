{
  lib,
  python3,
  rustPlatform,
  source,
}:

let
  cargoToml = builtins.fromTOML (builtins.readFile "${source}/Cargo.toml");
in
rustPlatform.buildRustPackage {
  pname = "herdr-veil";
  version = cargoToml.package.version;

  src = source;
  cargoLock.lockFile = "${source}/Cargo.lock";

  nativeCheckInputs = [ python3 ];

  # Integration tests bind local Unix sockets / FIFOs; keep runtime paths short
  # inside the Nix sandbox so macOS SUN_LEN (104 bytes) never truncates them.
  preCheck = ''
    export XDG_RUNTIME_DIR="$(mktemp -d /tmp/hv-check.XXXXXX)"
  '';
  postCheck = ''
    rm -rf "$XDG_RUNTIME_DIR"
  '';

  postInstall = ''
    ln -s herdr-veil "$out/bin/herdr-veil-askpass"
    mkdir -p "$out/share/herdr-veil/mods/herdr-veil" "$out/share/herdr-veil/agents"
    cp -r mods/herdr-veil/. "$out/share/herdr-veil/mods/herdr-veil/"
    install -Dm644 agents/SKILL.md "$out/share/herdr-veil/agents/SKILL.md"
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/herdr-veil" --version | grep -qF "herdr-veil ${cargoToml.package.version}"
    test -L "$out/bin/herdr-veil-askpass"
    test -f "$out/share/herdr-veil/mods/herdr-veil/main.js"
    test -f "$out/share/herdr-veil/mods/herdr-veil/custom_skins.js"
    test -f "$out/share/herdr-veil/mods/herdr-veil/mod.json"
    test -f "$out/share/herdr-veil/agents/SKILL.md"
    runHook postInstallCheck
  '';

  meta = {
    description = cargoToml.package.description;
    homepage = "https://github.com/isac322/herdr-veil";
    license = lib.licenses.mit;
    mainProgram = "herdr-veil";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
  };
}
