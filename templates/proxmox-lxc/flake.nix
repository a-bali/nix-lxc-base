{
  description = "Headless Proxmox LXC using nix-lxc-base";

  inputs.machine-base.url = "github:a-bali/nix-lxc-base";

  outputs = { machine-base, ... }:
    let
      name = "test";
      # Set to the assigned IP or an SSH hostname after creating the CT.
      deployHost = null;
      system = "x86_64-linux";
      # Opt in only after enrollment and adding an encrypted bali_password hash.
      passwordAuth = false;
      secretsFile = ./secrets.yaml;
      mkGuest = extraModules: machine-base.inputs.nixpkgs.lib.nixosSystem {
        modules = [
          machine-base.nixosModules.proxmox-lxc
          {
            nixpkgs.hostPlatform = system;
            system.stateVersion = "26.11";
            image.baseName = "nixos-${name}-${system}";
            machineBase.proxmoxLxc.admin.authorizedKeyFiles = [ ./keys/bali.pub ];
          }
        ] ++ extraModules;
      };
      guest = mkGuest [ ({ lib, ... }: {
        sops.defaultSopsFile = lib.mkIf (builtins.pathExists secretsFile) secretsFile;
        machineBase.proxmoxLxc.admin.passwordSopsFile = lib.mkIf passwordAuth secretsFile;
        assertions = [ {
          assertion = !passwordAuth || builtins.pathExists secretsFile;
          message = "passwordAuth requires an encrypted secrets.yaml with a bali_password hash.";
        } ];
        # Declare app secrets here or import a module that declares them, e.g.:
        # sops.secrets.my_app_token = { owner = "my-app"; mode = "0400"; };
      }) ];
      # The bootstrap image omits the deployed configuration's secret consumers.
      bootstrap = mkGuest [ ];
    in
    {
      nixosConfigurations.${name} = guest;
      inherit (machine-base) apps;
      packages = machine-base.packages // {
        ${system} = machine-base.packages.${system} // { image = bootstrap.config.system.build.image; };
      };
    } // (if deployHost == null then { } else {
      deploy.nodes.${name} = machine-base.lib.mkDeployNode {
        hostname = deployHost;
        configuration = guest;
      };
    });
}
