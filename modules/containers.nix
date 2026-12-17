{ config, lib, pkgs, ... }:
let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.machineBase.containers;
  labelPattern = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
  isLabel = name: builtins.match labelPattern name != null;
  shortHash = name: builtins.substring 0 10 (builtins.hashString "sha256" name);
  bridge = name: "lc${shortHash name}";
  privateNet = name: "private-${name}";
  appNetworks = name: app:
    let configured = app.quadlet.containerConfig.networks or [ ];
    in if configured == [ ] then [ (privateNet name) ] else configured;
  isHost = app: (app.quadlet.containerConfig.networks or [ ]) == [ "host" ];
  private = lib.filterAttrs (_: app: (app.quadlet.containerConfig.networks or [ ]) == [ ]) cfg.apps;
  bridges = lib.mapAttrs' (name: _: lib.nameValuePair (privateNet name) false) private
    // lib.mapAttrs (_: _: true) cfg.networks;
  proxied = lib.filterAttrs (_: app: app.proxy.port != null) cfg.apps;
  backedUp = lib.filterAttrs (_: app: app.backup.enable) cfg.apps;
  backupName = name: "app-${name}";
  statePath = name: "/var/lib/${name}";
  backupRuntime = name: "/run/restic-backups-${backupName name}";
  sqliteBackup = "${pkgs.python3}/bin/python3 ${./sqlite-backup.py}";
  backupJob = name: app: { ... }: {
    imports = [ cfg.backup.defaults app.backup.settings ];
    repository = mkIf (cfg.backup.repositoryBase != null)
      (mkDefault "${lib.removeSuffix "/" cfg.backup.repositoryBase}/${name}");
    paths = mkIf (app.state.mount != null) (mkDefault [ (statePath name) ]);
    extraBackupArgs = lib.optionals app.backup.enableSqlite [
      "--exclude-file=${backupRuntime name}/sqlite/excludes"
    ];
  };
  backendPort = name: app: if isHost app then app.proxy.port else
    20000 + lib.mod (lib.fromHexString (shortHash name)) 20000;
  routeLabel = name: app: if app.proxy.name == null then name else app.proxy.name;
  routeLabels = lib.mapAttrsToList routeLabel proxied;
  # A single explicit IPv4 mapping per entry; advanced Podman syntax can use raw Quadlets.
  parsePublish = value: builtins.match
    "([0-9]{1,3}(\\.[0-9]{1,3}){3}):([1-9][0-9]{0,4}):([1-9][0-9]{0,4})(/(tcp|udp|sctp))?" value;
  publications = app: map parsePublish (app.quadlet.containerConfig.publishPorts or [ ]);
  validPublish = m: m != null
    && lib.all (part: builtins.match "0|[1-9][0-9]{0,2}" part != null && lib.toInt part <= 255)
      (lib.splitString "." (builtins.elemAt m 0))
    && lib.toInt (builtins.elemAt m 2) <= 65535
    && lib.toInt (builtins.elemAt m 3) <= 65535;
  # Conservative: reserve TCP numbers regardless of bind address.
  appTcpPorts = lib.mapAttrsToList backendPort proxied ++ lib.concatMap
    (app: map (m: lib.toInt (builtins.elemAt m 2))
      (builtins.filter (m: validPublish m && builtins.elem (builtins.elemAt m 5) [ null "tcp" ]) (publications app)))
    (lib.attrValues cfg.apps);
  reservedTcpPorts = lib.unique ([ 80 443 ] ++ config.services.openssh.ports ++ cfg.reservedTCPPorts);
  forwardRules = lib.concatStrings (lib.mapAttrsToList (name: shared: ''
    iifname "${bridge name}" oifname "${cfg.uplink}" accept
    ${lib.optionalString shared ''iifname "${bridge name}" oifname "${bridge name}" accept''}
  '') bridges);
  # Preserve native nested Quadlet definitions; network names are the one convenience rewrite.
  mkContainer = name: app:
    let
      raw = app.quadlet;
      cc = raw.containerConfig or { };
      nets = appNetworks name app;
      onBridge = !(builtins.elem nets [ [ "host" ] [ "none" ] ]);
      managed = app.state.mount != null;
      stateDir = statePath name;
      unit = raw.unitConfig or { };
      service = raw.serviceConfig or { };
      prepareState = pkgs.writeShellScript "${name}-prepare-state" ''
        dir=${lib.escapeShellArg stateDir}
        if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; }; then
          echo "Expected a real directory at $dir" >&2
          exit 1
        fi
        if [ ! -d "$dir" ]; then
          ${pkgs.coreutils}/bin/install -d -m 0700 \
            -o ${lib.escapeShellArg app.state.owner} -g ${lib.escapeShellArg app.state.group} -- "$dir"
        fi
      '';
    in raw // {
      unitConfig = unit // lib.optionalAttrs managed {
        RequiresMountsFor = lib.concatStringsSep " " (lib.toList (unit.RequiresMountsFor or [ ]) ++ [ stateDir ]);
      };
      containerConfig = cc // {
        pull = cc.pull or (mkDefault "missing");
        noNewPrivileges = cc.noNewPrivileges or (mkDefault true);
        networks = map (net: if builtins.hasAttr net bridges then
          config.virtualisation.quadlet.networks.${net}.ref else net) nets;
        networkAliases = lib.unique ((cc.networkAliases or [ ]) ++ lib.optional onBridge name);
      } // lib.optionalAttrs managed {
        volumes = (cc.volumes or [ ]) ++ [ "${stateDir}:${app.state.mount}:rw,nocopy" ];
      } // {
        publishPorts = (cc.publishPorts or [ ]) ++ lib.optional (app.proxy.port != null && onBridge)
          "127.0.0.1:${toString (backendPort name app)}:${toString app.proxy.port}/tcp";
      };
      serviceConfig = {
        Restart = mkDefault "on-failure";
        RestartSec = mkDefault "10s";
        TimeoutStartSec = mkDefault "15min";
      } // service // lib.optionalAttrs managed {
        ExecStartPre = [ "${prepareState}" ] ++ lib.toList (service.ExecStartPre or [ ]);
      };
    };
