# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{ config, lib, pkgs, options, ... }:
let
  inherit (builtins)
    match
    tryEval
    attrValues
    ;
  # Where the replay buffer saves clips. `%h` is systemd's home-directory
  # specifier, expanded by the user service at runtime.
  gsrReplayDir = "%h/Videos/Replays";
  # Save hook for the replay buffer. Two jobs:
  #  1. GSR can't name audio tracks itself, so after each save we remux the
  #     clip (stream copy, no re-encode) and tag the three tracks. MP4 can't
  #     store per-track titles, so recordings use MKV.
  #  2. Sort the clip into a per-game subfolder (Replays/<game>/...) named after
  #     the focused window, like upstream's record-save-application-name.sh.
  #     That script uses xdotool, which is X11-only; on GNOME Wayland we ask the
  #     "Focused Window D-Bus" shell extension instead (installed below, must be
  #     enabled once with `gnome-extensions enable focused-window-dbus@flexagoon.com`).
  #     If the extension isn't available the clip goes to Replays/Unsorted/.
  gsrSaveScript = pkgs.writeShellScript "gsr-save-hook" ''
    # GSR runs this with: $1 = saved file path, $2 = type (replay/regular/screenshot).
    file="$1"
    type="$2"
    case "$type" in screenshot) exit 0 ;; esac
    dir="$(dirname "$file")"
    tmp="$dir/.gsr-retitle.mkv"
    ${pkgs.ffmpeg-headless}/bin/ffmpeg -y -nostdin -v error -i "$file" \
      -map 0 -c copy -f matroska \
      -metadata:s:a:0 title="Mixed" \
      -metadata:s:a:1 title="Desktop" \
      -metadata:s:a:2 title="Microphone" \
      -disposition:a:0 default \
      -disposition:a:1 0 \
      -disposition:a:2 0 \
      "$tmp" && mv -f "$tmp" "$file"

    # Focused window title (falling back to its WM class), with path separators
    # replaced so it is safe as a single directory name.
    game="$(${pkgs.glib}/bin/gdbus call --session --dest org.gnome.Shell \
        --object-path /org/gnome/shell/extensions/FocusedWindow \
        --method org.gnome.shell.extensions.FocusedWindow.Get 2>/dev/null \
      | ${pkgs.python3}/bin/python3 -c '
    import ast, json, sys
    win = json.loads(ast.literal_eval(sys.stdin.read().strip())[0])
    name = (win.get("title") or win.get("wm_class") or "").strip()
    print(name.replace("/", "_").replace("\\", "_"))
    ' 2>/dev/null)"
    [ -n "$game" ] || game="Unsorted"
    mkdir -p "$dir/$game" && mv -f "$file" "$dir/$game/"
  '';

  # Snipping-Tool-style "screenshot, then draw on it". GNOME's own screenshot UI
  # (Print) already copies the capture to the clipboard; this opens that image
  # in Satty for annotation, and Ctrl+C / Enter puts the annotated version back
  # on the clipboard and closes Satty. Bound to Super+Print below. Satty can't
  # capture the screen itself on GNOME (no wlr-screencopy), hence the clipboard.
  annotateScreenshot = pkgs.writeShellScript "annotate-screenshot" ''
    if ! ${pkgs.wl-clipboard}/bin/wl-paste -l | grep -qx image/png; then
      ${pkgs.libnotify}/bin/notify-send -i accessories-screenshot \
        "Nothing to annotate" "Take a screenshot with Print Screen first."
      exit 0
    fi
    ${pkgs.wl-clipboard}/bin/wl-paste -t image/png \
      | ${pkgs.satty}/bin/satty --filename - \
          --copy-command ${pkgs.wl-clipboard}/bin/wl-copy \
          --early-exit copy \
          --actions-on-enter save-to-clipboard,exit \
          --initial-tool brush
  '';

  # The replay buffer records the mic from the "gsr_mic_boost" virtual source
  # (a gain-boosted filter-chain fed by Easy Effects' processed "easyeffects_source"
  # — created by the gsr-mic-boost.service filter-chain process below). That
  # service starts only after easyeffects has registered easyeffects_source, so
  # the boost links its upstream cleanly. gsr-replay is ordered after it, but the
  # service being "started" only means the process forked — the PipeWire node can
  # take a moment more to enumerate — so also poll (up to ~30s) until gsr can see
  # the boost source before launching the recorder.
  #
  # On timeout we exit NON-ZERO so the unit's `Restart=on-failure` retries the
  # whole service rather than launching gpu-screen-recorder against a missing
  # `gsr_mic_boost` (which makes gsr exit immediately and crash-loop, leaving no
  # replay buffer for Alt+F10 to save).
  gsrWaitForMic = pkgs.writeShellScript "gsr-wait-for-mic-boost" ''
    for _ in $(seq 1 60); do
      if ${pkgs.gpu-screen-recorder}/bin/gpu-screen-recorder --list-audio-devices \
           | ${pkgs.gnugrep}/bin/grep -q '^gsr_mic_boost|'; then
        exit 0
      fi
      sleep 0.5
    done
    echo "gsr-replay: gsr_mic_boost not found after timeout; failing so the unit retries" >&2
    exit 1
  '';

  # Recording-only mic boost, run as its OWN PipeWire client process (see
  # gsr-mic-boost.service). The screen recorder should capture the mic louder
  # than everyone else hears it WITHOUT changing the level other apps
  # (Discord/Firefox) get from "easyeffects_source". So tap the processed Easy
  # Effects source through a filter-chain that applies a fixed linear amplitude
  # gain (the `Mult` control — 1.0 = unity, higher = louder) and expose the
  # result as a separate virtual source "gsr_mic_boost" that ONLY gsr-replay
  # records. `node.passive` on the capture side keeps the filter idle until gsr
  # actually opens it, so it costs nothing when not recording.
  #
  # Why a dedicated `pipewire -c` process instead of loading this filter-chain as
  # a `context.module` in the main daemon (services.pipewire.extraConfig): the
  # in-daemon module is created at daemon start, BEFORE easyeffects registers
  # easyeffects_source, so with the target pinned it silently fails to appear and
  # the boosted mic is missing on every boot. The old workaround restarted the
  # whole pipewire/wireplumber stack at login to force a reload — but that ripped
  # the PipeWire connection out from under the already-running easyeffects, which
  # core-dumped and came back with its output chain mis-routed, so speaker output
  # was silent until you manually reselected the sink. Running the filter-chain
  # as a separate client started AFTER easyeffects removes both problems: nothing
  # restarts the daemon, and easyeffects_source already exists so the boost links
  # first try.
  gsrMicBoostConf = pkgs.writeText "gsr-mic-boost.conf" ''
    context.properties = { log.level = 0 }
    context.spa-libs = {
      audio.convert.* = audioconvert/libspa-audioconvert
      support.*       = support/libspa-support
    }
    context.modules = [
      { name = libpipewire-module-rt args = { } flags = [ ifexists nofail ] }
      { name = libpipewire-module-protocol-native }
      { name = libpipewire-module-client-node }
      { name = libpipewire-module-adapter }
      { name = libpipewire-module-filter-chain
        args = {
          node.description = "GSR Mic Boost"
          media.name       = "GSR Mic Boost"
          filter.graph = {
            nodes = [
              { type = builtin name = gain_FL label = linear control = { Mult = 2.0 Add = 0.0 } }
              { type = builtin name = gain_FR label = linear control = { Mult = 2.0 Add = 0.0 } }
            ]
            inputs  = [ "gain_FL:In" "gain_FR:In" ]
            outputs = [ "gain_FL:Out" "gain_FR:Out" ]
          }
          audio.position = [ FL FR ]
          capture.props = {
            node.name         = gsr_mic_boost.input
            # Run only while gsr is recording this node.
            node.passive      = true
            # Always pull from the Easy Effects processed mic, never follow the
            # default source (`node.dont-reconnect` makes the pin sticky). This
            # process starts after easyeffects, so the target already exists.
            target.object     = easyeffects_source
            node.dont-reconnect = true
            stream.dont-remix = true
          }
          playback.props = {
            node.name        = gsr_mic_boost
            node.description = "GSR Mic Boost"
            media.class      = Audio/Source
            audio.position   = [ FL FR ]
            # Keep it out of normal app/default selection — only gsr records it
            # (gsr targets it by node.name, which ignores priority). This MUST be
            # lower than every real capture source: EasyEffects' input follows the
            # highest-priority source, so if the boost ever outranks the real mic
            # while the Clarett is absent, EE links its input to gsr_mic_boost —
            # and since the boost taps easyeffects_source (EE's own output) that
            # closes a silent feedback loop with no hardware mic in it. Was 100,
            # which beat the demoted webcam (0) and caused exactly that loop; 0 so
            # it never wins (the webcam, bumped to 20 below, is the last resort).
            priority.session = 0
          }
        }
      }
    ]
  '';

  # Fix for: "Easy Effects Source stops working when I power the interface on
  # AFTER the PC is already running" (works fine when it's on before boot).
  #
  # EasyEffects picks its input device ONCE at startup and does not move it when a
  # higher-priority device appears later. If the Clarett is absent when EE starts
  # (powered on late, or a slow/again USB enumeration — observed enumerating ~38s
  # after EE on a normal boot), EE grabs the best source that exists at that
  # instant and stays there. With the boost priority bug above that was
  # gsr_mic_boost, which taps EE's own easyeffects_source → a silent feedback loop
  # (Clarett capture completely unlinked); after the priority fix it falls back to
  # the webcam. Either way the real mic never gets linked when the Clarett shows
  # up later.
  #
  # A fresh, ORDERED restart with the Clarett present relinks correctly every time
  # (verified live): easyeffects re-selects the Clarett (priority 3000), then
  # gsr-mic-boost re-pins to the now-present easyeffects_source (a plain
  # `systemctl restart easyeffects` is NOT enough — its bindsTo bounce of
  # gsr-mic-boost races easyeffects_source and can leave the boost on the raw
  # Clarett), then gsr-replay reattaches. This script performs that reconcile, but
  # only when needed: it no-ops when EE's input is already the Clarett (the normal
  # "interface on before boot" path). Invoked from two places — a udev rule on the
  # Clarett's USB add (hot-plug), and a once-at-login user service (boot) — see the
  # systemd units below.
  clarettAudioReconcile = pkgs.writeShellScript "clarett-audio-reconcile" ''
    set -u
    export PATH="${lib.makeBinPath [ pkgs.pipewire config.systemd.package pkgs.gnugrep pkgs.gawk pkgs.coreutils ]}"
    # gustav is the single normal user (uid 1000); its user PipeWire socket and
    # user systemd manager live under this runtime dir. `systemctl --user` and the
    # user graph need only XDG_RUNTIME_DIR, so this script works both as a user
    # service and as a root-started `User=gustav` system service (the udev half).
    export XDG_RUNTIME_DIR="/run/user/1000"
    CAP="alsa_input.usb-Focusrite_Clarett__8Pre_00011584-00.multichannel-input"

    log() { echo "clarett-reconcile: $*"; }

    # No graphical session yet (Clarett present at early-boot coldplug, or plugged
    # in at the login screen) → nothing to reconcile; the session's own startup or
    # a later USB event will handle it.
    if [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]; then
      log "no user PipeWire socket — not logged in; skipping"
      exit 0
    fi

    # True when EasyEffects' input chain head is fed by the Clarett capture.
    ee_on_clarett() {
      pw-link -l 2>/dev/null | awk -v cap="$CAP:capture_AUX0" '
        /^[^[:space:]]/ { inblk = (index($0, cap) == 1) }
        inblk && /\|-> ee_sie_[^:]*:input/ { found = 1 }
        END { exit found ? 0 : 1 }
      '
    }

    # 1. The USB add fires before PipeWire has created the capture node — wait for
    #    it to appear (up to ~30s).
    for _ in $(seq 1 60); do
      pw-link -o 2>/dev/null | grep -Fq "$CAP:capture_AUX0" && break
      sleep 0.5
    done
    if ! pw-link -o 2>/dev/null | grep -Fq "$CAP:capture_AUX0"; then
      log "Clarett capture node never appeared — giving up"
      exit 0
    fi

    # 2. Wait for EasyEffects to be up with its input chain, then let it settle so
    #    a mid-startup EE is not mistaken for a broken one.
    for _ in $(seq 1 60); do
      if systemctl --user is-active --quiet easyeffects.service \
         && pw-link -i 2>/dev/null | grep -q "ee_sie_.*:input_FL"; then
        break
      fi
      sleep 0.5
    done
    sleep 2

    # 3. Already correct → done (normal "interface on before boot" path).
    if ee_on_clarett; then
      log "EasyEffects input already on the Clarett — nothing to do"
      exit 0
    fi

    # 4. Wrong (loop / webcam fallback / unlinked) → known-good ordered restart.
    log "EasyEffects input is NOT on the Clarett — performing ordered restart"
    systemctl --user restart easyeffects.service
    for _ in $(seq 1 60); do
      pw-link -o 2>/dev/null | grep -Fq "easyeffects_source:capture_FL" && break
      sleep 0.5
    done
    # bindsTo already bounced gsr-mic-boost when EE restarted, but that bounce
    # races easyeffects_source; restart it again now that the source is up so it
    # re-pins to the processed mic rather than the raw Clarett.
    systemctl --user restart gsr-mic-boost.service
    for _ in $(seq 1 60); do
      pw-link -l 2>/dev/null | awk '
        /^easyeffects_source:capture_FL/ { inblk = 1; next }
        /^[^[:space:]]/ { inblk = 0 }
        inblk && /\|-> gsr_mic_boost\.input/ { found = 1 }
        END { exit found ? 0 : 1 }
      ' && break
      sleep 0.5
    done
    systemctl --user restart gsr-replay.service
    log "ordered restart complete"
  '';

  # nixpkgs' `rustdesk` (sciter) wrapper builds its GStreamer plugin path from
  # buildInputs and omits `pipewire` — so Wayland screen capture fails with
  # "Failed to create element from factory name" (missing `pipewiresrc`).
  # (`rustdesk-flutter` includes it, the legacy package doesn't.) Wrap the
  # already-built binary to add pipewire's gstreamer-1.0 dir to the plugin
  # path; the .desktop launcher uses `Exec=rustdesk` (PATH), so this also
  # applies when launched from the GNOME app grid.
  #
  # The same wrapper also forces the *client* GUI onto XWayland. RustDesk's
  # sciter UI is X11-only in two places that both break under a native Wayland
  # window, and both bite only the remote-session window, not the main one:
  #   - Keyboard: with `keyboard_mode = 'map'` (the default, per-peer in
  #     ~/.config/rustdesk/peers/*.toml) every keystroke is captured by
  #     rdev's grab loop, which is XOpenDisplay/XGrabKeyboard/XRecord. A
  #     Wayland surface never delivers keys to XWayland, so the grab logs look
  #     healthy (src/keyboard.rs "[grab] Run ... mode=map") while forwarding
  #     nothing — the remote desktop simply ignores typing.
  #   - Window move: ui/remote.html is `window-frame="extended"`, so sciter
  #     draws its own caption and repositions the window itself. Wayland does
  #     not let a client position its own window, so dragging that top bar is
  #     a no-op.
  # Running the client under XWayland fixes both. `--service`/`--server` are
  # excluded so the *host* side keeps its native Wayland + PipeWire capture
  # path untouched; rustdesk detects wayland from WAYLAND_DISPLAY and
  # XDG_SESSION_TYPE, never GDK_BACKEND, so this does not confuse that either.
  rustdesk-wayland = pkgs.symlinkJoin {
    name = "rustdesk-wayland-${pkgs.rustdesk.version}";
    paths = [ pkgs.rustdesk ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/rustdesk \
        --prefix GST_PLUGIN_SYSTEM_PATH_1_0 ':' "${pkgs.pipewire}/lib/gstreamer-1.0" \
        --run 'case " $* " in
                 *" --service "*|*" --server "*) ;;
                 *) export GDK_BACKEND=x11 ;;
               esac'
    '';
  };
  # Voice dictation; see wispr-flow.nix.
  wispr-flow = pkgs.callPackage ./wispr-flow.nix { };
