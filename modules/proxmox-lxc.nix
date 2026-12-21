{ config, lib, modulesPath, pkgs, ... }:
let
  cfg = config.machineBase.proxmoxLxc;
  passwordEnabled = cfg.admin.passwordSopsFile != null;
  inherit (lib) mkDefault mkIf;
  # Override upstream mkDefault definitions, but yield to normal guest settings.
  mkBaseline = lib.mkOverride 900;
in
{
  imports = [ (modulesPath + "/virtualisation/proxmox-lxc.nix") ];

  options.machineBase.proxmoxLxc.sandboxFallback = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Allow Nix builds to run unsandboxed if sandbox setup fails.";
  };

  options.machineBase.proxmoxLxc.admin = {
    passwordSopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Per-guest SOPS YAML containing the bali_password hash.";
    };
    authorizedKeyFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Public key files authorized for the bali account.";
    };
  };

  config = {
    proxmoxLXC = {
      privileged = mkDefault true;
      manageHostName = mkDefault false;
      manageNetwork = mkDefault false;
    };
    # networkd otherwise enables resolved at mkDefault priority. Keep DNS
    # Proxmox-owned without preventing a guest from overriding the setting.
    networking.resolvconf.enable = mkIf (!config.proxmoxLXC.manageNetwork) (mkBaseline false);
    services.resolved.enable = mkIf (!config.proxmoxLXC.manageNetwork) (mkBaseline false);

    time.timeZone = mkDefault "UTC";
    i18n = {
      defaultLocale = mkDefault "en_US.UTF-8";
      supportedLocales = mkDefault [ "en_US.UTF-8/UTF-8" "en_GB.UTF-8/UTF-8" ];
      extraLocaleSettings.LC_TIME = mkDefault "en_GB.UTF-8";
    };

    nix = {
      settings = {
        experimental-features = [ "nix-command" "flakes" ];
        auto-optimise-store = mkDefault true;
        # Proxmox's /proc bind mounts can prevent the Nix sandbox from starting.
        # NixOS sets this to false at normal priority. Keep guest policy
        # overridable through machineBase.proxmoxLxc.sandboxFallback.
        sandbox-fallback = lib.mkOverride 90 cfg.sandboxFallback;
      };
      gc = {
        automatic = mkDefault true;
        dates = mkDefault "weekly";
        options = mkDefault "--delete-older-than 30d";
      };
    };

    # Keep ordinary NixOS help and tools, but omit guest-local install/VM tooling.
    fonts.fontconfig.enable = mkDefault false;
    system.tools = {
      nixos-build-vms.enable = mkDefault false;
      nixos-enter.enable = mkDefault false;
      nixos-generate-config.enable = mkDefault false;
      nixos-install.enable = mkDefault false;
    };

    sops.secrets.bali_password = mkIf passwordEnabled {
      sopsFile = cfg.admin.passwordSopsFile;
      format = "yaml";
      neededForUsers = true;
    };

    programs.fish.enable = mkDefault true;
    users.mutableUsers = mkDefault false;
    users.users.bali = {
      isNormalUser = true;
      uid = mkDefault 1000;
      group = mkDefault "users";
      extraGroups = [ "wheel" ];
      shell = mkBaseline pkgs.fish;
      openssh.authorizedKeys.keyFiles = cfg.admin.authorizedKeyFiles;
      hashedPasswordFile = mkIf passwordEnabled config.sops.secrets.bali_password.path;
    };
    security.sudo.wheelNeedsPassword = mkDefault false;
    services.prometheus.exporters.node = {
      enable = mkDefault true;
      openFirewall = mkDefault true;
      enabledCollectors = mkDefault [ "systemd" "processes" ];
    };

    services.journald.upload = {
      enable = mkDefault true;
      settings.Upload.URL = mkDefault "http://logcollector.lan:9429/insert/journald";
    };
    # NixOS already sets Restart=always. Never stop retrying at the start limit.
    systemd.services = mkIf config.services.journald.upload.enable {
      systemd-journal-upload.unitConfig.StartLimitIntervalSec = mkDefault 0;
    };

    services.openssh.enable = mkDefault true;
    services.openssh.settings = {
      AllowUsers = mkDefault [ "bali" ];
      PermitRootLogin = mkDefault "no";
      PubkeyAuthentication = mkDefault true;
      PasswordAuthentication = mkDefault passwordEnabled;
      KbdInteractiveAuthentication = mkDefault false;
    };
  };
}
