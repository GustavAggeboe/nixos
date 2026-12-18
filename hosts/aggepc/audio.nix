# The audio chain:
#
#   Clarett mic ──► EasyEffects ──► easyeffects_source ──► apps
#                                          └──► gsr_mic_boost ──► gsr-replay
#   apps ──► easyeffects_sink ──► EasyEffects ──► Clarett out
#
# Start-up order is plain systemd: PipeWire and WirePlumber, then EasyEffects.
#
# EasyEffects is pinned to the Clarett by name in its own settings
# (~/.config/easyeffects/db/easyeffectsrc: useDefaultInputDevice=false and
# useDefaultOutputDevice=false, with inputDevice/outputDevice set to the
# Clarett). It relinks a pinned device whenever it appears, so a Clarett that
# is switched on after login is picked up without restarting anything.
#
# The audio-chain VM test (audio-test.nix, in system.checks) covers this.
{ pkgs, ... }:
{
  security.rtkit.enable = true;
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;

    # gsr_mic_boost: the EasyEffects mic at 2x gain, recorded only by
    # gsr-replay, so clips have a louder mic without changing what Discord
    # hears. It runs inside the PipeWire daemon, so it exists as soon as
    # PipeWire does. WirePlumber links it to easyeffects_source whenever that
    # exists (also after an EasyEffects restart) and leaves it silent while it
    # doesn't, instead of falling back to the raw mic.
    extraConfig.pipewire."90-gsr-mic-boost"."context.modules" = [
      {
        name = "libpipewire-module-filter-chain";
        args = {
          "node.description" = "GSR Mic Boost";
          "filter.graph" = {
            nodes = [
              { type = "builtin"; name = "gain_FL"; label = "linear"; control.Mult = 2.0; }
              { type = "builtin"; name = "gain_FR"; label = "linear"; control.Mult = 2.0; }
            ];
            inputs = [ "gain_FL:In" "gain_FR:In" ];
            outputs = [ "gain_FL:Out" "gain_FR:Out" ];
          };
          "audio.position" = [ "FL" "FR" ];
          "capture.props" = {
            "node.name" = "gsr_mic_boost.input";
            "node.passive" = true;
            "target.object" = "easyeffects_source";
            # Wait for easyeffects_source instead of giving up on it, and
            # never fall back to another source in the meantime.
            "node.linger" = true;
            "node.dont-fallback" = true;
          };
          "playback.props" = {
            "node.name" = "gsr_mic_boost";
            "media.class" = "Audio/Source";
          };
        };
      }
    ];
  };

  # EasyEffects ships no systemd unit, so this runs it in the background for
  # the whole session.
  systemd.user.services.easyeffects = {
    description = "EasyEffects";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" "pipewire.service" "wireplumber.service" ];
    wants = [ "pipewire.service" "wireplumber.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.easyeffects}/bin/easyeffects --service-mode --hide-window";
      ExecStop = "${pkgs.easyeffects}/bin/easyeffects --quit";
      Restart = "on-failure";
    };
  };
}
