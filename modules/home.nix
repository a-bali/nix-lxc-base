{ homeModules }:
{ config, lib, ... }:
{
  home-manager = {
    useGlobalPkgs = lib.mkDefault true;
    useUserPackages = lib.mkDefault true;
    users.bali = {
      imports = with homeModules; [ shell tmux linux ];
      home.stateVersion = lib.mkDefault config.system.stateVersion;
      home.sessionVariables.TZ = lib.mkDefault "Europe/Budapest";
      fonts.fontconfig.enable = lib.mkDefault false;
      xdg.mime.enable = lib.mkDefault false;
      programs.man.enable = lib.mkDefault false;
      manual.manpages.enable = lib.mkDefault false;
    };
  };
}
