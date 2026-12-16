# Waydroid (Android in an LXC container) running the official WhatsApp app
# as a linked device of my phone, so Claude can read Spire Light's WhatsApp
# through the read-only gustav-whatsapp MCP (~/.local/share/gustav-whatsapp-mcp).
#
# One-time setup after switching to this:
#   sudo waydroid init                      # downloads the Android image
#   systemctl --user start waydroid-session # then automatic at every login
#   waydroid prop set persist.waydroid.suspend false  # keep syncing when hidden
#   # If Android froze before that (`waydroid status` says FROZEN), prop set
#   # refreezes it; unfreeze without root through the container manager:
#   gdbus call --system --dest id.waydro.Container --object-path /ContainerManager --method id.waydro.ContainerManager.Unfreeze
#   # Each Android app in its own movable, resizable GNOME window instead of
#   # one full-screen Android desktop; needs a session restart to apply:
#   waydroid prop set persist.waydroid.multi_windows true
#   # Type on the PC keyboard without Android's on-screen keyboard popping up:
#   sudo waydroid shell -- settings put secure show_ime_with_hard_keyboard 0
#   # Android maps keys with its own layout (US) and ignores GNOME's, so pick
#   # Danish in Android: Settings > System > Keyboard > Physical keyboard >
#   # allen_wayland_keyboard. Stored per keyboard (vendor:1,product:1) in
#   # data/system/input-manager-state.xml.
#   # WhatsApp only auto-downloads photos, videos and documents on Wi-Fi, and
#   # Waydroid's network isn't Wi-Fi to Android; without this only voice notes
#   # get downloaded, and the MCP has no media to hand out:
#   waydroid prop set persist.waydroid.fake_wifi com.whatsapp
#   waydroid app install ~/Downloads/WhatsApp.apk
#   waydroid app launch com.whatsapp        # link it from the phone; also in the app grid
#
# WhatsApp keeps its messages in plain SQLite inside the container's data
# dir, owned by the app's Android uid, so gustav can't read them directly.
# whatsapp-snapshot copies them out every five minutes (whatsapp-snapshot.sh
# says how), and gustav may also start it on demand.
#
# No memory cap on the container, in line with the memory-management notes
# in configuration.nix: Android with WhatsApp idles around 1.5-2.5 GB.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  srcDir = "/home/gustav/.local/share/waydroid/data/data/com.whatsapp/databases";
  snapshotDir = "/var/lib/whatsapp-snapshot";
  # message_media.file_path in msgstore.db is relative to the WhatsApp folder
  # that holds this one ("Media/WhatsApp Voice Notes/...").
  mediaSrc = "/home/gustav/.local/share/waydroid/data/media/0/Android/media/com.whatsapp/WhatsApp/Media";
  mediaDir = "/var/lib/whatsapp-media";

  whatsapp-snapshot = pkgs.writeShellApplication {
    name = "whatsapp-snapshot";
    runtimeInputs = [ pkgs.sqlite ];
    text = builtins.readFile ./whatsapp-snapshot.sh;
  };

  whatsapp-snapshot-test =
    pkgs.runCommand "whatsapp-snapshot-test"
      {
        nativeBuildInputs = [
          whatsapp-snapshot
          pkgs.sqlite
        ];
      }
      ''
        bash ${./whatsapp-snapshot-test.sh}
        touch $out
      '';

  # This kernel is built without legacy iptables (NETFILTER_XTABLES_LEGACY
  # is unset), so the container's network setup has to go through nftables.
  # With the plain waydroid package every session start failed with
  # "can't initialize iptables table `filter'".
  waydroid-uses-nftables =
    pkgs.runCommand "waydroid-uses-nftables" { }
      ''
        if ! grep -rqs 'LXC_USE_NFT="true"' ${config.virtualisation.waydroid.package}/lib/waydroid/data/scripts/; then
          echo "Waydroid's network script doesn't use nftables, and this kernel has no legacy iptables," >&2
          echo "so the container won't start. Set virtualisation.waydroid.package = pkgs.waydroid-nftables." >&2
          exit 1
        fi
        touch $out
      '';
