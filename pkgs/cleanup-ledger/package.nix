{
  lib,
  python3,
  makeWrapper,
  git,
}:

python3.pkgs.buildPythonApplication {
  pname = "cleanup-ledger";
  version = "0.1.0";
  pyproject = false;
  src = lib.cleanSource ./.;

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ git ];
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    PYTHONDONTWRITEBYTECODE=1 ${python3.interpreter} -m unittest discover -s tests -v
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 src/cleanup_ledger.py $out/bin/cleanup-ledger
    wrapProgram $out/bin/cleanup-ledger --suffix PATH : ${lib.makeBinPath [ git ]}
    runHook postInstall
  '';

  meta = {
    description = "Append-only JSONL cleanup-resource ledger manager and ownership-safe sweeper";
    mainProgram = "cleanup-ledger";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
  };
}
