{ pkgs, ... }:
{
  security.rtkit.enable = true;
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;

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
            # Wait for easyeffects_source; never fall back to another source.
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
