# Lantern Engine (https://github.com/Awakenchan/LanternEngine): a launcher and
# engine that runs your own Bloodborne dump (CUSA03173, update 1.09) natively,
# translating its graphics to Vulkan. No game files are included.
#
# The release is a prebuilt tarball that expects a normal FHS distro, and it
# writes into its own folder (settings, saves, logs, generated files under
# engine/out) and updates itself in place. So it can't live in the Nix store:
# on first run the wrapper copies the pinned release into
# ~/.local/share/lantern-engine and runs it from there inside an FHS env.
# After that the launcher's own updater keeps it current; bumping `version`
# below only matters for a fresh install (delete the folder to reseed).
{
  buildFHSEnv,
  fetchurl,
  writeShellScript,
}:
let
  version = "0.9.43";

  src = fetchurl {
    url = "https://github.com/Awakenchan/LanternEngine/releases/download/v${version}/LanternEngine-v${version}-linux-x64.tar.gz";
    sha256 = "00ykprxl6bq0vx814wbx4vwjr4vfc21hw1n0zakcfj9hhfibd7rx";
  };

  start = writeShellScript "lantern-engine-start" ''
    set -euo pipefail
    dir="''${LANTERN_ENGINE_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/lantern-engine}"
    if [[ ! -x $dir/Lantern\ Engine ]]; then
      echo "Installing Lantern Engine ${version} into $dir"
      mkdir -p "$dir"
      tar xzf ${src} -C "$dir" --strip-components=1
      chmod -R u+w "$dir"
    fi
    cd "$dir"
    # `lantern-engine` opens the launcher; `lantern-engine play [game dir]`
    # starts the game directly (the release's lantern.sh).
    if [[ ''${1:-} == play ]]; then
      shift
      exec ./lantern.sh "$@"
    fi
    exec ./Lantern\ Engine "$@"
  '';
in
buildFHSEnv {
  pname = "lantern-engine";
  inherit version;

  targetPkgs =
    pkgs: with pkgs; [
      # Engine (bb-probe, libbbgpu.so; SDL3 is bundled) and its start scripts.
      bash
      coreutils
      gnutar
      gzip
      python3
      vulkan-loader
      libGL
      openssl
      zlib
      libopus
      xxHash
      stdenv.cc.cc.lib # libstdc++, libgcc_s, libatomic

      # The bundled SDL3 dlopens these for windowing, input and sound.
      wayland
      libxkbcommon
      libdecor
      libX11
      libXext
      libXcursor
      libXi
      libXrandr
      libXfixes
      libXScrnSaver
      libXrender
      alsa-lib
      libpulseaudio
      pipewire
      udev
      dbus

      # Launcher (.NET / Avalonia with SkiaSharp).
      fontconfig
      freetype
      icu
      krb5
      libICE
      libSM
      gtk3
    ];

  runScript = start;

  extraInstallCommands = ''
    mkdir -p $out/share/applications
    cat > $out/share/applications/lantern-engine.desktop <<EOF
    [Desktop Entry]
    Type=Application
    Name=Lantern Engine
    Comment=Bloodborne launcher (bring your own game dump)
    Exec=lantern-engine
    Icon=applications-games
    Categories=Game;
    EOF
  '';

  meta.mainProgram = "lantern-engine";
}
