{ nixpkgs, apps, packages, proxmoxModule, homeModule, mkDeployNode }:
let
  defaultNixpkgs = nixpkgs;
in
{
  name,
  system ? "x86_64-linux",
  stateVersion,
  modules ? [ ],
  bootstrapModules ? [ ],
  deployHost ? null,
  passwordAuth ? false,
  secretsFile ? null,
  authorizedKeyFiles,
  home ? false,
  nixpkgs ? defaultNixpkgs,
}:
let
  lib = nixpkgs.lib;
  mkGuest = extraModules: nixpkgs.lib.nixosSystem {
    modules = [
      proxmoxModule
      {
        nixpkgs.hostPlatform = system;
        system.stateVersion = stateVersion;
        image.baseName = "nixos-${name}-${system}";
        machineBase.proxmoxLxc.admin.authorizedKeyFiles = authorizedKeyFiles;
      }
    ] ++ extraModules;
  };
  guestConfig = { lib, ... }: {
    sops.defaultSopsFile = lib.mkIf
      (secretsFile != null && builtins.pathExists secretsFile)
      secretsFile;
    machineBase.proxmoxLxc.admin.passwordSopsFile = lib.mkIf passwordAuth secretsFile;
    assertions = [ {
      assertion = !passwordAuth || (secretsFile != null && builtins.pathExists secretsFile);
      message = "passwordAuth requires an encrypted secrets.yaml with a bali_password hash.";
    } ];
  };
  guest = mkGuest (lib.optional home homeModule ++ modules ++ [ guestConfig ]);
  bootstrap = mkGuest bootstrapModules;
in
{
  nixosConfigurations.${name} = guest;
  inherit apps;
  packages = packages // {
    ${system} = (packages.${system} or { }) // {
      image = bootstrap.config.system.build.image;
    };
  };
} // lib.optionalAttrs (deployHost != null) {
  deploy.nodes.${name} = mkDeployNode {
    hostname = deployHost;
    configuration = guest;
  };
}
