{
  description = "Shared NixOS baseline for headless Proxmox LXC guests";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    my-home = {
      url = "git+ssh://git@github.com/a-bali/nix-home.git";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    quadlet-nix.url = "github:SEIAROTg/quadlet-nix/b1ab23cc9daa0e293318516fc7b85a226e2dc1e7";
    sops-nix = {
      url = "github:Mic92/sops-nix/d797e27c9d03344ffafabb8552549441517b04df";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, home-manager, my-home, quadlet-nix, sops-nix, deploy-rs, ... }:
    let
      proxmoxModule = {
        imports = [ ./modules/proxmox-lxc.nix sops-nix.nixosModules.sops ];
      };
      ingressModule = {
        imports = [ sops-nix.nixosModules.sops ./modules/ingress.nix ];
      };
      containersModule = {
        imports = [
          quadlet-nix.nixosModules.quadlet
          sops-nix.nixosModules.sops
          ./modules/ingress.nix
          ./modules/containers.nix
          ./modules/sftp-backup.nix
        ];
      };
      homeModule = {
        imports = [
          home-manager.nixosModules.home-manager
          (import ./modules/home.nix { inherit (my-home) homeModules; })
        ];
      };
      mkDeployNode = import ./lib/deploy-node.nix { inherit deploy-rs; };
      apps = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-linux" ] (_: {
        deploy-builder = {
          type = "app";
          program = "${./scripts}/deploy-builder.sh";
          meta.description = "Build on OrbStack and activate a NixOS guest";
        };
        enroll-secrets = {
          type = "app";
          program = "${./scripts}/enroll-secrets.sh";
          meta.description = "Enroll a verified guest's SSH host key as a SOPS recipient";
        };
      });
      basePackages = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-linux" ] (system: {
        # Keep .#deploy unambiguous for deploy-rs's configuration lookup.
        deploy-rs = deploy-rs.packages.${system}.default;
      });
    in {
      nixosModules = {
        # Keep the historical module including shared Home Manager support;
        # mkProxmoxLxcGuest keeps it opt-in with home = true.
        proxmox-lxc = {
          imports = [ proxmoxModule homeModule ];
        };
        ingress = ingressModule;
        containers = containersModule;
        home = homeModule;
      };
      lib = {
        mkDeployNode = mkDeployNode;
        mkProxmoxLxcGuest = import ./lib/mk-guest.nix {
          inherit nixpkgs apps;
          packages = basePackages;
          proxmoxModule = proxmoxModule;
          homeModule = homeModule;
          mkDeployNode = mkDeployNode;
        };
      };
      packages = basePackages;
      # Run the pinned script directly using Bash, Nix, and SSH on the operator's PATH.
      inherit apps;
      templates.proxmox-lxc = {
        path = ./templates/proxmox-lxc;
        description = "A headless x86_64 Proxmox LXC using the shared baseline";
      };
    };
}