in
{
  options.machineBase.containers = {
    enable = lib.mkEnableOption "rootful Quadlet apps with optional Caddy ingress";
    uplink = mkOption {
      type = types.strMatching "[A-Za-z0-9_.-]{1,15}";
      default = "eth0";
      description = "Guest interface through which container bridges may initiate forwarded connections.";
    };
    reservedTCPPorts = mkOption {
      type = types.listOf (types.ints.between 1 65535);
      default = [ ];
      description = "Additional TCP listener ports reserved by guest services. Managed app backends and publications may not use them.";
    };
    backup = {
      repositoryBase = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Base Restic repository location; the app name is appended. Override repository in app backup settings if needed.";
      };
      defaults = mkOption {
        type = types.deferredModule;
        default = { };
        description = "Restic job module imported for every app; use mkDefault for overridable settings.";
      };
    };
    networks = mkOption {
      type = types.attrsOf (types.submodule { });
      default = { };
      description = "Named shared Podman bridges with DNS aliases and outbound connectivity.";
    };
    apps = mkOption {
      default = { };
      type = types.attrsOf (types.submodule {
        options = {
          quadlet = mkOption {
            type = types.attrsOf types.anything;
            description = "Native quadlet-nix container object. Network names may reference declared shared bridges, or be host or none.";
          };
          backup = {
            enable = lib.mkEnableOption "a Restic backup for this app";
            enableSqlite = lib.mkEnableOption "online SQLite copies instead of live databases and their sidecars";
            sqliteDatabases = mkOption {
              type = types.listOf types.str;
              default = [ "**/*.db" "**/*.sqlite3" ];
              example = [ "db.sqlite3" "indexer/*.db" "collections/**/tasks?.sqlite3" ];
              description = ''
                SQLite database paths or shell-style globs relative to managed state.
                Use ** to recurse. When enableSqlite is set, back up checked online
                sibling copies named <stem>-backup<extension> instead of the matched live
                databases and their sidecars. Literal paths must exist; globs may
                individually be unmatched, but at least one database must match.
              '';
            };
            settings = mkOption {
              type = types.deferredModule;
              default = { };
              description = "Native services.restic.backups job settings for this app.";
            };
          };
          state = {
            mount = mkOption {
              type = types.nullOr (types.strMatching "/[^:[:space:]]+");
              default = null;
              description = "Container path for managed /var/lib/<app> state, or null to leave state unmanaged.";
            };
            owner = mkOption {
              type = types.str;
              default = "root";
              description = "Host user name or numeric UID for new state directories only.";
            };
            group = mkOption {
              type = types.str;
              default = "root";
              description = "Host group name or numeric GID for new state directories only.";
            };
          };
          proxy = {
            name = mkOption {
              type = types.nullOr (types.strMatching labelPattern);
              default = null;
              description = "DNS label override; does not change the app name or private network alias.";
            };
            port = mkOption {
              type = types.nullOr types.port;
              default = null;
              description = "App HTTP port for Caddy, or null to disable its route. Host-networked apps must bind loopback themselves.";
            };
          };
        };
      });
      description = "Apps with optional Caddy routes.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      { assertion = cfg.backup.repositoryBase == null || (cfg.backup.repositoryBase != "" && cfg.backup.repositoryBase != "/");
        message = "machineBase.containers.backup.repositoryBase must be a nonempty repository prefix, not /; use app backup settings for a complete repository."; }
      { assertion = lib.all isLabel (lib.attrNames cfg.apps);
        message = "Quadlet app names must be lowercase DNS labels."; }
      { assertion = lib.all (name: isLabel name && !(lib.hasPrefix "private-" name)
          && !(builtins.elem name [ "host" "none" ])) (lib.attrNames cfg.networks);
        message = "Shared network names must be lowercase DNS labels, excluding host, none and private-* (reserved)."; }
      { assertion = lib.length (lib.unique (map bridge (lib.attrNames bridges))) == lib.length (lib.attrNames bridges);
        message = "Generated bridge interface names collide; rename one network or app."; }
      { assertion = lib.length (lib.unique appTcpPorts) == lib.length appTcpPorts;
        message = "Managed app TCP ports collide; change a published port, host-mode port or app key."; }
      { assertion = lib.intersectLists reservedTcpPorts appTcpPorts == [ ];
        message = "Managed app TCP ports collide with reserved listener ports (Caddy, SSH or reservedTCPPorts)."; }
      { assertion = lib.length (lib.unique routeLabels) == lib.length routeLabels;
        message = "Caddy app hostnames must be distinct."; }
    ] ++ lib.mapAttrsToList (name: _: let job = config.services.restic.backups.${backupName name}; in {
      assertion = (job.paths != null && job.paths != [ ]) || job.dynamicFilesFrom != null || job.command != [ ];
      message = "App ${name}: backup requires paths, dynamicFilesFrom, or command; configure backup.settings if there is no managed state.";
    }) backedUp ++ lib.mapAttrsToList (name: app: {
      assertion = !app.backup.enableSqlite || (app.backup.enable && app.state.mount != null
        && app.backup.sqliteDatabases != [ ] && config.services.restic.backups.${backupName name}.command == [ ]
        && config.services.restic.backups.${backupName name}.paths != null
        && builtins.elem (statePath name) config.services.restic.backups.${backupName name}.paths);
      message = "App ${name}: enableSqlite requires backup.enable, managed state in backup paths, and database patterns (not command mode).";
    }) cfg.apps ++ lib.concatLists (lib.mapAttrsToList (name: app:
      let
        nets = app.quadlet.containerConfig.networks or [ ];
        special = builtins.elem nets [ [ "host" ] [ "none" ] ];
      in [
        { assertion = special || (lib.all (net: builtins.hasAttr net cfg.networks) nets && lib.unique nets == nets);
          message = "App ${name}: use declared shared networks, [\"host\"], or [\"none\"] (not mixed)."; }
        { assertion = lib.all validPublish (publications app) && (!special || publications app == [ ]);
          message = "App ${name}: publishPorts requires bridge mode and explicit IPv4:hostPort:containerPort[/protocol] mappings."; }
        { assertion = app.proxy.port != 0 && (app.proxy.port == null || nets != [ "none" ]);
          message = "App ${name}: a Caddy route requires a nonzero port and a network other than none."; }
        { assertion = (app.quadlet.rawConfig or null) == null;
          message = "App ${name}: use structured Quadlet settings here; rawConfig bypasses managed networking and state."; }
      ]) cfg.apps);

    services.restic.backups = lib.mapAttrs' (name: app:
      lib.nameValuePair (backupName name) (backupJob name app)) backedUp;

    # ExecStopPost cleans up sibling copies even when preparation or Restic fails.
    # The private runtime directory holds only path lists and cleanup metadata.
    systemd.services = lib.mapAttrs' (name: app: lib.nameValuePair "restic-backups-${backupName name}" {
      unitConfig.RequiresMountsFor = statePath name;
      serviceConfig = {
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = false;
      };
      preStart = lib.mkBefore ''
        ${sqliteBackup} ${lib.escapeShellArgs
          ([ (statePath name) "${backupRuntime name}/sqlite" ] ++ app.backup.sqliteDatabases)}
      '';
      postStop = lib.mkAfter ''
        ${sqliteBackup} --cleanup ${lib.escapeShellArg "${backupRuntime name}/sqlite"}
      '';
    }) (lib.filterAttrs (_: app: app.backup.enableSqlite) backedUp);

    networking.nftables.enable = true;
    networking.firewall = {
      filterForward = true;
      extraForwardRules = forwardRules;
      # Aardvark listens on the shared bridge gateway, not on the LAN.
      interfaces = lib.mapAttrs' (name: _: lib.nameValuePair (bridge name) {
        allowedTCPPorts = [ 53 ];
        allowedUDPPorts = [ 53 ];
      }) cfg.networks;
    };
    virtualisation.podman = {
      extraRuntimes = mkDefault [ ];
      dns.openFirewall = mkDefault false;
    };
    virtualisation.containers.containersConf.settings.network.firewall_driver = "nftables";
    systemd.sockets.podman.wantedBy = lib.mkForce [ ];
    systemd.user.sockets.podman.wantedBy = lib.mkForce [ ];

    virtualisation.quadlet = {
      containers = lib.mapAttrs mkContainer cfg.apps;
      networks = lib.mapAttrs (name: shared: {
        autoStart = false;
        networkConfig = {
          driver = "bridge";
          interfaceName = bridge name;
          disableDns = !shared;
          options.isolate = "strict";
        };
        serviceConfig.ExecStop = "";
      }) bridges;
    };

    machineBase.ingress.routes = lib.mkMerge (lib.mapAttrsToList (name: app: {
      ${routeLabel name app} = backendPort name app;
    }) proxied);
  };
}
