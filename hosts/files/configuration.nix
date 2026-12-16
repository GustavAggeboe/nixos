{
  config,
  lib,
  native,
  pkgs,
  swaglib,
  ...
}:
let
  inherit (lib) mapAttrs;
in
{
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
  ];

  swag = {
    native.march = "raptorlake";
    cache = {
      enable = true;
      mode = "host";
    };
  };

  # Set to garbage collect more often, as it has much more in its store.
  nix.gc.options = lib.mkForce "--delete-older-than 3d";

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.editor = false;

  networking.hostName = "files";
  networking.wireless.enable = lib.mkForce false;

  # Turn off screen.
  services.logind.settings.Login = {
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };
  boot.kernelParams = [ "consoleblank=60" ];

  # ZFS.
  boot.kernelPackages = swaglib.latestZfsCompatible { inherit pkgs config; };
  boot.zfs = {
    package = native.zfs;
    forceImportRoot = false;
  };
  services.zfs.autoScrub.enable = true;
  networking.hostId = "8425e349";

  # Power management.
  services.auto-cpufreq.enable = true;
  services.power-profiles-daemon.enable = false;
  services.tlp.enable = true;
  services.thermald.enable = true;

  # Enable networking
  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "Europe/Copenhagen";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_DK.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "da_DK.UTF-8";
    LC_IDENTIFICATION = "da_DK.UTF-8";
    LC_MEASUREMENT = "da_DK.UTF-8";
    LC_MONETARY = "da_DK.UTF-8";
    LC_NAME = "da_DK.UTF-8";
    LC_NUMERIC = "da_DK.UTF-8";
    LC_PAPER = "da_DK.UTF-8";
    LC_TELEPHONE = "da_DK.UTF-8";
    LC_TIME = "da_DK.UTF-8";
  };

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [ ];

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  # Open ports in the firewall.
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      80
      443
    ];
    # allowedUDPPorts = [ ... ];
  };

  services.forgejo = {
    enable = true;
    settings = {
      server = {
        LANDING_PAGE = "/thedb";
        DOMAIN = "git.spirre.vip";
        ROOT_URL = "https://git.spirre.vip/";
      };
      service = {
        DISABLE_REGISTRATION = true;
      };
    };
  };
  systemd.tmpfiles.rules =
    let
      cfg = config.services.forgejo;

      header = pkgs.writeText "header.tmpl" ''
        <style>
          a[aria-label*="stars"],
          a[aria-label*="forks"],
          a[href$="?tab=stars"],
          .profile-avatar-name > div:has(a[href$="?tab=followers"]),
          .flex-item-body:has(.octicon-calendar),
          li:has(> .octicon-calendar),
          .repo-buttons {
              display: none !important;
          }
        </style>
      '';
    in
    [
      "d '${cfg.customDir}/templates' 0750 ${cfg.user} ${cfg.group} - -"
      "d '${cfg.customDir}/templates/custom' 0750 ${cfg.user} ${cfg.group} - -"
      "L+ '${cfg.customDir}/templates/custom/header.tmpl' - - - - ${header}"
    ];

  services.thelounge = {
    enable = true;
    public = false;
    port = 1337;
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = "thedb@foldl.net";
  };

  services.nginx = {
    enable = true;
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    virtualHosts =
      mapAttrs
        (
          name: value:
          value
          // {
            forceSSL = true;
            enableACME = true;
          }
        )
        {
          "spirre.vip".locations."/".return = "301 https://www.spirre.vip$request_uri";
          "www.spirre.vip".locations = {
            "= /".extraConfig = "rewrite ^ /f/lazy.png last;";
            "/f/".alias = "/srv/data/files/";
          };

          "git.spirre.vip".locations."/".proxyPass = "http://localhost:3000";

          "irc.spirre.vip".locations."/".proxyPass = "http://localhost:1337";

          "cache.spirre.vip".locations."/" = {
            proxyPass = "http://localhost:5000";
            extraConfig = ''
              proxy_set_header Host $host;
              proxy_set_header http_version 1.1;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header Upgrade $http_upgrade;
              proxy_set_header Connection $connection_upgrade;
            '';
          };

          "jf.spirre.vip".locations."/" = {
            proxyPass = "http://localhost:8096";
            proxyWebsockets = true;
          };
        };
  };

  services.samba = {
    enable = true;
    openFirewall = true;
    settings = {
      global = {
        "workgroup" = "WORKGROUP";
        "server string" = "files";
        "netbios name" = "files";
        "security" = "user";
        "hosts allow" = "10.10.10. 127.0.0.1 localhost";
        "hosts deny" = "0.0.0.0/0";
        "guest account" = "nobody";
        "map to guest" = "Bad User";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "yes";
        "create mask" = "0666";
        "directory mask" = "0777";
      };
    }
    //
      mapAttrs
        (
          name: value:
          value
          // {
            "force user" = "jellyfin";
            "force group" = "nogroup";
          }
        )
        {
          music.path = "/srv/data/media/music";
          movies.path = "/srv/data/media/movies";
          shows.path = "/srv/data/media/shows";
          books.path = "/srv/data/media/books";
        }
    // {
      files = {
        path = "/srv/data/files";
        "force user" = "thedb";
        "force group" = "users";
      };
    };
  };

  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  services.jellyfin = {
    enable = true;
    dataDir = "/srv/data/media";
    hardwareAcceleration = {
      enable = true;
      type = "qsv";
      device = "/dev/dri/renderD128";
    };
    transcoding = {
      enableHardwareEncoding = true;
      enableIntelLowPowerEncoding = true;
    };
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?
}
