# Prebuilt Joern CLI distribution for Apple Silicon macOS and Linux. Includes
# the JVM frontends (`jssrc2cpg`, `rust2cpg`, `gosrc2cpg`, etc.) and their
# bundled native astgen binaries (`astgen`, `rust_ast_gen`, `goastgen`). Upstream
# shell wrappers invoke `greadlink` on Darwin and rely on JDK 21 and POSIX/GNU
# utilities on PATH/JAVA_HOME, so both are wired explicitly for stripped
# environments such as Codicta. JDK 21 is the only version upstream supports, so
# it replaces any inherited JAVA_HOME.
{
  autoPatchelfHook,
  bash,
  coreutils,
  fetchurl,
  gawk,
  gnugrep,
  gnused,
  icu,
  jdk21,
  lib,
  manifestFile,
  openssl,
  python3,
  stdenv,
  stdenvNoCC,
  unzip,
  zlib,
}:

let
  release = import ../release-manifest.nix { inherit lib; };
  asset = release.github {
    inherit manifestFile;
    assetName =
      {
        "aarch64-darwin" = "joern-cli-macos-arm64.zip";
        "aarch64-linux" = "joern-cli-linux-arm64.zip";
        "x86_64-linux" = "joern-cli-linux-x86_64.zip";
      }
      .${stdenvNoCC.hostPlatform.system}
        or (throw "joern package does not publish a binary for ${stdenvNoCC.hostPlatform.system}");
  };
  canExecute = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;
  runtimePath = lib.makeBinPath [
    bash
    coreutils
    gawk
    gnugrep
    gnused
  ];
in
stdenvNoCC.mkDerivation {
  pname = "joern";
  inherit (asset) version;

  src = fetchurl { inherit (asset) url hash; };
  dontUnpack = true;
  dontBuild = true;
  dontStrip = true;
  dontFixup = stdenvNoCC.hostPlatform.isDarwin;

  nativeBuildInputs = [
    python3
    unzip
  ]
  ++ lib.optionals stdenvNoCC.hostPlatform.isLinux [ autoPatchelfHook ];

  buildInputs = lib.optionals stdenvNoCC.hostPlatform.isLinux [
    stdenv.cc.cc.lib
    zlib
    openssl
    icu
  ];

  autoPatchelfIgnoreMissingDeps = lib.optionals stdenvNoCC.hostPlatform.isLinux [ "*" ];

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/share" "$out/bin"
    ${lib.getExe unzip} -q "$src" -d "$TMPDIR/unpacked"
    if [ -f "$TMPDIR/unpacked/joern-parse" ]; then
      mv "$TMPDIR/unpacked" "$out/share/joern-cli"
    elif [ -d "$TMPDIR/unpacked/joern-cli" ] && [ -f "$TMPDIR/unpacked/joern-cli/joern-parse" ]; then
      mv "$TMPDIR/unpacked/joern-cli" "$out/share/joern-cli"
    else
      echo "unexpected joern archive layout" >&2
      ls -la "$TMPDIR/unpacked" >&2
      exit 1
    fi

    ${lib.getExe python3} - "$out/share/joern-cli" "${coreutils}/bin/readlink" "${jdk21}" "${runtimePath}" <<'PY'
    from pathlib import Path
    import sys

    root = Path(sys.argv[1])
    gnu_readlink = sys.argv[2]
    jdk21 = sys.argv[3]
    runtime_path = sys.argv[4]
    inject = (
        f'JAVA_HOME="{jdk21}"\n'
        'export JAVA_HOME\n'
        f'PATH="''${{JAVA_HOME}}/bin''${{PATH:+:$PATH}}:{runtime_path}"\n'
    )

    for entry in sorted(root.iterdir()):
        if not entry.is_file() or entry.name.endswith(".bat") or entry.name.startswith("."):
            continue
        raw = entry.read_bytes()
        if not raw.startswith(b"#!"):
            continue
        text = raw.decode("utf-8")
        first_nl = text.find("\n")
        if first_nl < 0:
            continue
        shebang = text[: first_nl + 1]
        body = (
            text[first_nl + 1 :]
            .replace("greadlink", gnu_readlink)
            .replace("$(readlink ", f"$({gnu_readlink} ")
        )
        entry.write_text(shebang + inject + body, encoding="utf-8")
        entry.chmod(entry.stat().st_mode | 0o111)
    PY

    for tool in joern joern-parse joern-export joern-flow joern-scan joern-slice joern-vectors; do
      if [ -x "$out/share/joern-cli/$tool" ]; then
        ln -s "../share/joern-cli/$tool" "$out/bin/$tool"
      fi
    done

    runHook postInstall
  '';

  doInstallCheck = canExecute;
  installCheckPhase = ''
    runHook preInstallCheck
    env -i PATH=/usr/bin:/bin HOME="$TMPDIR" "$out/bin/joern-parse" --help >/dev/null
    env -i PATH=/usr/bin:/bin HOME="$TMPDIR" "$out/share/joern-cli/joern" --help >/dev/null
    runHook postInstallCheck
  '';

  meta = {
    description = "Open-source code analysis platform based on Code Property Graphs";
    homepage = "https://joern.io/";
    license = lib.licenses.asl20;
    mainProgram = "joern";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    maintainers = [ ];
  };
}
