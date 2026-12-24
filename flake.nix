{
  description = "handz (hz) — zero-dependency coding-agent harness written in pure Zig";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      zigVersion = "0.17.1";
      zigTargets = {
        x86_64-linux = {
          arch = "x86_64-linux";
          sha256 = "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a";
        };
        aarch64-linux = {
          arch = "aarch64-linux";
          sha256 = "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795";
        };
        aarch64-darwin = {
          arch = "aarch64-macos";
          sha256 = "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d";
        };
        x86_64-darwin = {
          arch = "x86_64-macos";
          sha256 = "9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7";
        };
      };

      zonLines = nixpkgs.lib.splitString "\n" (builtins.readFile ./build.zig.zon);
      versionMatches = builtins.filter (m: m != null) (
        map (line: builtins.match "[[:space:]]*\\.version[[:space:]]*=[[:space:]]*\"([^\"]+)\".*" line) zonLines
      );
      version =
        if versionMatches != [ ] then
          builtins.head (builtins.head versionMatches)
        else
          throw "handz flake.nix: could not parse .version from build.zig.zon";

      zigFor =
        pkgs: system:
        if (pkgs.zig.version or null) == zigVersion then
          pkgs.zig
        else if (pkgs.zig_0_17.version or null) == zigVersion then
          pkgs.zig_0_17
        else
          let
            spec = zigTargets.${system};
          in
          pkgs.stdenvNoCC.mkDerivation {
            pname = "zig";
            version = zigVersion;
            src = pkgs.fetchurl {
              url = "https://ziglang.org/download/${zigVersion}/zig-${spec.arch}-${zigVersion}.tar.xz";
              inherit (spec) sha256;
            };
            dontConfigure = true;
            dontBuild = true;
            dontFixup = true;
            installPhase = ''
              mkdir -p "$out/bin" "$out/lib/zig"
              cp -r . "$out/lib/zig/"
              ln -s "../lib/zig/zig" "$out/bin/zig"
            '';
          };

      mkHandz =
        {
          lib,
          stdenv,
          stdenvNoCC,
          autoPatchelfHook,
          zig,
          optimize ? "ReleaseFast",
          cpu ? "baseline",
          surfaces ? "all",
          providers ? "all",
          oauth ? "all",
          noTls ? false,
          noNet ? false,
          linkLibc ? false,
          strip ? true,
        }:
        let
          baseStdenv = if linkLibc then stdenv else stdenvNoCC;
          isLinuxLibc = linkLibc && stdenv.hostPlatform.isLinux;
          zigFlags = [
            "-Doptimize=${optimize}"
            "-Dcpu=${cpu}"
            "-Dsurfaces=${surfaces}"
            "-Dproviders=${providers}"
            "-Doauth=${oauth}"
            "-Dstrip=${lib.boolToString strip}"
          ]
          ++ lib.optional isLinuxLibc "-Dtarget=${stdenv.hostPlatform.parsed.cpu.name}-linux-gnu.2.28"
          ++ lib.optional noTls "-Dno-tls=true"
          ++ lib.optional noNet "-Dno-net=true"
          ++ lib.optional linkLibc "-Dlink-libc=true";
        in
        baseStdenv.mkDerivation {
          pname = "handz";
          inherit version;

          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./build.zig
              ./build.zig.zon
              ./src
              ./include
              ./LICENSE
            ];
          };

          nativeBuildInputs = [
            zig
          ]
          ++ lib.optionals isLinuxLibc [ autoPatchelfHook ];

          buildInputs = lib.optionals isLinuxLibc [ stdenv.cc.libc ];

          dontConfigure = true;
          # Zig handles stripping and ad-hoc Mach-O code signing via `-Dstrip`.
          dontStrip = true;

          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
            export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
            zig build ${lib.escapeShellArgs zigFlags}
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            mkdir -p "$out/bin"
            cp zig-out/bin/hz "$out/bin/hz"
            runHook postInstall
          '';

          doInstallCheck = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
          installCheckPhase = ''
            runHook preInstallCheck
            "$out/bin/hz" --version | grep -Fx "hz ${version}"
            "$out/bin/hz" help >/dev/null
            runHook postInstallCheck
          '';

          meta = {
            description = "Zero-dependency coding-agent harness written in pure Zig";
            homepage = "https://github.com/N0xMare/handz";
            license = lib.licenses.mit;
            mainProgram = "hz";
            platforms = supportedSystems;
          };
        };
    in
    {
      overlays.default = final: _prev: {
        handz = final.callPackage mkHandz {
          zig = zigFor final.buildPackages final.stdenv.buildPlatform.system;
        };
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          zig = zigFor pkgs system;
          handz = pkgs.callPackage mkHandz { inherit zig; };
        in
        {
          default = handz;
          inherit handz;
        }
      );

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/hz";
          meta = {
            description = "Run the handz (hz) coding-agent harness";
          };
        };
      });

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          zig = zigFor pkgs system;
          handz = self.packages.${system}.default;
        in
        {
          build = handz;
          slim-profile = handz.override {
            optimize = "ReleaseSmall";
            surfaces = "cli";
            providers = "anthropic";
            oauth = "none";
          };
          fmt-and-lint = pkgs.stdenvNoCC.mkDerivation {
            name = "handz-fmt-and-lint";
            src = self;
            nativeBuildInputs = [ zig ];
            dontConfigure = true;
            dontFixup = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
              zig build fmt-check
              zig build lint
            '';
            installPhase = ''
              touch "$out"
            '';
          };
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          zig = zigFor pkgs system;
        in
        {
          default = pkgs.mkShell {
            packages = [
              zig
              pkgs.python3
              pkgs.nodejs_22
              pkgs.shellcheck
            ]
            ++ pkgs.lib.optionals (
              pkgs ? wasmtime
              && pkgs.lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.wasmtime
              && !(pkgs.wasmtime.meta.broken or false)
            ) [ pkgs.wasmtime ];
          };
        }
      );
    };
}
