{
  description = "Misari wallpaperd: session wallpaper daemon";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # The UI moved to gpui-pre in 0.3.0, which needs Rust >= 1.100
    # (std::mem::DropGuard). nixpkgs-unstable still ships 1.99.1.
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Misari 仓库本身不含 flake.nix，这里只取源码树。
    misari = {
      url = "github:mengdehong/Misari";
      flake = false;
    };
    # 本地开发（在 wallpaperd/ 目录）：
    #   nix build .#wallpaperd --override-input misari path:../../Misari
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
      misari,
    }:
    let
      inherit (nixpkgs) lib;

      systems = [ "x86_64-linux" ];
      forAllSystems = lib.genAttrs systems;
      nixpkgsFor = forAllSystems (
        system: import nixpkgs { inherit system; overlays = [ (import rust-overlay) ]; }
      );

      wallpaperd-package =
        {
          lib,
          stdenv,
          rustPlatform,
          fetchCrate,
          pkg-config,
          cmake,
          ninja,
          perl,
          python3,
          makeWrapper,
          dbus,
          wayland,
          libxkbcommon,
          libGL,
          mesa,
          vulkan-loader,
          libpulseaudio,
          mpv,
          shaderc,
          libva,
          fontconfig,
          gst_all_1,
          cef ? null,
          withUi ? true,
          withWeb ? false,
        }:

        let
          version = (lib.importTOML "${misari}/tools/wallpaperd/Cargo.toml").package.version;
          steamworksSys = fetchCrate {
            pname = "steamworks-sys";
            version = "0.13.0";
            hash = "sha256-JexMdH27miXhYVGci5jpv3i6xb4AQC58VLqMHhq3ikE=";
          };
          # EGL/GLES, libmpv, shaderc and the VA/DMA-BUF GStreamer stack are
          # opened with dlopen(), so they must stay on the runtime search path
          # rather than only in the link closure.
          gstPlugins = with gst_all_1; [
            gstreamer
            gst-plugins-base
            gst-plugins-good
            gst-plugins-bad
          ];
          runtimeLibs = [
            mpv
            libpulseaudio
            libGL
            mesa
            wayland
            libxkbcommon
            vulkan-loader
            shaderc.lib
            libva
            fontconfig
          ]
          ++ gstPlugins
          ++ [ stdenv.cc.cc.lib ];
          gstPluginPath = lib.makeSearchPath "lib/gstreamer-1.0" gstPlugins;
          runtimeLibraryPath =
            lib.makeLibraryPath runtimeLibs
            + lib.optionalString (withUi || withWeb) ":$out/lib/wallpaperd"
            + lib.optionalString withWeb ":$out/lib/wallpaperd/web";
        in
        assert withWeb -> cef != null;
        rustPlatform.buildRustPackage {
          pname = "wallpaperd";
          inherit version;

          # The Misari flake input is the source of truth; the GitHub tree is
          # already free of build artifacts.
          src = misari;

          cargoRoot = "tools/wallpaperd";
          buildAndTestSubdir = "tools/wallpaperd";
          cargoLock.lockFile = "${misari}/tools/wallpaperd/Cargo.lock";
          buildFeatures = lib.optional withUi "ui" ++ lib.optional withWeb "web";

          strictDeps = true;
          # Let cargo build the vendored crates instead of requiring matching
          # system copies (cargoUseSystemLibs forces AWS-LC from the system).
          dontCargoUseSystemLibs = true;
          # cmake and ninja are only used by Rust build scripts.
          dontUseCmakeConfigure = true;
          dontUseNinjaBuild = true;
          dontUseNinjaCheck = true;
          dontUseNinjaInstall = true;
          nativeBuildInputs = [
            pkg-config
            cmake
            ninja
            perl
            python3
            makeWrapper
            dbus
          ];
          buildInputs = [
            wayland
            libxkbcommon
            libGL
            mesa
            vulkan-loader
            libpulseaudio
            mpv
            shaderc.lib
            fontconfig
          ]
          ++ lib.optional withWeb cef;

          env = {
            # cargoSetupHook defaults to system AWS-LC, but this build uses
            # the vendored source to avoid an ABI/version pairing.
            AWS_LC_SYS_USE_SYSTEM = "0";
          }
          // lib.optionalAttrs withWeb {
            CEF_PATH = "${cef}";
          };

          preCheck = ''
            export XDG_RUNTIME_DIR="$(mktemp -d)"
            steamLibDir=$(find "''${CARGO_TARGET_DIR:-target}" -name libsteam_api.so -printf '%h\n' 2>/dev/null | head -n1)
            export LD_LIBRARY_PATH="${shaderc.lib}/lib''${steamLibDir:+:$steamLibDir}''${CARGO_TARGET_DIR:+:$CARGO_TARGET_DIR/release}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
            export GST_PLUGIN_SYSTEM_PATH_1_0="${gstPluginPath}"

            # dbus's /etc/dbus-1/session.conf is an empty stub in the Nix sandbox;
            # point dbus-run-session at the real session config it installs.
            mkdir -p dbus-shim
            printf '%s\n' '#!/bin/sh' \
              "exec ${dbus}/bin/dbus-run-session --config-file=${dbus}/share/dbus-1/session.conf \"\$@\"" \
              > dbus-shim/dbus-run-session
            chmod +x dbus-shim/dbus-run-session
            export PATH="$PWD/dbus-shim:$PATH"
          '';

          postInstall = ''
            install -Dm644 ${misari}/tools/wallpaperd/configs/wallpaperd.service \
              $out/lib/systemd/user/wallpaperd.service
            substituteInPlace $out/lib/systemd/user/wallpaperd.service \
              --replace-quiet 'ExecStart=%h/.local/bin/wallpaperd serve' \
              "ExecStart=$out/bin/wallpaperd serve"

            install -Dm644 ${misari}/niri/LICENSE $out/share/licenses/wallpaperd/LICENSE
            install -Dm644 ${misari}/tools/wallpaperd/README.md $out/share/doc/wallpaperd/README.md
          ''
          + lib.optionalString withUi ''
            install -Dm755 ${steamworksSys}/lib/steam/redistributable_bin/linux64/libsteam_api.so \
              $out/lib/wallpaperd/libsteam_api.so
            install -Dm644 ${misari}/packaging/misari-wallpaper.desktop \
              $out/share/applications/io.misari.wallpaper.desktop
            substituteInPlace $out/share/applications/io.misari.wallpaper.desktop \
              --replace-quiet 'Exec=wallpaperd ' "Exec=$out/bin/wallpaperd "
            install -Dm644 ${misari}/packaging/misari-wallpaper.svg \
              $out/share/icons/hicolor/scalable/apps/io.misari.wallpaper.svg
          ''
          + lib.optionalString withWeb ''
            # cargoInstallHook copies every .so and executable found beside the
            # build output; the CEF runtime is installed below lib/wallpaperd.
            rm -f $out/bin/chrome-sandbox
            find $out/lib -maxdepth 1 -type f -name '*.so*' -delete

            # cargo is invoked with an explicit target triple, so cef-dll-sys
            # copies the runtime below target/<triple>/release.
            cefBinary=$(find target -name libcef.so -print -quit)
            test -n "$cefBinary"
            cefDir=$(dirname "$cefBinary")
            install -d $out/lib/wallpaperd/web/locales
            for name in \
              libcef.so libvk_swiftshader.so libvulkan.so.1 \
              chrome_100_percent.pak chrome_200_percent.pak resources.pak \
              icudtl.dat v8_context_snapshot.bin vk_swiftshader_icd.json; do
              install -Dm644 "$cefDir/$name" $out/lib/wallpaperd/web/$name
            done
            install -Dm755 "$cefDir/chrome-sandbox" $out/lib/wallpaperd/web/chrome-sandbox
            install -Dm644 "$cefDir"/locales/*.pak $out/lib/wallpaperd/web/locales/
            install -Dm644 "$cefDir/LICENSE.txt" $out/share/licenses/wallpaperd/CEF-LICENSE.txt
            install -Dm644 "$cefDir/CREDITS.html" $out/share/licenses/wallpaperd/CREDITS.html
            install -Dm644 ${misari}/tools/wallpaperd/crates/wallpaper-ui/assets/lucide/LICENSE \
              $out/share/licenses/wallpaperd/LICENSE.lucide
          ''
          + ''
            # `wallpaperd ui` execs the sibling wallpaperd-ui binary, so both
            # need the dlopen search paths when launched directly.
            for binary in $out/bin/wallpaperd${lib.optionalString withUi " $out/bin/wallpaperd-ui"}; do
              wrapProgram "$binary" \
                --prefix LD_LIBRARY_PATH : ${runtimeLibraryPath} \
                --set GST_PLUGIN_SYSTEM_PATH_1_0 ${gstPluginPath}
            done
          '';

          meta = {
            description = "Session wallpaper daemon with image, video, shader and Wallpaper Engine backends";
            homepage = "https://github.com/mengdehong/Misari";
            license = lib.licenses.gpl3Plus;
            mainProgram = "wallpaperd";
            platforms = [ "x86_64-linux" ];
          };
        };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgsFor.${system};
          rustToolchain = pkgs.rust-bin.stable.latest.default;
          rustPlatform = pkgs.makeRustPlatform {
            cargo = rustToolchain;
            rustc = rustToolchain;
          };
          wallpaperd = pkgs.callPackage wallpaperd-package { inherit rustPlatform; };
          # The CEF runtime pinned by wallpaperd's Cargo.lock. CEF releases are
          # only fetched for Web wallpapers, so keep this out of the default build.
          cef-source =
            (pkgs.cef-binary.override {
              version = "154.0.33";
              gitRevision = "a03e714";
              chromiumVersion = "154.0.8037.94";
              srcHashes = {
                x86_64-linux = "sha256-zYnjZgVdRBKUL6JTNKn8mKW2n/Wwq/YgnJTi2eOABaI=";
              };
            }).overrideAttrs
              (old: {
                # The 154 minimal archive no longer ships ANGLE's libEGL and
                # libGLESv2, which the 151-based installPhase patches
                # unconditionally.
                installPhase =
                  lib.concatStringsSep "\n" (
                    lib.filter (line: !(lib.hasInfix "/libEGL.so" line) && !(lib.hasInfix "/libGLESv2.so" line)) (
                      lib.splitString "\n" old.installPhase
                    )
                  )
                  + "\n"
                  + ''
                    printf '%s\n' '{"name":"cef_binary_154.0.33+ga03e714+chromium-154.0.8037.94_linux64_minimal.tar.bz2","sha1":"9794ecf85ccd4dfcca42bfaac7a7666004f051e8","type":"minimal"}' \
                      > $out/archive.json
                  '';
              });
          # cef-dll-sys expects CEF_PATH/<cef-version>/cef_linux_x86_64 to be
          # the extracted archive root with Release/ and Resources/ merged, not
          # the nixpkgs distribution layout.
          cef = pkgs.runCommand "cef-binary-154.0.33-wallpaperd" { } ''
            mkdir -p $out/154.0.33/cef_linux_x86_64
            cp -a ${cef-source}/Release/. $out/154.0.33/cef_linux_x86_64/
            # cp -a preserves the distribution's read-only modes (including on
            # the destination directory), so reopen it before merging.
            chmod -R u+w $out
            cp -a ${cef-source}/Resources/. $out/154.0.33/cef_linux_x86_64/
            chmod -R u+w $out
            cp -a ${cef-source}/CMakeLists.txt ${cef-source}/cmake \
              ${cef-source}/include ${cef-source}/libcef_dll \
              $out/154.0.33/cef_linux_x86_64/
            # cef-dll-sys copies this directory beside the binary; we-web then
            # rewrites LICENSE.txt, which fails on the store's read-only copy.
            cp ${cef-source}/CREDITS.html ${cef-source}/archive.json \
              $out/154.0.33/cef_linux_x86_64/
          '';
        in
        {
          inherit wallpaperd;
          default = wallpaperd;
          wallpaperd-web = pkgs.callPackage wallpaperd-package {
            inherit rustPlatform;
            withWeb = true;
            cef = cef;
          };
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgsFor.${system};
          devGstPlugins = with pkgs.gst_all_1; [
            gstreamer
            gst-plugins-base
            gst-plugins-good
            gst-plugins-bad
          ];
          rustToolchain = pkgs.rust-bin.stable.latest.default;
        in
        {
          default = pkgs.mkShell {
            packages = [
              rustToolchain
              pkgs.just
              pkgs.pkg-config
              pkgs.cmake
              pkgs.ninja
              pkgs.perl
              pkgs.python3
              pkgs.dbus
              pkgs.rust-analyzer
            ];
            buildInputs = [
              pkgs.wayland
              pkgs.libxkbcommon
              pkgs.libGL
              pkgs.mesa
              pkgs.vulkan-loader
              pkgs.libpulseaudio
              pkgs.mpv
              pkgs.shaderc.lib
              pkgs.libva
              pkgs.fontconfig
            ]
            ++ devGstPlugins;
            # Mirror the wrapped package: the VA/DMA-BUF and shaderc paths are
            # dlopen()ed, so they need runtime search paths here as well.
            env = {
              LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath (
                [
                  pkgs.mpv
                  pkgs.libpulseaudio
                  pkgs.libGL
                  pkgs.mesa
                  pkgs.wayland
                  pkgs.libxkbcommon
                  pkgs.vulkan-loader
                  pkgs.shaderc.lib
                  pkgs.libva
                  pkgs.fontconfig
                ]
                ++ devGstPlugins
              );
              GST_PLUGIN_SYSTEM_PATH_1_0 = pkgs.lib.makeSearchPath "lib/gstreamer-1.0" devGstPlugins;
            };
          };
        }
      );

      formatter = forAllSystems (system: nixpkgsFor.${system}.nixfmt);

      checks = forAllSystems (system: {
        inherit (self.packages.${system}) wallpaperd;
      });

      overlays.default = final: _: {
        wallpaperd = final.callPackage wallpaperd-package { };
      };
    };
}
