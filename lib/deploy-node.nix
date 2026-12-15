{ deploy-rs }:
{ hostname, configuration, sshUser ? "bali", remoteBuild ? true }:
{
  inherit hostname;
  profiles.system = {
    inherit sshUser remoteBuild;
    user = "root";
    path = deploy-rs.lib.${configuration.pkgs.stdenv.hostPlatform.system}.activate.nixos configuration;
  };
}
