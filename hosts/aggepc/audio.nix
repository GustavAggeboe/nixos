# The audio chain, all of it in one place:
#
#   Clarett+ 8Pre mic ──► EasyEffects input chain ──► easyeffects_source ──► apps
#                                                            │
#                                                            └──► gsr_mic_boost ──► gsr-replay
#   apps ──► easyeffects_sink ──► EasyEffects output chain ──► Clarett+ 8Pre out
#
# Nothing here depends on start-up order or on polling. Each piece reacts to
# PipeWire graph events on its own:
#
#  - WirePlumber ranks the Clarett mic above every other source (priority
#    rules below).
#  - EasyEffects (8.x) re-picks its input whenever a source appears or goes
#    away, and takes the highest-ranked hardware source. So the Clarett is
#    picked up whether it is on at boot or switched on hours later.
#  - The recording-only boost is created by the PipeWire daemon itself, so it
#    exists before any client can connect. WirePlumber links it to
#    easyeffects_source whenever that source exists, including after an
#    EasyEffects restart, and leaves it unlinked (silent) in between rather
#    than falling back to the raw mic.
#
# The audio-chain VM test (audio-test.nix, run from system.checks) boots this
# module, switches a stand-in Clarett on late and crashes EasyEffects, and
# checks that everything relinks.
{ config, lib, pkgs, ... }:
let
  clarettInput = "alsa_input.usb-Focusrite_Clarett__8Pre_00011584-00.multichannel-input";
