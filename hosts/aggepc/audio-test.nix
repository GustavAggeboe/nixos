{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "audio-chain";

  nodes.machine = {
    imports = [ ./audio.nix ];
    virtualisation.memorySize = 2048;
    # A higher-ranked mic (like the onboard jack) that EasyEffects must ignore.
    boot.kernelModules = [ "snd-dummy" ];
    services.pipewire.wireplumber.extraConfig."90-test-dummy-first"."monitor.alsa.rules" = [
      {
        matches = [ { "node.name" = "alsa_input.platform-snd_dummy.0.stereo-fallback"; } ];
        actions.update-props."priority.session" = 3000;
      }
    ];

    # WirePlumber only opens sound cards for a user logged in on a seat.
    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
    };
    services.getty.autologinUser = "alice";

    # No display in the VM.
    systemd.user.services.easyeffects.environment = {
      QT_QPA_PLATFORM = "offscreen";
      QT_QUICK_BACKEND = "software";
    };
  };

  testScript = ''
    def user(cmd):
        return f"runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/1000 {cmd}"

    def linked(src, dst):
        """Wait until some port of node src links to some port of node dst."""
        machine.wait_until_succeeds(
            user("pw-link -l") + f" | grep -A1 '^{src}:' | grep -q '{dst}'", timeout=90
        )

    clarett = "alsa_input.platform-snd_aloop.0.analog-stereo"

    machine.wait_for_unit("user@1000.service")
    machine.succeed(user(
        "sh -c 'mkdir -p /home/alice/.config/easyeffects/db && printf \"[StreamInputs]\\n"
        f"useDefaultInputDevice=false\\ninputDevice={clarett}\\n\" > /home/alice/.config/easyeffects/db/easyeffectsrc'"
    ))

    with subtest("gsr_mic_boost exists before EasyEffects and is not linked to anything"):
        machine.succeed(user("systemctl --user start wireplumber.service"))
        machine.wait_until_succeeds(user("pw-dump") + " | grep -q '\"node.name\": \"gsr_mic_boost.input\"'", timeout=30)
        machine.sleep(5)
        machine.fail(user("pw-link -l") + " | grep -q gsr_mic_boost.input")

    with subtest("EasyEffects feeds the boost"):
        machine.succeed(user("systemctl --user start easyeffects.service"))
        linked("easyeffects_source", "gsr_mic_boost.input")

    with subtest("a Clarett switched on later becomes EasyEffects' input"):
        machine.succeed("modprobe snd-aloop")
        linked(clarett, "ee_sie_")
        machine.fail(user("pw-link -l") + " | grep -A1 '^alsa_input.platform-snd_dummy' | grep -q ee_sie_")

    with subtest("after an EasyEffects crash it restarts and the boost relinks"):
        machine.succeed(user("systemctl --user kill -s SEGV easyeffects.service"))
        machine.wait_until_succeeds(
            user("systemctl --user show -P NRestarts easyeffects.service") + " | grep -qv '^0$'", timeout=60
        )
        linked("easyeffects_source", "gsr_mic_boost.input")
        linked(clarett, "ee_sie_")
  '';
}
