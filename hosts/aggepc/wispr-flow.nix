# Wispr Flow (https://wisprflow.ai) voice dictation, via the unofficial Linux
# port at https://github.com/wispr-flow-linux/wispr-flow-linux.
#
# Built from the port's release AppImage rather than its own Nix flake: the
# flake needs the Windows installer handed in through an impure env var, and
# it leaves the bundled sqlite native modules as Windows binaries, so the
# app's database features don't work. The AppImage carries them rebuilt for
# Linux.
#
# Text goes into the focused app through a /dev/uinput virtual keyboard, and
# push-to-talk reads /dev/input/event*. The package ships the port's udev rule
# granting both to the active session (wired up with services.udev.packages).
#
# On GNOME the app installs a Shell extension (wispr-flow-window-bridge) into
# ~/.local/share/gnome-shell/extensions on every start; a changed copy loads
# after the next log out and back in. The extension pins the status pill to
# the bottom of a monitor; it's patched here to always pick the primary one
# (wispr-flow-pill-on-primary.mjs, tested by wispr-flow-test.mjs through
# passthru.tests). `wispr-flow --doctor` checks the whole setup.
{
  appimageTools,
  fetchurl,
  lib,
  nodejs,
  runCommand,
  runtimeShell,
  wl-clipboard,
  xclip,
  xsel,
}:
let
  pname = "wispr-flow";
  # Wispr Flow version, then the port's release.
  version = "1.6.1337-1.0.5";
  tag = "v1.0.5+wispr1.6.1337";

  src = fetchurl {
    url = "https://github.com/wispr-flow-linux/wispr-flow-linux/releases/download/${
      lib.escapeURL tag
    }/wispr-flow-${version}-x86_64.AppImage";
    hash = "sha256-FJtxBgDtKdZSboiwm15tGBU5wXhBxykHp7qYJ1P9YyY=";
  };

  helper = "usr/lib/wispr-flow/resources/Release/wispr-flow-linux-helper";

  # A full copy, not symlinks: AppRun and Electron find their files from
  # their own resolved paths, so a symlink would lead back to the unpatched
  # helper.
  contents =
    runCommand "${pname}-${version}-patched" { nativeBuildInputs = [ nodejs ]; }
      ''
        cp -a ${appimageTools.extract { inherit pname version src; }} $out
        chmod u+w $out/${helper}
        node ${./wispr-flow-pill-on-primary.mjs} $out/${helper}
        chmod u-w $out/${helper}
      '';
in
appimageTools.wrapAppImage {
  inherit pname version contents;

  # Clipboard paste and selection reads shell out to these.
  extraPkgs = _: [
    wl-clipboard
    xclip
    xsel
  ];

  # Fail the build, rather than install something half-working, if a new
  # release moves the files this relies on.
  extraInstallCommands = ''
    for f in ai.wisprflow.WisprFlow.desktop ai.wisprflow.WisprFlow.png \
      usr/lib/wispr-flow/resources/Release/wispr-flow-linux-helper; do
      [[ -e ${contents}/$f ]] || { echo "wispr-flow: $f missing from AppImage" >&2; exit 1; }
    done

    install -Dm644 ${contents}/ai.wisprflow.WisprFlow.desktop \
      $out/share/applications/wispr-flow.desktop
    substituteInPlace $out/share/applications/wispr-flow.desktop \
      --replace-fail 'Exec=AppRun' 'Exec=wispr-flow'
    install -Dm644 ${contents}/ai.wisprflow.WisprFlow.png \
      $out/share/icons/hicolor/256x256/apps/ai.wisprflow.WisprFlow.png

    # Same rule the port's .deb/.rpm install (and its own Nix package emits).
    # TAG+="uaccess" gives the logged-in user access; numbered below 73 so
    # logind's seat rules see the tag.
    install -Dm644 /dev/stdin $out/lib/udev/rules.d/70-wispr-flow-uinput.rules <<'EOF'
    KERNEL=="uinput", SUBSYSTEM=="misc", OPTIONS+="static_node=uinput", TAG+="uaccess", GROUP="input", MODE="0660"
    SUBSYSTEM=="input", KERNEL=="event*", TAG+="uaccess", GROUP="input", MODE="0660"
    EOF

    # The doctor flags chrome-sandbox as not setuid-root unless APPIMAGE is
    # set. Like the real AppImage, this runs Electron with --no-sandbox (the
    # store can't hold setuid files), so tell the doctor it's an AppImage.
    # Only for --doctor: the app itself must not see APPIMAGE, or Electron's
    # AppImage updater may try to replace the read-only store file.
    mkdir -p $out/libexec
    mv $out/bin/wispr-flow $out/libexec/wispr-flow
    cat > $out/bin/wispr-flow <<EOF
    #!${runtimeShell}
    if [[ \''${1:-} == --doctor ]]; then export APPIMAGE=${src}; fi
    exec $out/libexec/wispr-flow "\$@"
    EOF
    chmod +x $out/bin/wispr-flow
  '';

  # Run from system.checks in configuration.nix.
  passthru.tests.pill-on-primary =
    runCommand "${pname}-test" { nativeBuildInputs = [ nodejs ]; }
      ''
        node ${./wispr-flow-test.mjs} ${contents}/${helper}
        touch $out
      '';

  meta = {
    description = "Wispr Flow voice dictation (unofficial Linux port)";
    homepage = "https://github.com/wispr-flow-linux/wispr-flow-linux";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "wispr-flow";
  };
}