in
{
  virtualisation.waydroid.enable = true;
  virtualisation.waydroid.package = pkgs.waydroid-nftables;

  # Keeps Android, and so WhatsApp, running whenever I'm logged in. Skipped
  # until `sudo waydroid init` has set Waydroid up. Restarts after any exit:
  # `waydroid session start` exits 0 even when the container fails to start.
  # If a session is already running (show-full-ui starts one) this retries
  # until it ends.
  systemd.user.services.waydroid-session = {
    description = "Waydroid Android session";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    unitConfig.ConditionPathExists = "/var/lib/waydroid/waydroid.cfg";
    serviceConfig = {
      ExecStart = "${lib.getExe config.virtualisation.waydroid.package} session start";
      ExecStop = "${lib.getExe config.virtualisation.waydroid.package} session stop";
      Restart = "always";
      RestartSec = 30;
    };
  };

  # Readable by gustav (group users), writable only by root. The snapshots
  # themselves are 0600 gustav.
  systemd.tmpfiles.rules = [ "d ${snapshotDir} 0750 root users -" ];

  # WhatsApp's photos, voice notes, videos and documents, read-only for gustav,
  # so the MCP can hand them out. Android keeps them as media_rw (1023, mode
  # 770); bindfs shows this one folder as gustav's without copying anything.
  # Only Media/: WhatsApp's Databases/ and Backups/ next to it stay out of reach.
  system.fsPackages = [ pkgs.bindfs ];
  fileSystems.${mediaDir} = {
    device = mediaSrc;
    fsType = "fuse.bindfs";
    # Nothing to fsck (NixOS only knows to skip plain "bindfs").
    noCheck = true;
    options = [
      "ro"
      "force-user=gustav"
      "force-group=users"
      "perms=0000:u+rD"
      # Boot carries on if WhatsApp isn't installed yet; mount it later with
      # systemctl start var-lib-whatsapp\x2dmedia.mount
      "nofail"
      "x-systemd.requires-mounts-for=/home"
      "x-gvfs-hide"
    ];
  };

  systemd.services.whatsapp-snapshot = {
    description = "Snapshot WhatsApp's databases out of Waydroid";
    # Skipped, not failed, until WhatsApp is installed and linked. Once it
    # is, a broken snapshot shows up as a stale last-check in the MCP.
    unitConfig.ConditionPathExists = "${srcDir}/msgstore.db";
    environment = {
      WHATSAPP_SRC_DIR = srcDir;
      WHATSAPP_SNAPSHOT_DIR = snapshotDir;
      WHATSAPP_SNAPSHOT_OWNER = "gustav:users";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe whatsapp-snapshot;
      Nice = 19;
      IOSchedulingClass = "idle";
      UMask = "0077";
      # Root only for reading another uid's files and handing the copy to
      # gustav; everything else is locked down.
      CapabilityBoundingSet = [
        "CAP_DAC_READ_SEARCH"
        "CAP_CHOWN"
      ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = [ snapshotDir ];
      PrivateTmp = true;
      PrivateNetwork = true;
    };
  };

  # OnCalendar rather than OnUnitActiveSec: a run skipped by the condition
  # above never becomes active, which would stop an OnUnitActiveSec timer.
  systemd.timers.whatsapp-snapshot = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };

  # Lets the MCP refresh before answering, without a password:
  # `systemctl start whatsapp-snapshot.service`. Only start, only this unit.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") == "whatsapp-snapshot.service" &&
          action.lookup("verb") == "start" &&
          subject.user == "gustav") {
        return polkit.Result.YES;
      }
    });
  '';

  # Rebuilding fails if whatsapp-snapshot.sh breaks, or if Waydroid would
  # try legacy iptables again.
  system.checks = [
    whatsapp-snapshot-test
    waydroid-uses-nftables
  ];
}
