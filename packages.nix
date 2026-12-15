{
  lib,
  patches,
  pkgs,
  swaglib,
  inputs,
  ...
}:
let
  inherit (lib)
    concatStringsSep
    makeLibraryPath
    ;

  inherit (swaglib)
    safeOverride
    ;

  hostSystem = pkgs.stdenv.hostPlatform.system;

  symlinkWrap =
    {
      package,
      execName,
      args,
    }:
    pkgs.symlinkJoin {
      name = "${package.name}-thru-overlay";
      paths = [ package ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/${execName} ${concatStringsSep " " args};
      '';
      passthru.meta.mainProgram = execName;
    };

  helix =
    let
      package =
        let
          nixpkgs-fix-helix-grammars = pkgs.fetchgit {
            url = "https://github.com/aciceri/nixpkgs";
            rev = "5f8720ba2e735b23dffd2b423b0372f96741714c";
            hash = "sha256-mEzPdEW6sw5qge1GjHHxB/gEQhKI0G0ORL2LnyScZ2Y=";
          };
        in
        pkgs.callPackage "${nixpkgs-fix-helix-grammars}/pkgs/by-name/he/helix/package.nix" { };

      configFile = pkgs.stdenvNoCC.mkDerivation {
        name = "helix-config.toml";
        src = ./configs/helix/config.toml;
        phases = [ "installPhase" ];

        # Make sure config is pointing to theme in store.
        installPhase = ''
          cp $src $out
          substituteInPlace $out --replace "cool-theme" "${./configs/helix/themes}/cool-theme"
        '';
      };
    in
    symlinkWrap {
      package = package.override (old: {
        helix-unwrapped = pkgs.helix-unwrapped.overrideAttrs (safeOverride {
          patches = [ patches.helix-upppercase-commands ];
        });
      });
      execName = "hx";
      args = [
        "--add-flags \"--config ${configFile}\""
      ];
    };

  zellij = symlinkWrap {
    package = pkgs.zellij;
    execName = "zellij";
    args = [
      "--add-flags \"-c ${./configs/zellij/config.kdl}\""
    ];
  };
in
{
  inherit helix zellij;

  install = pkgs.callPackage (import ./packages/install.nix) { };

  locd = pkgs.callPackage (import ./packages/locd.nix) { };

  irc = pkgs.makeDesktopItem {
    name = "IRC";
    desktopName = "IRC";
    exec = pkgs.writeShellScript "irc-gui" ''
      exec ${lib.getExe pkgs.yad} \
        --html \
        --browser \
        --uri="https://irc.spirre.vip" \
        --uri-handler="xdg-open %s" \
        --no-buttons \
        --no-escape \
        --title="IRC" \
        --class="IRC" \
        --name="IRC" \
        --width=1200 \
        --height=800
      '';
    icon = "user-available-symbolic";
    categories = [ "Network" "IRCClient" ];
  };

  ide = pkgs.writeShellApplication {
    name = "ide";
    runtimeInputs = [
      helix
      pkgs.lazygit
      pkgs.git
      pkgs.gh
    ];
    text = ''
      exec ${zellij}/bin/zellij "$@"
    '';
  };

  # Music production things.
  bitwig-studio = symlinkWrap {
    package = pkgs.bitwig-studio5;
    execName = "bitwig-studio";
    args = [
      "--set LD_LIBRARY_PATH \"${
        makeLibraryPath (
          with pkgs;
          [
            alsa-lib
            alsa-utils
            bitwig-studio
            curlWithGnuTls
            fontconfig
            freetype
            libGL
            libICE
            libsecret.out
            libSM
            libsndfile
            libudev0-shim
            libX11
            libXcursor
            libXext
            libXi
            libXrandr
            pkg-config
            udev
            vulkan-loader
            wayland
            wayland-protocols
            # wineWowPackages.yabridge
            xwayland
            zlib
          ]
        )
      }\""
    ];
  };

  # https://github.com/shibco/ableton-linux/blob/1b1f596d17bb86675117f2ec315acd21b143e88c/FLAKE.md
  ableton-live = pkgs.symlinkJoin {
    name = "ableton-live";
    paths = [
      inputs.ableton-linux.packages.${hostSystem}.default
      (pkgs.writeShellScriptBin "ableton-wine" ''
        exec "${inputs.ableton-linux.apps.${hostSystem}.wine.program}" "$@"
      '')
    ];
  };

  # Gaming stuff.
  discord = (
    pkgs.discord.overrideAttrs (
      safeOverride (
        let
          flags = concatStringsSep " " [
            "--ignore-gpu-blocklist"
            "--enable-features=VaapiVideoDecoder,VaapiOnNvidiaGPUs"
            "--enable-gpu-rasterization"
            "--ozone-platform-hint=auto"
          ];
        in
        {
          nativeBuildInputs = [ pkgs.makeWrapper ];
          postInstall = ''
            wrapProgram $out/bin/discord --add-flags "${flags}"
            wrapProgram $out/bin/Discord --add-flags "${flags}"
          '';
        }
      )
    )
  );

  alacritty = symlinkWrap {
    package = pkgs.alacritty;
    execName = "alacritty";
    args = [
      "--add-flags \"--config-file ${./configs/alacritty/alacritty.toml}\""
    ];
  };
}
