{ config, lib, pkgs, ... }:

# Fix for: the GNOME session dies mid-game and you land back at the login
# screen, with the machine still up (no reboot). Seen 2026-11-24 and 2026-12-08,
# both times while playing WoW in DirectX 12 (vkd3d-proton -> RADV).
#
# The kernel log is identical both times:
#
#   amdgpu: ring gfx_0.0.0 timeout ... Process Wow.exe thread vkd3d_queue
#   [drm:gfx_v11_0_bad_op_irq] *ERROR* Illegal opcode in command stream
#   amdgpu: MES failed to respond to msg=RESET
#   amdgpu: The CPFW hasn't support pipe reset yet.
#   amdgpu: GPU mode1 reset ... VRAM is lost due to GPU reset!
#
# The command processor firmware chokes on the game's command stream, the
# per-queue reset that should kill only the game fails (MES doesn't answer, and
# pipe reset isn't in the CP firmware), so the driver resets the whole GPU.
# Every GL context in the session is lost, and radeonsi aborts non-robust
# contexts on purpose, so gnome-shell and Xwayland die with SIGABRT. GNOME 50
# can't survive a full GPU reset (mutter's recovery work, !5247, isn't merged
# and still leaves the Shell crashing), so the only fix on this side is to stop
# the hang from happening.
#
# AMD shipped new GC 11.0.x (RDNA3) CP/MES firmware on 2026-08-10 (e8c258ab
# for GC 11.0.3) and 2026-09-11 (9da487d0, MES only). For GC 11.0.0 (Navi 31)
# both were reverted on 2026-09-18 (9a7c283f, 0a5565a4: "Causes instability in
# some games", drm/amd#5711: illegal opcode + failed MES reset in DX12/VKD3D
# games), and a later update was reverted again on 2026-10-17 (4d3ecb24). The
# GC 11.0.3 firmware this RX 7800 XT (Navi 32) loads came from the same updates
# and was never reverted: nixpkgs' linux-firmware 20260916 carries both.
# 20261019 carries cc6d98c1 (2026-10-16), yet another GC 11.0.3 build with the
# same reported versions, pushed alongside the GC 11.0.0 update that 4d3ecb24
# reverted the next day ("stability issues in some games", drm/amd#5884). It
# has no changelog and wasn't reverted either, so the pin stays. 20261124
# doesn't touch GC 11.0.x at all (only new GC 11.7.x, PSP 15 and DMCUB files).
#
# This pins the five GC 11.0.3 files those updates touched to their state just
# before e8c258ab, the same state AMD restored for Navi 31. RLC and IMU weren't
# touched and stay as shipped. Versions as reported in
# /sys/class/drm/card1/device/fw_version/*_fw_version:
#
#   file    20260916 (bad?)   pinned
#   me      0x000009ec        0x000009a6
#   pfp     0x00000a96        0x00000a50
#   mec     0x00000ae6        0x00000a78
#   mes1, mes_2: no version in the header; pinned by hash like the rest.
#
# Caveat: every confirmed report is on Navi 31; nobody has confirmed the
# regression on Navi 32. This is the same firmware family with the same symptom,
# so it's the most likely cause, not a proven one. If hangs with the same
# signature come back, this pin didn't help and should be dropped. Check with:
#   journalctl -k | grep -A1 "ring gfx.*timeout"
#
# The check below runs as part of the system build, so `rb` fails if the
# firmware the kernel will load isn't the pinned one. The warning below fires
# when nixpkgs moves linux-firmware past the version this pin was reviewed
# against: that's the moment to see whether AMD has fixed or reverted GC 11.0.3
# upstream, and to drop or update the pin.
let
  # Parent of e8c258ab ("amdgpu: update GC 11.0.3 firmware", 2026-08-10).
  rev = "4d370ad31dcff9297367e361cdb5b24f16fe7b38";
  reviewedLinuxFirmware = "20261124";

  hashes = {
    me = "0zc841xgpff0v3y8kmwqz3f51kphmn00q6xci4g6d0r1mrrzrmi3";
    pfp = "1yrxjzx90yplk04r0fb55id8nsz154plvhkpwnnjh01fp3wjrs3x";
    mec = "1g72smz48z18dk8qa678xk7hdl79qvgxshk01xwp203rbckaxmrq";
    mes1 = "1pdpxn7b6zsxdi0pz7yd8dvpsmq12rf82lx7mw128svxmg8s8sj7";
    mes_2 = "01d0bbll1my73x01sna88rmb5w909ag9mppxij6ji77zmam9shs3";
  };

  fetchBlob =
    name: sha256:
    pkgs.fetchurl {
      name = "gc_11_0_3_${name}.bin";
      urls = [
        "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/amdgpu/gc_11_0_3_${name}.bin?id=${rev}"
        "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/${rev}/amdgpu/gc_11_0_3_${name}.bin"
      ];
      inherit sha256;
    };

  # hardware.firmware is merged with buildEnv, which settles file collisions by
  # meta.priority first (lower wins) and list order only on a tie.
  # linux-firmware sets priority 6, so this beats it wherever it's listed.
  pinned = pkgs.runCommand "navi32-gc-11-0-3-firmware-${builtins.substring 0 8 rev}" {
    meta.priority = 1;
  } (
    ''
      mkdir -p $out/lib/firmware/amdgpu
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: sha256: ''
        cp ${fetchBlob name sha256} $out/lib/firmware/amdgpu/gc_11_0_3_${name}.bin
      '') hashes
    )
  );

  # Compares what ends up in the system's firmware directory (after
  # hardware.firmware is merged and compressed) with the pinned blobs.
  check =
    pkgs.runCommand "navi32-firmware-pin-check"
      {
        nativeBuildInputs = [
          pkgs.zstd
          pkgs.xz
        ];
      }
      ''
        fw=${config.hardware.firmware}/lib/firmware/amdgpu
        for name in ${lib.concatStringsSep " " (lib.attrNames hashes)}; do
          want=${pinned}/lib/firmware/amdgpu/gc_11_0_3_$name.bin
          base=$fw/gc_11_0_3_$name.bin
          if [ -e "$base.zst" ]; then got=$(zstd -dc < "$base.zst" | sha256sum)
          elif [ -e "$base.xz" ]; then got=$(xz -dc < "$base.xz" | sha256sum)
          elif [ -e "$base" ]; then got=$(sha256sum < "$base")
          else echo "gc_11_0_3_$name.bin is missing from the system firmware" >&2; exit 1
          fi
          if [ "$got" != "$(sha256sum < "$want")" ]; then
            echo "gc_11_0_3_$name.bin in the system firmware is not the pinned one;" >&2
            echo "another hardware.firmware entry is winning (see hosts/aggepc/navi32-firmware-pin.nix)" >&2
            exit 1
          fi
          echo "gc_11_0_3_$name.bin: pinned"
        done
        touch $out
      '';
in
{
  # mkBefore only matters against another priority-1 package; see `pinned`.
  hardware.firmware = lib.mkBefore [ pinned ];

  system.checks = [ check ];

  warnings = lib.optional (pkgs.linux-firmware.version != reviewedLinuxFirmware) ''
    hosts/aggepc/navi32-firmware-pin.nix still pins the Navi 32 (GC 11.0.3) GPU
    firmware to its pre-August-2026 state. nixpkgs now ships linux-firmware
    ${pkgs.linux-firmware.version}; the pin was reviewed against ${reviewedLinuxFirmware}.
    Check whether AMD has since fixed or reverted GC 11.0.3 firmware upstream,
    then drop the pin or bump reviewedLinuxFirmware.
  '';
}
