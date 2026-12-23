{
  description = "Headless NixOS Proxmox LXC guest";

  inputs.machine-base.url = "github:a-bali/nix-lxc-base";

  outputs = { machine-base, ... }: machine-base.lib.mkProxmoxLxcGuest {
    name = "test";
    system = "x86_64-linux";
    deployHost = null;
    passwordAuth = false;
    secretsFile = ./secrets.yaml;
    stateVersion = "26.11";
    authorizedKeyFiles = [ ./keys/bali.pub ];
    # Set to true to import the shared Home Manager config from private my-home.
    # Evaluation still requires access to the pinned my-home input even when false.
    home = false;
    # Import machine-base.nixosModules.containers and machine modules here.
    modules = [
      # { services.journald.upload.enable = false; } # To opt out of journal uploads.
      # { machineBase.ingress.portal.enable = false; } # To opt out of the service directory when using ingress.
    ];
  };
}
