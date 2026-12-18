# audio-chain: boots audio.nix in a VM and checks that the mic chain wires
# itself up from PipeWire events alone, with no scripts, polling or restarts:
#
#  1. gsr_mic_boost exists as soon as PipeWire answers, before EasyEffects,
#     and stays unlinked (no fallback to the raw mic) while EasyEffects is down.
#  2. Once EasyEffects starts, the boost is fed only by easyeffects_source.
#  3. A higher-ranked mic switched on later (snd-aloop, standing in for the
#     Clarett) becomes EasyEffects' input without restarting anything.
#  4. After EasyEffects crashes, systemd restarts it and the same boost node
#     relinks to the new easyeffects_source.
#
# Run from system.checks in configuration.nix, so a rebuild fails if it fails.
# By hand: nix build --impure --expr '(import ./hosts/aggepc/audio-test.nix { pkgs = import <nixpkgs> { }; })'
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "audio-chain";

  nodes.machine = {
    imports = [ ./audio.nix ];
    virtualisation.memorySize = 2048;

    # The fallback mic, present from boot (a real card, ranked automatically).
    boot.kernelModules = [ "snd-dummy" ];
    # snd-aloop is loaded mid-test as the late "Clarett"; rank it like one.
    services.pipewire.wireplumber.extraConfig."90-test-stand-in-clarett"."monitor.alsa.rules" = [
      {
        matches = [ { "node.name" = "~alsa_input\\..*snd_aloop.*"; } ];
        actions.update-props."priority.session" = 3000;
      }
    ];

    # An active seat session: WirePlumber only opens ALSA devices for a user
    # whose session is active on a seat.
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
    import json
    import time

    def user(cmd):
        return f"runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/1000 {cmd}"

    def graph():
        """(node names, {(output node, input node)}) from pw-dump."""
        objs = json.loads(machine.succeed(user("pw-dump")))
        nodes = {
            o["id"]: (o.get("info") or {}).get("props", {}).get("node.name")
            for o in objs
            if o["type"] == "PipeWire:Interface:Node"
        }
        links = set()
        for o in objs:
            info = o.get("info") or {}
            if o["type"] == "PipeWire:Interface:Link" and info:
                links.add((nodes.get(info["output-node-id"]), nodes.get(info["input-node-id"])))
        return nodes, links

    def feeders(node, links):
        return {o for o, i in links if i == node}

    def ee_input(links):
        """Nodes outside EasyEffects that feed its input chain."""
        return {
            o for o, i in links
            if i and i.startswith("ee_sie_") and not (o or "").startswith("ee_sie_")
        }

    def describe(nodes, links):
        return f"nodes={sorted(n for n in nodes.values() if n)} links={sorted(map(str, links))}"

    def wait_for(what, check, timeout=90):
        deadline = time.monotonic() + timeout
        while True:
            nodes, links = graph()
            if check(nodes, links):
                return nodes, links
            if time.monotonic() > deadline:
                raise AssertionError(f"timed out waiting for {what}: {describe(nodes, links)}")
            time.sleep(1)

    def holds_for(what, check, seconds=5):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            nodes, links = graph()
            assert check(nodes, links), f"{what} stopped holding: {describe(nodes, links)}"
            time.sleep(1)

    def boost_id(nodes):
        ids = [i for i, n in nodes.items() if n == "gsr_mic_boost"]
        assert len(ids) == 1, f"expected one gsr_mic_boost node, got {ids}"
        return ids[0]

    machine.wait_for_unit("user@1000.service")

    # Same WirePlumber state as on aggepc: EasyEffects' nodes are the defaults.
    machine.succeed(user("mkdir -p /home/alice/.local/state/wireplumber"))
    machine.succeed(user(
        "sh -c 'printf \"[default-nodes]\\ndefault.configured.audio.source=easyeffects_source\\n"
        "default.configured.audio.sink=easyeffects_sink\\n\" > /home/alice/.local/state/wireplumber/default-nodes'"
    ))

    with subtest("gsr_mic_boost exists as soon as PipeWire answers"):
        machine.succeed(user("systemctl --user start pipewire.service wireplumber.service"))
        # No wait: PipeWire is socket-activated, so pw-dump blocks until the
        # daemon accepts clients, and its context.modules load before that.
        nodes, _ = graph()
        boost = boost_id(nodes)
        assert "gsr_mic_boost.input" in nodes.values(), describe(nodes, {})

    with subtest("without EasyEffects the boost stays unlinked, not on the raw mic"):
        nodes, links = wait_for(
            "WirePlumber to pick up the dummy mic",
            lambda n, l: any((x or "").startswith("alsa_input.") for x in n.values()),
        )
        mics = [x for x in nodes.values() if (x or "").startswith("alsa_input.")]
        assert len(mics) == 1, f"expected only the dummy mic, got {mics}"
        dummy = mics[0]
        holds_for(
            "boost present and unlinked",
            lambda n, l: "gsr_mic_boost.input" in n.values() and not feeders("gsr_mic_boost.input", l),
        )

    with subtest("EasyEffects takes the dummy mic and feeds the boost"):
        machine.succeed(user("systemctl --user start easyeffects.service"))
        nodes, links = wait_for(
            "boost fed by easyeffects_source and EasyEffects on the dummy mic",
            lambda n, l: feeders("gsr_mic_boost.input", l) == {"easyeffects_source"}
            and ee_input(l) == {dummy},
        )
        assert boost_id(nodes) == boost

    with subtest("a higher-ranked mic switched on later becomes EasyEffects' input"):
        machine.succeed("modprobe snd-aloop")
        nodes, links = wait_for(
            "EasyEffects input to move to snd-aloop",
            lambda n, l: len(ee_input(l)) == 1 and "snd_aloop" in next(iter(ee_input(l))),
        )
        clarett = next(iter(ee_input(links)))
        assert feeders("gsr_mic_boost.input", links) == {"easyeffects_source"}, describe(nodes, links)

    with subtest("after an EasyEffects crash everything relinks on its own"):
        pid = machine.succeed(user("systemctl --user show -P MainPID easyeffects.service")).strip()
        machine.succeed(user("systemctl --user kill -s SEGV easyeffects.service"))
        machine.wait_until_succeeds(
            user("sh -c 'test \"$(systemctl --user show -P NRestarts easyeffects.service)\" -ge 1'"),
            timeout=60,
        )
        machine.wait_until_succeeds(user("systemctl --user is-active easyeffects.service"), timeout=60)
        new_pid = machine.succeed(user("systemctl --user show -P MainPID easyeffects.service")).strip()
        assert new_pid != pid, f"EasyEffects was not restarted (MainPID {pid})"
        nodes, links = wait_for(
            "boost relinked to the new easyeffects_source and EasyEffects back on the mic",
            lambda n, l: feeders("gsr_mic_boost.input", l) == {"easyeffects_source"}
            and ee_input(l) == {clarett},
        )
        assert boost_id(nodes) == boost, "gsr_mic_boost was recreated; gsr would lose it"
  '';
}
