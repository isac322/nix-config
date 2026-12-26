# Packages this configuration needs that nixpkgs does not have, and the three
# it has in a form this configuration cannot use.
#
# They are added through an overlay rather than referenced as bare paths so
# that `pkgs.posthog-cli` works everywhere `pkgs` does — including inside
# home-manager modules, which never see this directory.
argsOrFinal:
let
  impl =
    {
      beardriveChecksums ? null,
      npmSourceOverrides ? { },
      releaseManifests ? { },
      sourceInputs ? { },
    }:
    final: prev:
    let
      release = import ./release-manifest.nix { inherit (final) lib; };
      bunAsset =
        system:
        let
          names = {
            "aarch64-darwin" = version: "bun-darwin-aarch64.zip";
            "aarch64-linux" = version: "bun-linux-aarch64.zip";
            "x86_64-linux" = version: "bun-linux-x64.zip";
          };
        in
        release.github {
          manifestFile = releaseManifests.bun;
          tagPrefix = "bun-v";
          assetName = names.${system};
        };
    in
    {
      posthog-cli = final.callPackage ./posthog-cli/package.nix {
        manifestFile = releaseManifests.posthog;
      };
      axiom-cli = final.callPackage ./axiom-cli/package.nix {
        manifestFile = releaseManifests.axiom;
      };
      langfuse-cli = final.callPackage ./langfuse-cli/package.nix {
        manifestFile = releaseManifests.langfuse;
      };
      vercel-cli = final.callPackage ./vercel-cli/package.nix {
        manifestFiles = {
          "aarch64-darwin" = releaseManifests.vercelDarwinArm64;
          "aarch64-linux" = releaseManifests.vercelLinuxArm64;
          "x86_64-linux" = releaseManifests.vercelLinuxX64;
        };
      };
      jevify-writing = final.callPackage ./jevify-writing/package.nix { };
      agy-hindsight = final.callPackage ./agy-hindsight/package.nix { };
      github-pr-wait = final.callPackage ./github-pr-wait/package.nix { };
      cleanup-ledger = final.callPackage ./cleanup-ledger/package.nix { };
      beardrive = final.callPackage ./beardrive/package.nix {
        checksumsFile = beardriveChecksums;
      };
      sentry = final.callPackage ./sentry/package.nix {
        manifestFile = releaseManifests.sentry;
      };
      ntn = final.callPackage ./ntn/package.nix {
        manifestFile = releaseManifests.ntn;
      };
      herdr-core = final.callPackage ./herdr-core/package.nix {
        manifestFile = releaseManifests.herdrCore;
      };
      herdr-app = final.callPackage ./herdr-app/package.nix {
        manifestFile = releaseManifests.herdrApp;
      };
      herdr-keepd = final.callPackage ./herdr-keepd/package.nix {
        manifestFile = releaseManifests.herdrKeep;
      };
      herdr-keep-client = final.callPackage ./herdr-keep-client/package.nix {
        manifestFile = releaseManifests.herdrKeep;
      };
      herdr-veil = final.callPackage ./herdr-veil/package.nix {
        manifestFile = releaseManifests.herdrVeil;
      };
      # On macOS supabase reads its keychain token only through Apple-signed
      # /usr/bin/security, so a new release never draws a keychain dialog
      # (docs/decisions/0033). Linux keeps the upstream binary.
      supabase-cli =
        let
          unwrapped = final.callPackage ./supabase-cli/package.nix {
            manifestFile = releaseManifests.supabase;
          };
        in
        if final.stdenv.hostPlatform.isDarwin then
          final.callPackage ./supabase-cli/keychain.nix { supabase-cli = unwrapped; }
        else
          unwrapped;
      grok-cli = final.callPackage ./grok-cli/package.nix {
        manifestFile = releaseManifests.grok;
      };
      # nixpkgs trails Argo CD by a minor release; the upstream CLI binary
      # follows the latest stable tag.
      argocd = final.callPackage ./argocd/package.nix {
        manifestFile = releaseManifests.argocd;
      };

      # On macOS gws reads its keychain key only through Apple-signed
      # /usr/bin/security, so a rebuilt gws never draws a keychain dialog
      # (docs/decisions/0033). Linux keeps the upstream package.
      gws =
        if final.stdenv.hostPlatform.isDarwin then
          final.callPackage ./gws/package.nix { gws = prev.gws; }
        else
          prev.gws;

      # Native Apple Silicon browser and virtual-display utilities. Camofox uses
      # the immutable Camoufox browser; DeskPad supplies the virtual display,
      # and displayplacer fixes its layout.
      camoufox = final.callPackage ./camoufox/package.nix {
        manifestFile = releaseManifests.camoufox;
      };
      camofox-browser = final.callPackage ./camofox-browser/package.nix {
        source = sourceInputs.camofoxBrowser;
      };
      camofox-mcp-session = final.callPackage ./camofox-mcp-session/package.nix { };
      camofox-url-handler = final.callPackage ./camofox-url-handler/package.nix { };
      deskpad = final.callPackage ./deskpad/package.nix {
        manifestFile = releaseManifests.deskpad;
      };
      displayplacer = final.callPackage ./displayplacer/package.nix {
        manifestFile = releaseManifests.displayplacer;
      };
      joern = final.callPackage ./joern/package.nix {
        manifestFile = releaseManifests.joern;
      };

      # macOS only in practice — it shells out to /usr/bin/security. Declared here
      # rather than in a role file because it is a program, and this is where this
      # repository's programs live.
      pinentry-keychain = final.callPackage ./pinentry-keychain/package.nix { };
      keychain-totp = final.callPackage ./keychain-totp/package.nix { };
      keychain-unlocked = final.callPackage ./keychain-unlocked/package.nix { };

      # Backport Vim 9.2.1170's GTK2 image fix only across its affected releases.
      vim-full =
        if
          final.lib.versionAtLeast prev.vim-full.version "9.2.1161"
          && final.lib.versionOlder prev.vim-full.version "9.2.1170"
        then
          prev.vim-full.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./vim/gtk2-image-compat.patch ];
          })
        else
          prev.vim-full;

      # Clang 23 rejects an incompatible pointer passed to `__atomic_store` in
      # gitstatus's libgit2 fork. Keep it a warning, as earlier Clang releases did.
      gitstatus =
        if
          final.stdenv.cc.isClang && final.lib.versionAtLeast (final.lib.getVersion final.stdenv.cc.cc) "23"
        then
          prev.gitstatus.override {
            callPackage =
              path: args:
              (prev.callPackage path args).overrideAttrs (old: {
                env = (old.env or { }) // {
                  NIX_CFLAGS_COMPILE = toString [
                    (old.env.NIX_CFLAGS_COMPILE or "")
                    "-Wno-error=incompatible-pointer-types"
                  ];
                };
              });
          }
        else
          prev.gitstatus;

      # mold 3.0.0's build.rs skips mold-wrapper.so on macOS (`mold -run` uses
      # ELF LD_PRELOAD and is unsupported there), while nixpkgs' postInstall
      # unconditionally moves `$out/lib/mold-wrapper.so`. Strip that move only
      # when present on Darwin so fixed releases hit the binary cache directly.
      mold-unwrapped =
        if
          final.stdenv.hostPlatform.isDarwin
          && final.lib.hasInfix "mold-wrapper.so" (prev.mold-unwrapped.postInstall or "")
        then
          prev.mold-unwrapped.overrideAttrs (old: {
            postInstall =
              builtins.replaceStrings
                [
                  ''
                    mkdir -p $out/lib/mold
                    mv $out/lib/mold-wrapper.so $out/lib/mold
                  ''
                ]
                [ "" ]
                (old.postInstall or "");
            passthru = (old.passthru or { }) // {
              tests = builtins.removeAttrs (old.passthru.tests or { }) [ "run" ];
            };
          })
        else
          prev.mold-unwrapped;

      # Work around NixOS/nixpkgs#594855: GHC 9.12 ships time-1.14 and
      # Cabal-syntax-3.14.2.0, which sit outside the cabal upper bounds of
      # language-docker 16.0.0 (`time <1.14`) and spdx 1.1.0.1
      # (`Cabal-syntax <3.13 || >=3.16.1.0`). Both libraries and hadolint
      # compile and pass their test suites once jailbroken. Guard each
      # override on GHC >= 9.12 and the unpatched affected version so upstream
      # fixes restore binary cache hits automatically.
      hadolint =
        let
          isUnpatched =
            drv:
            (drv.patches or [ ]) == [ ]
            && !(final.lib.hasInfix "jailbreak-cabal" (drv.postPatch or ""))
            && !(final.lib.hasInfix "Replace Cabal file with edited version" (drv.prePatch or ""));
          ghc912OrNewer = final.lib.versionAtLeast prev.haskellPackages.ghc.version "9.12";
          fixLanguageDocker =
            ghc912OrNewer
            && prev.haskellPackages.language-docker.version == "16.0.0"
            && isUnpatched prev.haskellPackages.language-docker;
          fixSpdx =
            ghc912OrNewer
            && prev.haskellPackages.spdx.version == "1.1.0.1"
            && isUnpatched prev.haskellPackages.spdx;
        in
        if fixLanguageDocker || fixSpdx then
          prev.haskell.lib.compose.justStaticExecutables (
            prev.haskellPackages.hadolint.override (
              final.lib.optionalAttrs fixLanguageDocker {
                language-docker = prev.haskell.lib.compose.doJailbreak prev.haskellPackages.language-docker;
              }
              // final.lib.optionalAttrs fixSpdx {
                spdx = prev.haskell.lib.compose.doJailbreak prev.haskellPackages.spdx;
              }
            )
          )
        else
          prev.hadolint;

      # omp's plugins as one node_modules tree, pinned here rather than fetched at
      # run time by `omp plugin install`.
      omp-bin = final.callPackage ./omp-bin/package.nix {
        manifestFile = releaseManifests.omp;
      };
      omp-plugins = final.callPackage ./omp-plugins {
        inherit sourceInputs;
        npmSourceOverrides = npmSourceOverrides.piCodegraph or { };
      };

      # This one replaces an existing attribute rather than adding one: nixpkgs'
      # `slack-cli` is a different project that took the name first. The reasoning
      # is in the package, since that is where it would be read.
      slack-cli = final.callPackage ./slack-cli/package.nix {
        manifestFile = releaseManifests.slack;
      };

      # Bun follows the version-controlled official release snapshot rather than
      # the pinned nixpkgs snapshot. `nix run .#update-packages` moves the version
      # and all three platform artifacts together.
      #
      # Overriding is cheap here in a way it would not be for, say, nodejs:
      # nixpkgs does not build Bun, it unpacks an upstream binary. The package
      # reads `passthru.sources`, not `src`, so replacing that set is the actual
      # source override; finalAttrs then updates meta fields from the new version.
      #
      # All three platforms are replaced although only the Macs currently install
      # Bun. This overlay is also applied on NixOS, and a partial source set could
      # combine one release version with another platform's artifact.
      bun =
        let
          darwinArm64 = bunAsset "aarch64-darwin";
          linuxArm64 = bunAsset "aarch64-linux";
          linuxX64 = bunAsset "x86_64-linux";
        in
        if prev.bun.version == darwinArm64.version then
          prev.bun
        else
          prev.bun.overrideAttrs (
            finalAttrs: prevAttrs: {
              version = darwinArm64.version;
              __intentionallyOverridingVersion = true;

              passthru = prevAttrs.passthru // {
                sources = {
                  "aarch64-darwin" = final.fetchurl {
                    inherit (darwinArm64) url hash;
                  };
                  "aarch64-linux" = final.fetchurl {
                    inherit (linuxArm64) url hash;
                  };
                  "x86_64-linux" = final.fetchurl {
                    inherit (linuxX64) url hash;
                  };
                };
              };
            }
          );

      # Follow cloudflare/cf's GitHub releases directly rather than waiting for
      # nixpkgs bumps to land in nixpkgs-unstable. nixpkgs's expression already
      # builds from the `cf@<version>` GitHub tag and a platform-independent
      # pnpm dependency archive, so overriding the version, source hash, and
      # pnpmDeps hash preserves its workerd fixups, Linux autoPatchelf, and
      # generated shell completions across all three platforms.
      cf =
        let
          manifest = builtins.fromJSON (builtins.readFile releaseManifests.cf);
        in
        if prev.cf.version == manifest.version then
          prev.cf
        else
          prev.cf.overrideAttrs (
            finalAttrs: prevAttrs: {
              inherit (manifest) version;
              __intentionallyOverridingVersion = true;

              src = prevAttrs.src.override {
                tag = manifest.tag_name;
                inherit (manifest) hash;
              };

              pnpmDeps = prevAttrs.pnpmDeps.override {
                inherit (finalAttrs) version src;
                hash = manifest.pnpmDepsHash;
              };
            }
          );

      # nixpkgs builds all four of Tempo's commands, three of which are the
      # server side of a trace store nothing here runs. Building only the CLI
      # takes the closure from 237 MiB to about 70 and keeps a binary called
      # `tempo` — which would read as the server — off PATH.
      tempo-cli = final.tempo.overrideAttrs (old: {
        pname = "tempo-cli";
        subPackages = [ "cmd/tempo-cli" ];
        meta = old.meta // {
          description = "Command line tool for Grafana Tempo";
          mainProgram = "tempo-cli";
        };
      });
    };
in
if argsOrFinal ? callPackage then impl { } argsOrFinal else impl argsOrFinal
