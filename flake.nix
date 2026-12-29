{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    dotfiles = {
      url = "github:aldur/dotfiles";
      inputs = {
        # We rely on `nixpkgs-darwin` to fetch the mlx wheel and its hash.
        # We do not override it on purpose.
        nixpkgs.follows = "nixpkgs";
        nixpkgs-unstable.follows = "nixpkgs";
        agenix.follows = "";
        clipshare.follows = "";
        dashp.follows = "";
        detnix.follows = "";
        home-manager.follows = "";
        nix-index-database.follows = "";
        nixCats.follows = "";
        preservation.follows = "";
      };
    };
  };

  outputs =
    { self, nixpkgs, dotfiles, ... }:
    let
      system = "aarch64-darwin";
      pkgs = nixpkgs.legacyPackages.${system};

      llama-cpp =
        (pkgs.llama-cpp.override {
          cpuArchDynamicDispatch = false; # Incompatible with a static binary.
        }).overrideAttrs
          (
            finalAttrs: old: {
              # Track upstream releases independently of nixpkgs.
              version = "1.2.0";
              passthru.updatePin.args = "--version=stable --use-github-releases --version-regex 'v(.*)'";
              # nixpkgs backports target its own source version.
              patches = [ ];
              src = pkgs.fetchFromGitHub {
                owner = "ggml-org";
                repo = "llama.cpp";
                tag = "v${finalAttrs.version}";
                hash = "sha256-dxhLLqhme7PI0HYjNCG+wWHeNPHSSjJqzazTp1inWiw=";
                leaveDotGit = true;
                postFetch = ''
                  git -C "$out" rev-parse --short HEAD > $out/COMMIT
                  find "$out" -name .git -print0 | xargs -0 rm -rf
                '';
              };
              npmDepsHash = "sha256-DTRhawes52okfj8z8F5fhrU7KeAOUoxyAcb1xaaRyiw=";
              cmakeFlags =
                builtins.filter (f: builtins.match "-D(GGML_NATIVE|BUILD_SHARED_LIBS).*" f == null) (
                  old.cmakeFlags or [ ]
                )
                ++ [
                  "-DGGML_NATIVE=ON" # Enable CPU optimizations for M series.
                  "-DBUILD_SHARED_LIBS=OFF" # Make it a fat static binary.
                ];
              preConfigure = ''
                export NIX_ENFORCE_NO_NATIVE=0
                ${old.preConfigure or ""}
              '';
              # The macOS e2e suite checks the server with Metal in its runtime sandbox.
              doCheck = false;
            }
          );

      splash = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
        pname = "splash";
        passthru.updatePin.args = "--version=stable --use-github-releases";
        version = "1.9.2";
        src = pkgs.fetchurl {
          url = "https://github.com/incoai/splash/releases/download/${finalAttrs.version}/splash-${finalAttrs.version}-arm64-macos26.tar.gz";
          hash = "sha256-H9lvXk1bITk1VE9+Qq7+Mr0kvlfAzBp4ApJjjlMrQZw=";
        };
        # Keep the signed Python runtime and Metal libraries intact.
        dontFixup = true;
        dontBuild = true;
        installPhase = ''
          mkdir -p "$out/bin"
          cp -R . "$out/libexec"
          cat > "$out/bin/splash" <<EOF
          #!${pkgs.runtimeShell}
          exec "$out/libexec/python/bin/python3" -I -B -u "$out/libexec/install/launcher.py" "\$@"
          EOF
          chmod +x "$out/bin/splash"
        '';
      });

      # MLX equivalent of llama-server: `mlx_lm.server` (ml-explore/mlx-lm)
      # speaks the same OpenAI-compatible HTTP API (/v1/chat/completions,
      # /v1/models, /health) on localhost.
      #
      # nixpkgs builds the `mlx` python package with MLX_BUILD_METAL=OFF (the
      # `metal` shader compiler is proprietary and unavailable in the build
      # sandbox), so it does no GPU acceleration. Metal support comes from the
      # dotfiles `mlx` overlay (prebuilt Apple-Silicon PyPI wheel), applied to
      # a nixpkgs instance of its own so the main `pkgs` — and its binary
      # cache hits — stay untouched by the python package-set extensions.
      pkgsMlx = import nixpkgs {
        inherit system;
        overlays = [ dotfiles.overlays.mlx ];
      };

      # The overlay selects the Python version for the pinned Metal wheel.
      # Apply local fixes only to this interpreter so build tools can use
      # cached Python packages.
      mlxPython = pkgsMlx.mlx-python.override {
        self = mlxPython;
        packageOverrides = _: pyPrev: {
          mlx = pyPrev.mlx.overrideAttrs (old: {
            # The upstream hook exits before signing and import checks.
            # Keep its exit in a subshell so those steps can run.
            postFixup = ''
              (
                ${old.postFixup or ""}
              )
            '';
          });
          mlx-lm = pyPrev.mlx-lm.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./patches/mlx-lm-unix-socket.patch ];
            passthru = old.passthru // {
              updatePin.exempt = "The flake inputs set the MLX package version.";
            };
            makeWrapperArgs = (old.makeWrapperArgs or [ ]) ++ filelockWrapperArgs;
          });
        };
      };

      # Load the patched module through the server wrappers. An override in
      # the Python package set also rebuilds PyTorch and build tools.
      filelock = mlxPython.pkgs.filelock.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          if test -f src/filelock/_strict.py; then
            module=src/filelock/_strict.py
            support='_HAS_LINK and os.link in os.supports_follow_symlinks'
          else
            module=src/filelock/_soft/_strict/_publication.py
            support=SUPPORTS.link_follow_symlinks
          fi
          substituteInPlace "$module" --replace-fail \
            '_LINK_HONORS_FOLLOW_SYMLINKS: Final[bool] = _probe_link_follow_symlinks()' \
            "_LINK_HONORS_FOLLOW_SYMLINKS: Final[bool] = $support"
        '';
        postCheck = ''
          ${old.postCheck or ""}
          PYTHONPATH="$out/${mlxPython.sitePackages}:$PYTHONPATH" \
            python ${./tests/filelock-import.py}
        '';
      });
      filelockWrapperArgs =
        pkgs.lib.optionals (pkgs.lib.versionAtLeast mlxPython.pkgs.filelock.version "3.30")
          [
            "--prefix"
            "PYTHONPATH"
            ":"
            "${filelock}/${mlxPython.sitePackages}"
          ];

      # `mlx_lm.server` (and the rest of the mlx_lm.* CLI) on PATH.
      mlx-lm = mlxPython.pkgs.toPythonApplication mlxPython.pkgs.mlx-lm;

      # `mlx_vlm.server`: OpenAI-compatible server for MLX *vision* models. Same
      # Metal-enabled package set; sandbox.sh picks it automatically for models
      # whose config carries a vision tower.
      mlx-vlm = mlxPython.pkgs.toPythonApplication (
        mlxPython.pkgs.mlx-vlm.overrideAttrs (old: {
          passthru = old.passthru // {
            updatePin.exempt = "The flake inputs set the MLX package version.";
          };
          makeWrapperArgs = (old.makeWrapperArgs or [ ]) ++ filelockWrapperArgs;
          propagatedBuildInputs = (old.propagatedBuildInputs or [ ]) ++ [
            mlxPython.pkgs.torch
            mlxPython.pkgs.torchvision
          ];
          patches = (old.patches or [ ]) ++ [
            # Serve on a UNIX domain socket when --host ends in .sock,
            # mirroring llama-server's convention (see sandbox.sh --host).
            ./patches/mlx-vlm-unix-socket.patch
            # mlx-lm 0.32 expects a tokenizer instead of a template string.
            # Keep template detection in mlx-vlm to support both APIs.
            # https://github.com/Blaizzy/mlx-vlm/commit/c0a59acf8f16504f8209c6754714dcaabe06b6a1
            ./patches/mlx-vlm-tool-parser.patch
            # mlx-lm 0.32 includes metadata and unused capacity in cache.state.
            ./patches/mlx-vlm-cache-state.patch
            # mlx 0.32.2 (nanobind 2.15) no longer converts a 0-d mx.array
            # to a Python int. mlx-vlm 0.4.4 passes grid_thw cells to
            # mx.repeat / mx.tile that way, so the Qwen-VL family (and
            # dots_ocr, glm4v, paddleocr, lfm2, aya) fails at load.
            # Backport of upstream #1982, first released in v0.6.16.
            ./patches/mlx-vlm-array-as-int.patch
          ];
          postCheck = ''
            ${old.postCheck or ""}
            python ${./tests/mlx-vlm-tool-parser.py} \
              "$out/${mlxPython.sitePackages}/mlx_vlm/tool_parsers/__init__.py"
          '';
          # mlx 0.32 rejects the zero-size AvgPool2d kernel this test's
          # Gemma3 config computes; mlx-vlm 0.4.4 predates that mlx.
          # One known-incompatible test — the rest of the suite still runs.
          disabledTests = (old.disabledTests or [ ]) ++ [
            "test_gemma3_input_embeddings"
          ];
          # nixpkgs marks 0.4.4 broken against mlx 0.32; the compatibility
          # backport and test exclusion above address that in this build.
          meta = (old.meta or { }) // {
            broken = false;
          };
        })
      );

      # Self-contained launcher exposed as `sandboxed-ai` on PATH. Bundles
      # sandbox.sh together with the seatbelt profiles (*.sb) and the runtime it
      # shells out to, so it needs nothing from the working tree. Profiles are
      # read from next to the script in the store; writable state (models,
      # caches, per-tool homes) lives under $XDG_STATE_HOME/sandboxed-ai.
      # Named `sandboxed-ai`, not `sandbox`, to avoid colliding with shells that
      # already define a `sandbox` abbreviation/function.
      mkSandboxedAi =
        engines:
        pkgs.stdenv.mkDerivation {
          pname = "sandboxed-ai";
          version = "0.2.0";

          src = pkgs.lib.fileset.toSource {
            root = ./.;
            # sandbox.sh plus every seatbelt profile — one filter, so a new
            # profile snippet is picked up here and by installPhase's glob
            # without touching this file.
            fileset = pkgs.lib.fileset.unions [
              ./sandbox.sh
              ./hf.sh
              ./logging.sh
              (pkgs.lib.fileset.fileFilter (f: f.hasExt "sb") ./profiles)
            ];
          };

          nativeBuildInputs = [ pkgs.makeWrapper ];
          dontConfigure = true;
          dontBuild = true;

          installPhase = ''
            runHook preInstall
            libexec=$out/libexec/sandboxed-ai
            install -Dm755 sandbox.sh $libexec/sandbox.sh
            install -Dm444 hf.sh $libexec/hf.sh
            install -Dm444 logging.sh $libexec/logging.sh
            install -Dm444 -t $libexec/profiles profiles/*.sb
            makeWrapper $libexec/sandbox.sh $out/bin/sandboxed-ai \
              --set SANDBOXED_AI_PROG sandboxed-ai \
              --prefix PATH : ${
                pkgs.lib.makeBinPath (
                  [
                    pkgs.bash
                    pkgs.coreutils
                    pkgs.curl
                    pkgs.findutils
                    pkgs.gnugrep
                    pkgs.gnused
                  ]
                  ++ engines
                )
              }
            runHook postInstall
          '';

          meta.mainProgram = "sandboxed-ai";
        };

      sandboxed-ai = mkSandboxedAi [
        llama-cpp
        mlx-lm
        mlx-vlm
        splash
      ];

      mkDevShell = engines: pkgs.mkShell { packages = [ (mkSandboxedAi engines) ]; };
    in
    {
      updatePins = dotfiles.lib.updatePins.mkLegs { inherit (nixpkgs) lib; } {
        linux = [ ];
        darwin = dotfiles.lib.updatePins.discover { inherit (nixpkgs) lib; } {
          inherit self;
          packages = self.packages.${system};
          inherit (pkgs.stdenv) hostPlatform;
        };
        runners.darwin = "macos-15";
      };

      packages.${system} = {
        inherit (dotfiles.packages.${system}) update-pins;
        inherit
          llama-cpp
          mlx-lm
          mlx-vlm
          splash
          sandboxed-ai
          ;
        default = sandboxed-ai;
      };

      # Each shell includes the launcher with its selected engines.
      # The e2e shell includes all engines and the test tools.
      devShells.${system} = {
        default = mkDevShell [ llama-cpp ];
        splash = mkDevShell [ splash ];
        mlx-lm = mkDevShell [ mlx-lm ];
        mlx-vlm = mkDevShell [
          mlx-lm
          mlx-vlm
        ];
        e2e = pkgs.mkShell {
          packages = [
            sandboxed-ai
            pkgs.python3
            # tests/e2e.sh runs the working-tree sandbox.sh, not the
            # wrapper, so the fetch sandbox takes curl from this PATH.
            # Pin the same curl the wrapper uses, not the system one.
            pkgs.curl
          ];
        };
      };
    };
}
