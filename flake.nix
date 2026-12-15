{
  description = "Shared NixOS baseline for headless Proxmox LXC guests";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    my-home.url = "git+ssh://git@github.com/a-bali/nix-home.git";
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

  outputs = { nixpkgs, home-manager, my-home, quadlet-nix, sops-nix, deploy-rs, ... }: {
    nixosModules.proxmox-lxc = {
      imports = [
        ./modules/proxmox-lxc.nix
        sops-nix.nixosModules.sops
        home-manager.nixosModules.home-manager
        (import ./modules/home.nix { inherit (my-home) homeModules; })
      ];
    };
    nixosModules.ingress = {
      imports = [ sops-nix.nixosModules.sops ./modules/ingress.nix ];
    };
    nixosModules.containers = {
      imports = [
        quadlet-nix.nixosModules.quadlet
        sops-nix.nixosModules.sops
        ./modules/ingress.nix
        ./modules/containers.nix
      ];
    };
    lib.mkDeployNode = import ./lib/deploy-node.nix { inherit deploy-rs; };
    packages = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-linux" ] (system: {
      # Keep .#deploy unambiguous for deploy-rs's configuration lookup.
      deploy-rs = deploy-rs.packages.${system}.default;
    });
    # Run the pinned script directly using Bash, Nix, and SSH on the operator's PATH.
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
    templates.proxmox-lxc = {
      path = ./templates/proxmox-lxc;
      description = "A headless x86_64 Proxmox LXC using the shared baseline";
    };
  };
}