in
{
  security.rtkit.enable = true;
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;

    # Recording-only mic boost. The screen recorder should capture the mic
    # louder than everyone else hears it WITHOUT changing the level other apps
    # (Discord/Firefox) get from "easyeffects_source". So tap the processed
    # EasyEffects source through a filter-chain that applies a fixed linear
    # gain (`Mult`: 1.0 = unity, higher = louder) and expose the result as a
    # separate virtual source "gsr_mic_boost" that ONLY gsr-replay records.
    #
    # It runs inside the main PipeWire daemon, so gsr_mic_boost exists as soon
    # as PipeWire answers its first client; nothing has to wait for it.
    #
    # How the capture side stays on easyeffects_source:
    #  - target.object pins it there.
    #  - node.dont-fallback: while easyeffects_source does not exist (before
    #    EasyEffects starts, or while it restarts after a crash) stay unlinked
    #    instead of falling back to the default source, the raw mic.
    #  - node.linger: wait for the target instead of being destroyed.
    #    Without it WirePlumber destroys the stream when the target is missing,
    #    and the boost never appears.
    #  - NOT node.dont-reconnect: with it, WirePlumber refuses to relink a
    #    stream that was linked once, so the boost went dead after every
    #    EasyEffects restart.
    #  - Being a filter (it has a node.link-group), WirePlumber never turns the
    #    pin into "follow the default source".
    extraConfig.pipewire."90-gsr-mic-boost" = {
      "context.modules" = [
        {
          name = "libpipewire-module-filter-chain";
          args = {
            "node.description" = "GSR Mic Boost";
            "media.name" = "GSR Mic Boost";
            "filter.graph" = {
              nodes = [
                { type = "builtin"; name = "gain_FL"; label = "linear"; control = { Mult = 2.0; Add = 0.0; }; }
                { type = "builtin"; name = "gain_FR"; label = "linear"; control = { Mult = 2.0; Add = 0.0; }; }
              ];
              inputs = [ "gain_FL:In" "gain_FR:In" ];
              outputs = [ "gain_FL:Out" "gain_FR:Out" ];
            };
            "audio.position" = [ "FL" "FR" ];
            "capture.props" = {
              "node.name" = "gsr_mic_boost.input";
              # Run only while gsr is recording this node.
              "node.passive" = true;
              "target.object" = "easyeffects_source";
              "node.dont-fallback" = true;
              "node.linger" = true;
              "stream.dont-remix" = true;
            };
            "playback.props" = {
              "node.name" = "gsr_mic_boost";
              "node.description" = "GSR Mic Boost";
              "media.class" = "Audio/Source";
              "audio.position" = [ "FL" "FR" ];
              # Keep it out of normal app/default selection: only gsr records
              # it, by node.name, which ignores priority. This MUST be lower
              # than every real capture source: EasyEffects takes the
              # highest-priority source as its input, so if the boost ever
              # outranked the real mic, EasyEffects would feed on its own
              # output (the boost taps easyeffects_source), a silent loop.
              # The audio-input-priorities check enforces this.
              "priority.session" = 0;
            };
          };
        }
      ];
    };

    # Rank the Clarett mic above every other source, so it becomes
    # EasyEffects' input whenever it is present.
    #
    # 3000, not 2000: WirePlumber gives ALSA sources automatic priorities just
    # above 2000 (the onboard analog input gets 2009, the DualSense 2100), so
    # at 2000 the empty onboard mic jack outranked the Clarett and EasyEffects
    # recorded silence (seen 2026-12-17). The audio-input-priorities check
    # (system.checks) enforces the order.
    wireplumber.extraConfig."51-clarett-default-input" = {
      "monitor.alsa.rules" = [
        {
          matches = [ { "node.name" = clarettInput; } ];
          actions.update-props = {
            "priority.session" = 3000;
            "node.description" = "Clarett+ 8Pre";
          };
        }
        {
          # Webcam mic: last-resort fallback only. Below the Clarett so it
          # never wins while the interface is on, but above gsr_mic_boost (0)
          # so that with the Clarett off EasyEffects falls back to this real
          # mic instead of looping through the boost.
          matches = [ { "node.name" = "alsa_input.usb-046d_0825_C2C53110-02.mono-fallback"; } ];
          actions.update-props."priority.session" = 20;
        }
        {
          # Onboard analog input (rear/front mic jack): nothing is plugged in,
          # so it only ever captures silence. Below the webcam so a
          # Clarett-less EasyEffects still falls back to a real mic, above
          # gsr_mic_boost (0).
          matches = [ { "node.name" = "alsa_input.pci-0000_00_1f.3.analog-stereo"; } ];
          actions.update-props."priority.session" = 10;
        }
      ];
    };
  };

  # Run EasyEffects in the background for the whole session, so its effects
  # (noise suppression on the mic, limiter on the speakers) apply without the
  # window open. The package ships no systemd unit or autostart entry.
  # It loads the last-used presets; save a preset after tweaking it in the GUI
  # or the tweak is lost on the next start.
  systemd.user.services.easyeffects = {
    description = "Easy Effects — audio effects daemon (background service)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" "pipewire.service" "wireplumber.service" ];
    wants = [ "pipewire.service" "wireplumber.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.easyeffects}/bin/easyeffects --service-mode --hide-window";
      ExecStop = "${pkgs.easyeffects}/bin/easyeffects --quit";
      # It has segfaulted mid-session (2026-12-18). Everything downstream
      # relinks on its own when it comes back.
      Restart = "on-failure";
      RestartSec = 2;
    };
  };

  # audio-input-priorities: a rebuild fails if the WirePlumber rules no longer
  # rank the Clarett above every automatically ranked ALSA source, or rank a
  # fallback mic at or below gsr_mic_boost or above the Clarett.
  system.checks = [
    (
      let
        rules = config.services.pipewire.wireplumber.extraConfig."51-clarett-default-input"."monitor.alsa.rules";
        prio =
          name:
          (lib.findFirst (r: lib.any (m: m."node.name" or null == name) r.matches)
            (throw "audio-input-priorities: no WirePlumber rule for ${name}")
            rules
          ).actions.update-props."priority.session";
        clarett = prio clarettInput;
        boost =
          (lib.head config.services.pipewire.extraConfig.pipewire."90-gsr-mic-boost"."context.modules")
          .args."playback.props"."priority.session";
        fallbacks = {
          webcam = prio "alsa_input.usb-046d_0825_C2C53110-02.mono-fallback";
          onboard = prio "alsa_input.pci-0000_00_1f.3.analog-stereo";
        };
        # Highest automatic priority.session WirePlumber gives an ALSA source
        # is a little above 2000 (DualSense: 2100); keep a margin.
        autoCeiling = 2500;
        errors =
          lib.optional (clarett <= autoCeiling)
            "Clarett priority ${toString clarett} does not clear automatic ALSA priorities (> ${toString autoCeiling})"
          ++ lib.concatLists (
            lib.mapAttrsToList (
              n: p:
              lib.optional (p >= clarett) "${n} mic priority ${toString p} is not below the Clarett (${toString clarett})"
              ++ lib.optional (p <= boost) "${n} mic priority ${toString p} is not above gsr_mic_boost (${toString boost})"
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
  ];
}
