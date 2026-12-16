{
  description = "Home of my configuration files.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.2.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-hardware = {
      url = "github:NixOS/nixos-hardware";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    hytale-flake = {
      url = "github:swagtop/hytale-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ableton-linux = {
      url = "github:shibco/ableton-linux/1b1f596d17bb86675117f2ec315acd21b143e88c";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Windows-style mouse acceleration kernel module (see modules/mouse.nix).
    # Its flake exposes only nixosModules.default and declares no `nixpkgs`
    # input to follow; the kernel module is built against this system's kernel.
    maccel.url = "github:Gnarus-G/maccel";
    # Official Claude desktop app (Chat, Cowork, Code) repackaged for Nix.
    claude-desktop = {
      url = "github:nmcbride/claude-desktop-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # OpenAI's official Linux ChatGPT desktop app (Chat, Work, Codex), from
    # their .deb, adapted for the Nix store only.
    chatgpt-desktop-app = {
      url = "github:poeck/chatgpt-desktop-app-nix-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      lanzaboote,
      nixos-hardware,
      hytale-flake,
      ableton-linux,
      ...
    }:
    let
      inherit (builtins)
        foldl'
        path
        ;

      inherit (nixpkgs.lib)
        mapAttrs
        mapAttrs'
        readDir
        removeSuffix
        ;

      patches =
        let
          makePurePaths = name: value: {
            name = removeSuffix ".patch" name;
            value = path {
              inherit name;
              path = ./patches/${name};
            };
          };
        in
        mapAttrs' makePurePaths (readDir ./patches);

      swaglib = import ./lib.nix;

      perSystem =
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          };
        in
        {
          packages = import ./packages.nix (pkgs // { inherit patches swaglib inputs; });
          formatter = pkgs.nixfmt-tree;
        };

      flake.nixosConfigurations =
        let
          makeHosts = mapAttrs (
            name: host:
            let
              moduleArgs = { pkgs, ... }: {
                config._module.args = {
                  inherit inputs patches swaglib;
                  swagpkgs = self.packages.${pkgs.stdenv.hostPlatform.system};
                };
              };
            in
            nixpkgs.lib.nixosSystem (
              host
              // {
                modules = host.modules or [ ] ++ [
                  moduleArgs
                  (swaglib.importDirectory { dir = ./modules/core; })
                  ./hosts/${name}/configuration.nix
                ];
              }
            )
          );
        in
        makeHosts {
          aggepc.modules = [
            ./modules/mouse.nix
            inputs.maccel.nixosModules.default
            ./modules/office.nix

            # Claude desktop app. Cowork's sandbox VM needs /dev/kvm,
            # hence kvmUsers.
            inputs.claude-desktop.nixosModules.default
            {
              programs.claude-desktop = {
                enable = true;
                cowork.kvmUsers = [ "gustav" ];
              };
            }

            # Codex desktop app (ships as OpenAI's ChatGPT desktop app).
            inputs.chatgpt-desktop-app.nixosModules.default
            (
              { options, pkgs, ... }:
              {
                programs.chatgpt-desktop-app = {
                  enable = true;
                  # resources/native/remote-control-device-key.node links
                  # libtss2-*, which the package doesn't list. Older nixpkgs
                  # pulled tpm2-tss in via systemd; since the 26.11 bump
                  # auto-patchelf fails the build without it.
                  package = options.programs.chatgpt-desktop-app.package.default.overrideAttrs (old: {
                    buildInputs = old.buildInputs ++ [ pkgs.tpm2-tss ];
                  });
                };
              }
            )
          ];
          gamebeast.modules = [
            ./modules/dev.nix
            ./modules/gaming.nix
            ./modules/gui.nix
            ./modules/music.nix
            ./modules/office.nix
            hytale-flake.nixosModules.hytale-launcher
          ];
          duster.modules = [
            ./modules/dev.nix
            ./modules/gui.nix
            lanzaboote.nixosModules.lanzaboote
            "${nixos-hardware}/common/cpu/intel"
          ];
          files.modules = [
            ./modules/update-hytale-flake.nix
          ];
        };

      flake.lib = swaglib // {
        inherit patches;
      };
    in
    foldl' (
      acc: system:
      let
        mergeSystem = name: value: acc.${name} or { } // { ${system} = value; };
      in
      acc // mapAttrs mergeSystem (perSystem system)
    ) flake nixpkgs.lib.systems.flakeExposed;
}