in
{
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
      # Android container running WhatsApp for the gustav-whatsapp MCP.
      ./waydroid.nix
      # Older GC 11.0.3 GPU firmware; see the file for the WoW GPU-hang crashes.
      ./navi32-firmware-pin.nix
      ./clipboard-history.nix
    ];

  # Opt into upstream's swag linker. This replaces the old top-level
  # `./modules/linker.nix` import: the module now lives in modules/core, is
  # imported into every host by the flake, and is gated behind this option.
  swag.linker.enable = true;

  # direnv is enabled by modules/core/default-nixos.nix. Override it here
  # rather than editing that shared module, so upstream merges stay clean.
  programs.direnv.enable = lib.mkForce false;

  # modules/core/users.nix (ungated, so imported into every host) defines
  # upstream's personal `thedb` wheel account. It doesn't belong on this
  # machine; disable it here rather than editing the shared module.
  users.users.thedb.enable = lib.mkForce false;

  programs.bash = {
    # modules/core/default-nixos.nix defines the `ns`, `realwhich` and `godrv`
    # helpers in `promptInit`, which bash only sources for interactive prompts.
    # Re-source the same text from `shellInit` so they are available in
    # non-interactive shells (scripts, `bash -c`, systemd units) too. Reading
    # the option back keeps this in step with any upstream edits to promptInit.
    shellInit = config.programs.bash.promptInit;
  };

  # Use the systemd-boot EFI boot loader.
  boot.loader = {
    # Show the menu for 20 seconds, then auto-boot the default entry if
    # nothing was selected.
    timeout = 20;
    efi.canTouchEfiVariables = true;
    systemd-boot = {
      # To find out the 'efiDeviceHandle' value for 'windows', boot into this and
      # run 'map -c'. Run 'ls <device>:\EFI' per handle to look for the
      # 'Microsoft' directory. Use this handle for Windows.
      # edk2-uefi-shell.enable = true;
      enable = true;
      windows = {
        "Windows" = {
          title = "Windows 11";
          sortKey = "0";
          efiDeviceHandle = "HD1b";
        };
      };
    };
  };


  networking.hostId = "8425e349";

  networking.hostName = "aggepc"; # Define your hostname.

  # Configure network connections interactively with nmcli or nmtui.
  networking.networkmanager.enable = true;

  # Resolve .local hostnames (mDNS/Bonjour) — e.g. `ssh aggepi.local`.
  # avahi-daemon already ran (GNOME pulls it in) but glibc never consulted it;
  # nssmdns4 is what inserts mdns4_minimal into /etc/nsswitch.conf.
  services.avahi = {
    enable = true;
    nssmdns4 = true;
  };

  # Wake-on-LAN: let the Pi Zero (aggepi) power this machine up with a magic
  # packet sent to d8:5e:d3:5b:fc:5b. This renders
  # /etc/systemd/network/40-enp7s0.link with WakeOnLan=magic, applied by
  # systemd-udevd when the interface appears. There is no systemd service to go
  # looking for, and networkd is not involved -- NetworkManager still owns the
  # link, but its 802-3-ethernet.wake-on-lan is "default", so it leaves the
  # setting alone rather than fighting the .link file.
  #
  # Two things this does not do by itself:
  #   - The BIOS must allow it (Power On By PCI-E / Wake on LAN) with ErP/EuP
  #     disabled, or the card loses standby power once the machine is off.
  #   - It does not arm an interface that is already up, because udev only
  #     applies .link files on device add. Reboot, or re-trigger by hand:
  #       sudo udevadm trigger --action=add /sys/class/net/enp7s0
  #     Check with `ethtool enp7s0 | grep Wake-on`: "g" is armed, "d" is not.
  networking.interfaces.enp7s0.wakeOnLan.enable = true;

  # NetBird: WireGuard overlay used to reach the PiKVM at Gustav's dad's house.
  # Both ends sit behind CGNAT, so nothing inbound works and a plain port
  # forward is not an option; NetBird traverses it from both sides.
  #
  # This machine enrolls interactively (`netbird up`, SSO in a browser). The
  # PiKVM deliberately does NOT: the account has Peer Session Expiration on at
  # 24h, which only applies to SSO-registered peers, so a headless box enrolled
  # that way would drop off the network after a day with no way to log back in.
  # It is enrolled with a setup key instead.
  #
  # `enable` is the backward-compatible alias for services.netbird.clients.default
  # (interface wt0, port 51820). The peer address is 100.70.11.44 / pikvm.netbird.cloud.
  services.netbird.enable = true;

  # Set your time zone.
  time.timeZone = "Europe/Amsterdam";

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_GB.UTF-8";
  # console = {
  #   font = "Lat2-Terminus16";
  #   keyMap = "us";
  #   useXkbConfig = true; # use xkb.options in tty.
  # };

  # Enable the X11 windowing system.
  services.xserver.enable = true;


  # Enable the GNOME Desktop Environment.
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;

  # Log gustav straight into GNOME at boot, with no greeter.
  #
  # This exists for the Wake-on-LAN -> RustDesk path: the rustdesk system
  # service below only spawns its `--server` child *inside a logged-in seat0
  # session*, so a machine woken remotely and parked at the GDM greeter has
  # nothing serving connections. Autologin is what turns "the box is on" into
  # "the box is reachable".
  #
  # Renders AutomaticLoginEnable/AutomaticLogin into GDM's custom.conf. Two
  # consequences worth knowing:
  #   - Physical access to this machine is now equivalent to being logged in as
  #     gustav; the disk is not encrypted, so this mostly formalises what an
  #     attacker at the case already had.
  #   - "Log Out" lands you straight back in a fresh session rather than at the
  #     greeter, which is what autologin means. To get a greeter that gives you
  #     a few seconds to intervene before logging in anyway, swap this for
  #     `services.displayManager.gdm.autoLogin.delay = 5;` (TimedLogin).
  #
  # The login keyring is *not* unlocked by this, because PAM never sees a
  # password. RustDesk keeps its permanent password in RustDesk2.toml rather
  # than the keyring so it is unaffected, but anything that does use the keyring
  # (browser passwords, GNOME Online Accounts) will prompt once per boot.
  services.displayManager.autoLogin = {
    enable = true;
    user = "gustav";
  };

  # Flatpak + Flathub. Needed for Sober (org.vinegarhq.Sober), the only
  # working way to run the Roblox player on Linux (runs the Android client;
  # the old Wine route is blocked by Roblox's Hyperion anti-cheat).
  services.flatpak.enable = true;
  systemd.services.flatpak-repo = {
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.flatpak ];
    script = ''
      flatpak remote-add --if-not-exists \
        flathub https://flathub.org/repo/flathub.flatpakrepo
    '';
  };

  # Show minimize and maximize buttons on window titlebars (GNOME only shows
  # close by default).
  programs.dconf.profiles.user.databases = [
    {
      settings = {
        "org/gnome/desktop/wm/preferences" = {
          button-layout = "appmenu:minimize,maximize,close";
        };

        # Alt+F10 → save the gsr-replay rolling buffer (last 5 minutes). The
        # command sends SIGUSR1 to the gpu-screen-recorder main process; see the
        # gsr-replay.service below for why --kill-whom=main is required. Declared
        # here (rather than only in the user's writable dconf) so the binding is
        # reproduced on a fresh install. The list is a profile default; the
        # user's writable dconf still wins, so any extra custom bindings added in
        # GNOME Settings (e.g. discord-mute) are preserved.
        "org/gnome/settings-daemon/plugins/media-keys" = {
          custom-keybindings = [
            "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/gsr-save/"
            "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/annotate-screenshot/"
          ];
        };
        # Super+Print → annotate the screenshot currently on the clipboard.
        "org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/annotate-screenshot" = {
          name = "Annotate screenshot";
          command = "${annotateScreenshot}";
          binding = "<Super>Print";
        };
        "org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/gsr-save" = {
          name = "Save replay (last 5 min)";
          command = "systemctl --user kill --kill-whom=main -s SIGUSR1 gsr-replay.service";
          binding = "<Alt>F10";
        };
      };
    }
  ];

  environment.systemPackages = with pkgs; [
    helix
    satty         # Screenshot annotation; see annotateScreenshot (Super+Print)
    wl-clipboard  # wl-copy / wl-paste
    vim
    git
    gh
    openssl  # openssl rand -hex 32, e.g. for shared service secrets
    alsa-scarlett-gui
    easyeffects  # Audio effects (input noise suppression via RNNoise; tune in GUI)
    audacity

    # Bloodborne launcher/engine (bring your own dump); see lantern-engine.nix.
    (callPackage ./lantern-engine.nix { })

    wispr-flow

    # Tidal desktop client. Tidal's own desktop app isn't packaged for Linux
    # (`pkgs.tidal` is the macOS build, aarch64-darwin only), so this is the
    # community Electron wrapper around Tidal's web player. It builds against
    # castlabs-electron (Electron + Widevine) so DRM playback works; that's
    # unfree-redistributable, hence not on cache.nixos.org — it builds locally
    # the first time, then comes from cache.spirre.vip like everything else.
    #
    # --disable-dev-shm-usage is required here, otherwise every renderer
    # process dies at startup and the window just shows a blank grey content
    # area (menu bar and title bar still work, since those belong to the main
    # process). The renderer aborts with:
    #   Creating shared memory in /dev/shm/.org.chromium.Chromium.XXXXXX
    #     failed: No such process (3)
    #   FATAL: ... frequently caused by incorrect permissions on /dev/shm
    # The message is misleading: /dev/shm on this host is a healthy 16G tmpfs,
    # mode 1777, rw,nosuid,nodev (no noexec), and ordinary writes to it succeed.
    # ESRCH from access()/shm creation is not a permissions failure, and other
    # Electron apps here (e.g. claude-desktop) use /dev/shm fine — it is
    # specific to this app's castlabs-electron build. The flag makes Chromium
    # put its shared memory under /tmp instead, which avoids the abort. Slight
    # IPC overhead, no functional difference.
    #
    # Wrapped with symlinkJoin rather than overrideAttrs so adding the flag
    # doesn't trigger a full rebuild of the Electron app. The .desktop entry
    # ships Exec=tidal-hifi (resolved via PATH), so the GNOME launcher picks up
    # this wrapper too, not just the shell.
    (symlinkJoin {
      name = "tidal-hifi-wrapped";
      paths = [ tidal-hifi ];
      nativeBuildInputs = [ makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/tidal-hifi --add-flags "--disable-dev-shm-usage"
      '';
      inherit (tidal-hifi) meta;
    })

    # Discord: VA-API decode for Go Live streams. With these flags AV1 streams
    # decode on the GPU. Electron still rejects H.264 from radeonsi ("failed
    # initializing VaapiWrapper for profile h264 main") even with
    # VaapiIgnoreDriverChecks, so H.264 streams fall back to OpenH264 in
    # software; see the discord-openh264 note below.
    (discord.override {
      commandLineArgs = lib.concatStringsSep " " [
        "--ignore-gpu-blocklist"
        "--enable-features=AcceleratedVideoDecodeLinuxGL,AcceleratedVideoDecodeLinuxZeroCopyGL,VaapiVideoDecoder,VaapiIgnoreDriverChecks,PlatformHEVCDecoderSupport"
      ];
    })
    telegram-desktop  # Telegram messenger
    google-chrome  # Google Chrome (unfree; allowUnfree is set in modules/core/default-nixos.nix)
    rustdesk-wayland  # Remote desktop client (pipewire gst plugin added for Wayland)
    intellij-idea  # IntelliJ IDEA (formerly jetbrains.idea; one build since Community was folded in)
    # Node 22 — provides node, npm and npx. Pinned to the major version rather
    # than the unversioned `nodejs` (which tracks latest, currently 24) because
    # spirelight-portal's web app declares engines node ">=20.19.4 <23" and npm
    # ">=10.5.0 <11" (apps/web/package.json); 24 ships npm 11 and fails both.
    nodejs_22

    # Java 21 (JDK) — build/run toolchain for spirelight-portal's Spring Boot
    # API. Its Gradle build pins the toolchain to language version 21
    # (apps/api/build.gradle.kts), and that lookup is an exact major-version
    # match: a newer JDK does not satisfy it, Gradle fails configuration with
    # "Cannot find a Java installation ... matching: {languageVersion=21}".
    # No toolchain download repositories are configured (and auto-provisioning
    # would fetch a non-Nix binary anyway), so the JDK has to come from here;
    # Gradle then discovers it by auto-detecting the `java` on PATH.
    jdk21

    # Python 3 — `python3` and `python` on PATH. aggepc doesn't import
    # modules/dev.nix (which ships its own python313 with packages).
    python3
    gnome-extension-manager  # "Extension Manager" — browse/install/toggle GNOME extensions

    # Screen recording / "instant replay" (AMD ReLive-style last-N-minutes
    # capture) using the GPU's hardware encoder (VAAPI). We capture the monitor
    # directly via KMS (`gpu-screen-recorder -w DP-1`) rather than through the
    # GNOME screencast portal (`-w portal`): on this GNOME 50 / Mutter Wayland +
    # AMD (Mesa 26.x) stack the portal feeds GSR all-black frames (audio fine,
    # video pure black) even though it reports a healthy capture framerate.
    # Direct KMS capture sidesteps the portal entirely and records real frames.
    # The `gpu-screen-recorder` package itself is installed via
    # `programs.gpu-screen-recorder.enable` below (which also sets up the
    # setcap wrapper for promptless recording).
    gpu-screen-recorder-gtk  # optional GTK GUI / tray frontend
    # Exposes the focused window's title over D-Bus; gsrSaveScript uses it to
    # sort replays into per-game folders. Enable once after install:
    #   gnome-extensions enable focused-window-dbus@flexagoon.com
    gnomeExtensions.focused-window-d-bus
    libva-utils              # `vainfo` — verify hardware encode works

    # GUI archive extraction. file-roller is GNOME's "Archive Manager"
    # (right-click → Extract in Files/Nautilus); p7zip is the CLI backend it
    # calls to handle .7z (and other) archives.
    file-roller
    p7zip

    ffmpeg  # CLI audio/video transcoding and processing
    spek  # Spectrogram viewer — inspect an audio file's frequency content over time
    kdePackages.kdenlive  # Video editor — trim/cut the replay clips saved above
    gimp  # GIMP image editor

    # AirVPN's official client ("Eddie"): connects over OpenVPN or WireGuard
    # and provides Network Lock, its kill switch. Log in with your AirVPN
    # account on first launch — nothing account-specific lives in this repo.
    #
    # The GUI itself runs unprivileged and hands the privileged work (making the
    # tunnel interface, rewriting routes and DNS, netlock firewall rules) to a
    # helper it launches through polkit. The package ships that polkit action
    # pointing at its own store path, and NixOS picks it up because the polkit
    # module links /share/polkit-1 into the system path — so installing the
    # package here is all the wiring needed, and the helper then asks a wheel
    # user for their password. Netlock uses the iptables backend (nft isn't in
    # the system path, iptables is, via networking.firewall).
    eddie
  ];

  # Point Gradle's toolchain detection at the JDK 21 installed above. Gradle
  # never scans PATH for JDKs: on Linux it looks at the JVM running Gradle,
  # JAVA_HOME/JDK_* variables, /usr/lib/jvm-style directories, SDKMAN, asdf,
  # jabba, ~/.jdks and Maven toolchains — and on NixOS every one of those is
  # absent. So spirelight-portal's `languageVersion = 21` toolchain resolved
  # only when the JVM that happened to launch Gradle was the PATH JDK, which
  # broke whenever IntelliJ started the daemon on its bundled JetBrains
  # Runtime 25 (a daemon plain `npm run dev` then reused).
  #
  # sessionVariables rather than variables: this goes into the PAM session
  # environment, so GUI apps launched from the GNOME session (IntelliJ) inherit
  # it too. environment.variables is only sourced by shell init, which is
  # exactly the case that already worked.
  #
  # The indirection through /run/current-system is deliberate — a bare
  # /nix/store/...-openjdk-21.../lib/openjdk path would go stale on the next
  # nixpkgs bump.
  environment.sessionVariables.JAVA_HOME = "/run/current-system/sw/lib/openjdk";

  # A stable, browsable JDK home for IntelliJ's "Select Home Directory for JDK"
  # chooser. The JDK is already reachable at /run/current-system/sw/lib/openjdk,
  # but that is not a place anyone thinks to look — the chooser opens on
  # .../sw/bin, and `bin` is not a JDK home, so the IDE appears to find nothing.
  # /etc/jdks/<version> is the conventional spot, and being version-keyed it
  # takes a second entry (17, 25, ...) without either one moving.
  #
  # Gradle does NOT scan /etc/jdks — its Linux supplier only looks in
  # /usr/lib/jvm, /usr/lib64/jvm and /usr/local/java. Gradle finds this JDK via
  # JAVA_HOME above instead. If a second JDK version ever lands here, point
  # Gradle at both with org.gradle.java.installations.paths in
  # ~/.gradle/gradle.properties and retire the single JAVA_HOME.
  environment.etc."jdks/21".source = pkgs.jdk21.home;

  # Install gpu-screen-recorder via its NixOS module rather than just dropping
  # the package in systemPackages: the module additionally creates a setcap
  # wrapper for `gsr-kms-server` (cap_sys_admin) enabling promptless, direct
  # KMS capture. The rolling replay buffer still needs the systemd user
  # service below — there is no upstream option for an always-on replay buffer.
  #
  # `-restart-replay-on-save yes` clears the rolling buffer on every save, so
  # back-to-back saves don't overlap: if you save, then save again a minute
  # later, the second clip is only ~1 minute long (just the new footage) rather
  # than another full 5 minutes that re-includes the first clip.
  programs.gpu-screen-recorder.enable = true;

  # "Instant replay" as a background user service: keeps a rolling 5-minute
  # buffer running for the whole graphical session. KMS capture needs no portal
  # permission prompt (the gsr-kms-server setcap wrapper grants the access), so
  # the service starts silently on every login. `-w DP-1` captures the monitor
  # we want; the other one is `DP-2` (see `gpu-screen-recorder --list-monitors`).
  # Save the last 5 minutes any time with (Alt+F10 is bound to this via the
  # GNOME custom keybinding declared in programs.dconf above):
  #   systemctl --user kill --kill-whom=main -s SIGUSR1 gsr-replay.service
  # NOTE: --kill-whom=main is required. Without it, systemd signals every
  # process in the unit's cgroup, so SIGUSR1 also hits the gsr-kms-server helper
  # child and breaks KMS capture ("failed to get kms ... no drm found"), after
  # which all saves silently produce nothing. The flag targets only the main
  # gpu-screen-recorder process, which is what interprets SIGUSR1 as "save".
  # The recording-only mic boost filter-chain (gsrMicBoostConf above), run as its
  # own PipeWire client process. Started AFTER easyeffects so its upstream
  # "easyeffects_source" already exists and the boost links first try — no daemon
  # restart, no race. `bindsTo` easyeffects so if the effects daemon restarts,
  # this re-runs and re-pins to the fresh easyeffects_source. gsr-replay is
  # ordered after this so the replay buffer never starts without the boosted mic.
  systemd.user.services.gsr-mic-boost = {
    description = "GSR Mic Boost — recording-only gain filter-chain (PipeWire client)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    bindsTo = [ "easyeffects.service" ];
    after = [
      "graphical-session.target"
      "pipewire.service"
      "wireplumber.service"
      "easyeffects.service"
    ];
    wants = [ "pipewire.service" "wireplumber.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.pipewire}/bin/pipewire -c ${gsrMicBoostConf}";
      # PipeWire/easyeffects may still be settling at login; retry until the
      # upstream source is there to link.
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  systemd.user.services.gsr-replay = {
    description = "GPU Screen Recorder — rolling 5-minute replay buffer";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    # Start after easyeffects so its "easyeffects_source" mic node exists; the
    # gsrWaitForMic ExecStartPre below additionally waits for the node to be
    # registered (the service is "started" the moment the process forks, before
    # the PipeWire node is up).
    # Order after pipewire/wireplumber (which build the node graph) AND
    # gsr-mic-boost (the filter-chain client that creates the gsr_mic_boost
    # source this recorder captures). Without the explicit pipewire/wireplumber
    # ordering a rebuild that restarts the audio stack can leave gsr-replay
    # started against a not-yet-loaded gsr_mic_boost node.
    after = [
      "graphical-session.target"
      "pipewire.service"
      "wireplumber.service"
      "easyeffects.service"
      "gsr-mic-boost.service"
    ];
    wants = [
      "pipewire.service"
      "wireplumber.service"
      "easyeffects.service"
      "gsr-mic-boost.service"
    ];
    serviceConfig = {
      ExecStartPre = [
        "${pkgs.coreutils}/bin/mkdir -p ${gsrReplayDir}"
        "${gsrWaitForMic}"
      ];
      # The mic tracks use "easyeffects_source" (Easy Effects' processed virtual
      # source) instead of "default_input", so recordings get the noise-
      # suppressed mic. Track layout: Mixed (desktop+mic), Desktop, Microphone.
      ExecStart = "${pkgs.gpu-screen-recorder}/bin/gpu-screen-recorder -w DP-1 -c mkv -k hevc -f 60 -r 300 -restart-replay-on-save yes -a \"default_output|gsr_mic_boost\" -a default_output -a gsr_mic_boost -sc ${gsrSaveScript} -o ${gsrReplayDir}/";
      # Retry if the portal/PipeWire isn't ready yet at login.
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Autostart Easy Effects in the background on login so its effects (input
  # noise suppression via RNNoise, etc.) are applied without opening the GUI.
  # The `easyeffects` package ships neither a systemd user unit nor an XDG
  # autostart entry, so nothing launched it before — installing the package
  # alone only put it in the app menu. `--gapplication-service` runs it
  # headless (no window), loading the last-used preset/state from the GUI.
  systemd.user.services.easyeffects = {
    description = "Easy Effects — audio effects daemon (background service)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    # Order after BOTH pipewire and wireplumber: pipewire provides the sink, but
    # wireplumber is what actually builds the node graph. If EasyEffects starts
    # while the graph is still settling it can fail to link its sink monitor into
    # the first output plugin (easyeffects_sink:monitor -> ee_soe_*), leaving the
    # output chain headless and producing silence even though every node exists.
    after = [ "graphical-session.target" "pipewire.service" "wireplumber.service" ];
    wants = [ "pipewire.service" "wireplumber.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.easyeffects}/bin/easyeffects --gapplication-service";
      ExecStop = "${pkgs.easyeffects}/bin/easyeffects --quit";
      # PipeWire/WirePlumber may not be ready yet at login; retry until they are.
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Reconcile EasyEffects onto the Clarett (see clarettAudioReconcile above).
  # BOOT half: run once shortly after login, ordered after the audio services, to
  # catch a boot where the Clarett was present but EE still mis-picked its input
  # (PipeWire node creation lagging EE's startup) — a case no later USB event
  # would fire for. No-ops when EE is already on the Clarett.
  systemd.user.services.clarett-audio-reconcile = {
    description = "Reconcile EasyEffects input onto the Clarett (once at login)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [
      "graphical-session.target"
      "pipewire.service"
      "wireplumber.service"
      "easyeffects.service"
      "gsr-mic-boost.service"
      "gsr-replay.service"
    ];
    wants = [ "easyeffects.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${clarettAudioReconcile}";
    };
  };

  # HOT-PLUG half: the udev rule (services.udev.extraRules below) starts this
  # whenever the Clarett+ 8Pre USB device appears — powered on after the PC, or a
  # late/repeat enumeration. This is the fix for the reported symptom ("turn the
  # interface on while the PC is already running"). Runs the SAME reconcile as
  # user `gustav`; the script only needs XDG_RUNTIME_DIR (which it sets) to reach
  # the user PipeWire graph and `systemctl --user`.
  systemd.services.clarett-audio-reconcile = {
    description = "Reconcile EasyEffects input onto the Clarett (on USB hot-plug)";
    serviceConfig = {
      Type = "oneshot";
      User = "gustav";
      ExecStart = "${clarettAudioReconcile}";
      # The script polls up to ~30s for the capture node plus EE startup.
      TimeoutStartSec = 120;
    };
  };

  # RustDesk unattended access.
  #
  # Upstream's Linux layout is a *root* system service (`rustdesk --service`)
  # that owns the uinput devices used to inject keyboard/mouse events and that
  # spawns `rustdesk --server` inside whichever seat0 session is logged in
  # (through `sudo -u`). That child is what registers with the rendezvous
  # server, captures the screen and serves connections; it runs as the session's
  # own user, so it keeps using ~/.config/rustdesk — same ID and same permanent
  # password as before.
  #
  # Keeping that layout is also what stops GNOME's "Remote Desktop" approval
  # dialog from coming back at every login. libs/scrap/src/wayland/pipewire.rs
  # chooses its portal by grepping for a running `rustdesk --server` process:
  #   found     -> ScreenCast portal with persist_mode = 2. GNOME returns a
  #                restore_token, which RustDesk saves as `wayland-restore-token`
  #                in RustDesk_local.toml and replays afterwards, so the dialog
  #                appears exactly once, ever. Input skips the portal entirely
  #                and goes through uinput.
  #   not found -> RemoteDesktop portal, which upstream still marks "TODO:
  #                support persist_mode for remote_desktop_portal" — no token is
  #                ever issued, so GNOME re-asks once per session.
  #
  # This host ran `--service` as a *user* unit until 2026-09-25 and so never had
  # a `--server`: run_as_user() shells out to `sudo`, which was absent from the
  # unit's PATH, leaving it to loop on "Failed to start server: ENOENT" (and,
  # being a user unit, it also started in the gdm-greeter's session and left
  # /tmp/RustDesk-service owned by gdm, breaking the uinput IPC on top). The only
  # thing serving connections was the GUI's in-process server — the RemoteDesktop
  # path — hence the dialog every time nobody had pre-approved it.
  #
  # PATH here is load-bearing: the service needs `sudo` (/run/wrappers/bin) to
  # enter the user session, and the `--server` child inherits this PATH and needs
  # `ps` to recognise itself (is_server_running() runs `ps aux | grep`).
  #
  # Unchanged requirement for silent access: a permanent password, set once in
  # RustDesk -> Settings -> Security.
  systemd.services.rustdesk = {
    description = "RustDesk — remote desktop service (unattended access)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "systemd-logind.service" ];
    path = [
      "/run/wrappers"  # sudo — hop into the logged-in user's session
      pkgs.procps      # ps/pkill — server detection and cleanup
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gawk
      pkgs.findutils   # xargs
    ];
    # The `--server` child is re-exec'd from the unwrapped store binary through
    # sudo, so it cannot inherit the GStreamer plugin path from the
    # rustdesk-wayland wrapper defined above; set it here (and let sudo carry it
    # through, see security.sudo.extraConfig) or pipewiresrc goes missing again.
    environment.GST_PLUGIN_SYSTEM_PATH_1_0 = "${pkgs.pipewire}/lib/gstreamer-1.0";
    serviceConfig = {
      ExecStart = "${rustdesk-wayland}/bin/rustdesk --service";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # RustDesk injects remote keyboard/mouse events through /dev/uinput, so make
  # sure the module is loaded at boot rather than relying on whatever happened
  # to pull it in (it was loaded with zero users and no unit claiming it).
  hardware.uinput.enable = true;

  # Wispr Flow types dictated text through /dev/uinput and reads
  # /dev/input/event* for push-to-talk; its udev rule grants both to the
  # logged-in user.
  services.udev.packages = [ wispr-flow ];

  # Start Wispr Flow at login. `--hidden` is what the app's own "Open at
  # login" entry passes: it starts in the background without opening the Hub.
  # Quitting it from the tray exits cleanly and is left alone; a crash
  # restarts it. A second copy started by hand just hands over to this one.
  systemd.user.services.wispr-flow = {
    description = "Wispr Flow voice dictation";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStart = "${lib.getExe wispr-flow} --hidden";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Wispr Flow's tests (wispr-flow.nix); a rebuild fails if they fail.
  # audio-input-priorities: a rebuild fails if the WirePlumber rules no longer
  # rank the Clarett above every automatically ranked ALSA source, or rank a
  # fallback mic at or below gsr_mic_boost (0) or above the Clarett.
  # discord-folders-writable: a rebuild fails if any tmpfiles rule touches
  # ~/.config/discord again (a read-only openh264 folder broke all voice).
  system.checks = [
    wispr-flow.tests.pill-on-primary
    (
      let
        rules =
          config.services.pipewire.wireplumber.extraConfig."51-clarett-default-input"."monitor.alsa.rules";
        prio =
          name:
          (lib.findFirst (r: lib.any (m: m."node.name" or null == name) r.matches)
            (throw "audio-input-priorities: no WirePlumber rule for ${name}")
            rules
          ).actions.update-props."priority.session";
        clarett = prio "alsa_input.usb-Focusrite_Clarett__8Pre_00011584-00.multichannel-input";
        fallbacks = {
          webcam = prio "alsa_input.usb-046d_0825_C2C53110-02.mono-fallback";
          onboard = prio "alsa_input.pci-0000_00_1f.3.analog-stereo";
        };
        # Highest automatic priority.session WirePlumber gives an ALSA source
        # is a little above 2000 (onboard analog: 2009); keep a wide margin.
        autoCeiling = 2500;
        errors =
          lib.optional (clarett <= autoCeiling)
            "Clarett priority ${toString clarett} does not clear automatic ALSA priorities (> ${toString autoCeiling})"
          ++ lib.concatLists (
            lib.mapAttrsToList (
              n: p:
              lib.optional (p >= clarett) "${n} mic priority ${toString p} is not below the Clarett (${toString clarett})"
              ++ lib.optional (p <= 0) "${n} mic priority ${toString p} is not above gsr_mic_boost (0)"
            ) fallbacks
          )
          ++ lib.optional (fallbacks.onboard >= fallbacks.webcam)
            "the empty onboard jack (${toString fallbacks.onboard}) outranks the webcam mic (${toString fallbacks.webcam})";
      in
      pkgs.runCommand "audio-input-priorities" { } (
        if errors == [ ] then
          "touch $out"
        else
          ''
            ${lib.concatMapStrings (e: "echo ${lib.escapeShellArg "audio-input-priorities: ${e}"} >&2\n") errors}
            exit 1
          ''
      )
    )
    (
      let
        bad = lib.filter (lib.hasInfix ".config/discord") config.systemd.tmpfiles.rules;
      in
      pkgs.runCommand "discord-folders-writable" { } (
        if bad == [ ] then
          "touch $out"
        else
          ''
            echo "discord-folders-writable: tmpfiles must not manage Discord's folders (see discord-openh264):" >&2
            ${lib.concatMapStrings (r: "echo ${lib.escapeShellArg "  ${r}"} >&2\n") bad}
            exit 1
          ''
      )
    )
  ];

  # Carry the GStreamer plugin path across the rustdesk service's `sudo -u` hop
  # into the user session; sudo's env_reset would otherwise drop it.
  security.sudo.extraConfig = ''
    Defaults env_keep += "GST_PLUGIN_SYSTEM_PATH_1_0"
  '';

  programs.firefox.enable = true;

  # appimage-run, plus binfmt so a downloaded AppImage also runs directly
  # (./Foo.AppImage). Same setting as modules/gui.nix, which aggepc doesn't import.
  programs.appimage = {
    enable = true;
    binfmt = true;
  };

  # Same options upstream's modules/gaming.nix sets.
  programs.steam = {
    enable = true;
    extraCompatPackages = [ pkgs.proton-ge-bin ];
    # Steam Input (controller as mouse/keyboard) under Wayland.
    extest.enable = true;
    # Per-game Proton prefix tweaks (winetricks for Proton).
    protontricks.enable = true;
    # Copy installed games to/from other Steam PCs on the LAN.
    localNetworkGameTransfers.openFirewall = true;
  };

  # discord-openh264: Discord decodes H.264 Go Live streams with OpenH264
  # from ~/.config/discord/discord_asset_cache/openh264/. Older clients asked
  # for libopenh264-2.5.1 but only downloaded 2.7.0, so a tmpfiles rule used
  # to symlink 2.5.1 to nixpkgs' OpenH264 and make that folder read-only.
  # Discord 1.0.173 downloads 2.5.1 itself; the read-only folder made that
  # fail with EACCES while joining voice, the DAVE (E2EE) key package was
  # never sent, and nobody in a call could hear anybody. Don't put that
  # rule back: leave the folder writable and let Discord manage it.

  users.users.gustav = {
    isNormalUser = true;
    description = "gustav";
    extraGroups = [
      "wheel"
      "nix"
      "docker"
    ];
    packages = with pkgs; [ ];
  };

  # Do not touch, as long as you are using ZFS.
  boot.zfs.forceImportRoot = false;
  boot.kernelPackages =
    let
      zfsCompatibleKernelPackages = lib.filterAttrs (
        name: kernelPackages:
        (match "linux_[0-9]+_[0-9]+" name) != null
        && (tryEval kernelPackages).success
        && (!kernelPackages.${config.boot.zfs.package.kernelModuleAttribute}.meta.broken)
      ) pkgs.linuxKernel.packages;

      latestKernelPackage = lib.last (
        lib.sort (a: b: (lib.versionOlder a.kernel.version b.kernel.version)) (
          attrValues zfsCompatibleKernelPackages
        )
      );
    in
    pkgs.linuxPackagesFor latestKernelPackage.kernel;


  virtualisation.docker = {
    enable = true;
    # rootless = {
    #   enable = true;
    #   setSocketVariable = true;
    #   daemon.settings = {
    #     # dns = [ "10.10.10.1" ];
    #     registry-mirrors = [ "https://mirror.gcr.io" ];
    #   };
    # };
  };

  # Configure keymap in X11
  # services.xserver.xkb.layout = "us";
  # services.xserver.xkb.options = "eurosign:e,caps:escape";

  # Enable CUPS to print documents.
  # services.printing.enable = true;

  # Enable sound with pipewire.
  security.rtkit.enable = true;
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
    # The recording-only mic boost is NOT loaded here as an in-daemon
    # context.module — it races the daemon start (before easyeffects_source
    # exists) and silently fails to appear. It runs instead as its own PipeWire
    # client process started after easyeffects: see gsrMicBoostConf and
    # systemd.user.services.gsr-mic-boost above.

    # Keep the Focusrite Clarett+ 8Pre as the default CAPTURE device.
    # EasyEffects follows the default source (verified: setting the default to
    # the Clarett makes EE's input chain re-link to it immediately), so if the
    # Clarett isn't the highest-priority source at login, EE grabs whatever is —
    # in practice the Webcam C270's mono mic — and the real mic goes dead until
    # the source is switched by hand. Nothing pinned the Clarett after the old
    # `99-clarett-stereo` rule was removed with game_stereo, so give its input a
    # high priority.session (default source = highest priority) and demote the
    # webcam mic so it can never win the default again.
    #
    # 3000, not 2000: WirePlumber gives ALSA sources automatic priorities just
    # above 2000 (the onboard analog input gets 2009), so at 2000 the empty
    # onboard mic jack outranked the Clarett and EE recorded silence (seen
    # 2026-12-17). 3000 keeps any automatically ranked source below it. The
    # audio-input-priorities check (system.checks) enforces the order.
    wireplumber.extraConfig."51-clarett-default-input" = {
      "monitor.alsa.rules" = [
        {
          matches = [
            { "node.name" = "alsa_input.usb-Focusrite_Clarett__8Pre_00011584-00.multichannel-input"; }
          ];
          actions.update-props = {
            "priority.session" = 3000;
            "node.description" = "Clarett+ 8Pre";
          };
        }
        {
          # Webcam mic: last-resort fallback only — well below the Clarett
          # so it never wins while the interface is on, but above gsr_mic_boost
          # (0) so that when the Clarett is absent EasyEffects falls back to this
          # real mic instead of looping through the boost.
          matches = [
            { "node.name" = "alsa_input.usb-046d_0825_C2C53110-02.mono-fallback"; }
          ];
          actions.update-props."priority.session" = 20;
        }
        {
          # Onboard analog input (rear/front mic jack): nothing is plugged in,
          # so it only ever captures silence. Below the webcam so a Clarett-less
          # EE still falls back to a real mic, above gsr_mic_boost (0).
          matches = [
            { "node.name" = "alsa_input.pci-0000_00_1f.3.analog-stereo"; }
          ];
          actions.update-props."priority.session" = 10;
        }
      ];
    };
  };

  # Enable touchpad support (enabled default in most desktopManager).
  # services.libinput.enable = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  # users.users.alice = {
  #   isNormalUser = true;
  #   extraGroups = [ "wheel" ]; # Enable ‘sudo’ for the user.
  #   packages = with pkgs; [
  #     tree
  #   ];
  # };

  # programs.firefox.enable = true;

  # List packages installed in system profile.
  # You can use https://search.nixos.org/ to find more packages (and options).
  # environment.systemPackages = with pkgs; [
  #   vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
  #   wget
  # ];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  # Spire recording iPhone lab: the phone reaches the HTTPS frontend (3318), the backend
  # proxy (5518), WebTransport (4517/udp) and room media (50017) over Wi-Fi.
  networking.firewall.interfaces.enp7s0 = {
    allowedTCPPorts = [ 3318 5518 50017 ];
    allowedUDPPorts = [ 4517 50017 ];
  };
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;


  # Copy the NixOS configuration file and link it from the resulting system
  # (/run/current-system/configuration.nix). This is useful in case you
  # accidentally delete configuration.nix.
  # system.copySystemConfiguration = true;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #

  # --- Scroll Lock LED follows mute state ----------------------------------
  # GNOME grabs Scroll Lock for the mute keybind, so the kernel no longer
  # toggles the lock LED itself, and the LED files are root-owned. Detach the
  # kernel's "kbd-scrolllock" trigger and let the `users` group write the
  # brightness file, so ~/.local/bin/discord-mute-toggle can mirror mic-mute
  # state onto every scroll-lock LED (Logitech + Apple keyboards).
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="leds", KERNEL=="*::scrolllock", ATTR{trigger}="none", RUN+="${pkgs.coreutils}/bin/chgrp users /sys/class/leds/%k/brightness", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys/class/leds/%k/brightness"

    # When the Focusrite Clarett+ 8Pre (1235:820c) appears on USB — powered on
    # after the PC, or a late/repeat enumeration — start the reconcile service
    # that relinks EasyEffects' input onto it (see clarettAudioReconcile). Matches
    # the usb_device (not each interface) so it fires once per appearance.
    ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="1235", ATTR{idProduct}=="820c", TAG+="systemd", ENV{SYSTEMD_WANTS}+="clarett-audio-reconcile.service"
  '';
  # -------------------------------------------------------------------------
  # --- Memory management ---------------------------------------------------
  # The goal: anything may use all of the RAM while it is free, but Claude's
  # agent work, terminal commands and nix builds are the first to give it
  # back. When something I'm actually using needs memory, theirs is swapped
  # out and they slow down. They are only killed if swap itself runs out,
  # and the desktop never is.
  #
  # History: in Sep/Oct 2026 a 26-compiler nix build, a 24-worker vitest run
  # and two runaway `sed`s each exhausted memory, and the kernel killed GNOME
  # because nothing told it what mattered. The fix back then was hard caps
  # (MemoryHigh/MemoryMax on nix-daemon, app.slice, terminal.slice and the
  # Claude scope) plus systemd-oomd killing on memory pressure. The caps
  # throttled whole slices at once (game and audio included), and the
  # pressure killer fired on the stalls the caps themselves caused: on
  # 2026-11-19 oomd killed Claude Desktop at 6.3 GB with 10 GB of RAM free,
  # because a 6G MemoryHigh kept it stuck in reclaim. So there are no caps
  # now. Priority comes from swap room, OOM scores and CPU weight.

  # 1. Room to push memory out of the way. zram is compressed swap held in
  #    RAM (roughly 3:1 with zstd), so evicting a page costs a little CPU
  #    instead of disk IO. A ZFS root can't hold a swapfile, so the 4 GB
  #    partition stays as lower-priority overflow behind it. Swappiness
  #    above 100 is the kernel's advice for RAM-backed swap: idle anonymous
  #    memory goes to zram before the cache the desktop is reading from.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };
  boot.kernel.sysctl."vm.swappiness" = 180;

  # 2. The ZFS ARC cache defaults to nearly all of RAM and gives it back
  #    more slowly than the page cache does, so it gets a ceiling.
  boot.kernelParams = [ "zfs.zfs_arc_max=${toString (8 * 1024 * 1024 * 1024)}" ];

  # 3. If swap does run out, the victims are the low-priority processes
  #    (OOM score 1000, set per group below), never the desktop. oomd only
  #    acts when swap is 90% full, and kills whichever cgroup holds the most
  #    of it. It no longer kills on memory pressure: being slow is the
  #    intended outcome, not a reason to kill.
  systemd.oomd.enable = true;
  systemd.slices."-".sliceConfig.ManagedOOMSwap = "kill";

  # 4. The desktop keeps a 1 GiB reclaim reservation, so gnome-shell stays
  #    resident and responsive while everything else is being swapped, and
  #    oomd may never pick it. memory.min only takes effect if every
  #    ancestor grants it too (user.slice -> user-*.slice -> user@.service
  #    -> session.slice), otherwise it is silently 0.
  systemd.slices.user.sliceConfig = {
    MemoryAccounting = true;
    MemoryMin = "1G";
  };

  # user-1000.slice is created dynamically per UID; systemd applies
  # user-.slice.d drop-ins to every instance.
  systemd.slices."user-" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryAccounting = true;
      MemoryMin = "1G";
    };
  };

  systemd.services."user@".serviceConfig = {
    MemoryAccounting = true;
    MemoryMin = "1G";
  };

  systemd.user.slices.session = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryAccounting = true;
      MemoryMin = "1G";
      ManagedOOMPreference = "omit";
    };
  };

  # 5. Nix builds. CPU and IO already run at idle priority
  #    (modules/core/default-nixos.nix). Builders inherit the daemon's OOM
  #    score, so a runaway build is killed before anything I'm using. The
  #    defaults (max-jobs = auto, cores = 0) would allow 24 jobs x 24 cores.
  nix.settings = {
    max-jobs = 4;
    cores = 4;
  };
  systemd.services.nix-daemon.serviceConfig.OOMScoreAdjust = 1000;

  # 6. Terminal commands, mine or Claude's, run at idle CPU priority with OOM
  #    score 1000. Every interactive shell moves itself, and so everything
  #    it runs, into its own scope in terminal.slice. That covers Console,
  #    Alacritty, zellij panes and Claude Desktop's terminal panel. Nested
  #    shells (nix develop, bash in bash) see they are already there and
  #    stay put. ssh logins live in session-N.scope, outside the user
  #    manager's reach, so they only get the OOM score. Raising your own
  #    OOM score needs no privileges.
  programs.bash.interactiveShellInit = ''
    __cg=; read -r __cg < /proc/self/cgroup
    case $__cg in
      */user@"$UID".service/terminal.slice/*) ;;
      */user@"$UID".service/*)
        busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
          org.freedesktop.systemd1.Manager StartTransientUnit 'ssa(sv)a(sa(sv))' \
          "terminal-$$.scope" fail 2 PIDs au 1 $$ Slice s terminal.slice 0 >/dev/null 2>&1 ;;
    esac
    unset __cg
    echo 1000 2>/dev/null > /proc/$$/oom_score_adj
  '';

  systemd.user.slices.terminal = {
    description = "Commands run from terminals (lowest priority)";
    sliceConfig.CPUWeight = "idle";
  };

  # 7. Claude Code's own work. It runs `bash -c` from the desktop app, not an
  #    interactive shell, so its commands stay in the app's
  #    app-com.anthropic.Claude-<pid>.scope: the main and node processes,
  #    the claude CLI and everything it spawns (tests, builds, dev servers).
  #    The chat window's renderers live in a separate
  #    app-gnome-com.anthropic.Claude-*.scope and keep normal priority. This
  #    drop-in, matched by name prefix, gives the agent scope idle CPU. The
  #    per-thread SCHED_IDLE and E-core pinning while a game runs live in
  #    ~/.local/bin/claude-yield-to-games.
  systemd.user.units."app-com.anthropic.Claude-.scope" = {
    overrideStrategy = "asDropin";
    text = ''
      [Scope]
      CPUWeight=idle
    '';
  };

  #    Scopes ignore OOMScoreAdjust=, so the OOM score is set at launch
  #    instead: the app starts under `choom -n 1000` and every process it
  #    spawns, chat window included, inherits that (lowering it needs root).
  programs.claude-desktop.package =
    let
      orig = options.programs.claude-desktop.package.default;
    in
    pkgs.symlinkJoin {
      name = "claude-desktop-oom1000";
      paths = [ orig ];
      postBuild = ''
        rm $out/bin/claude-desktop
        cat > $out/bin/claude-desktop <<EOF
        #!${pkgs.runtimeShell}
        exec ${pkgs.util-linux}/bin/choom -n 1000 -- ${orig}/bin/claude-desktop "\$@"
        EOF
        chmod +x $out/bin/claude-desktop
      '';
    };

  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "26.05"; # Did you read the comment?

}

