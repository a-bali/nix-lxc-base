{ config, lib, pkgs, ... }:
let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.machineBase.containers;
  podmanExporter = config.services.prometheus.exporters.podman;
  labelPattern = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
  isLabel = name: builtins.match labelPattern name != null;
  isHostname = host: lib.all isLabel (lib.splitString "." host) && builtins.stringLength host <= 253;
  aliasType = (import ../lib/ingress-alias.nix { inherit lib; }).type;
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
  canonicalApps = lib.filterAttrs (_: app: app.proxy.canonicalHost != null) proxied;
  backedUp = lib.filterAttrs (_: app: app.backup.enable) cfg.apps;
  postgresApps = lib.filterAttrs (_: app: app.postgresql.enable) cfg.apps;
  postgresBackups = lib.filterAttrs (_: app: app.backup.enablePostgres) backedUp;
  postgresNames = lib.mapAttrsToList (_: app: app.postgresql.name) postgresApps;
  postgresStageRoot = "/var/lib/machine-base-postgres-backups";
  postgresStage = name: "${postgresStageRoot}/${backupName name}";
  backupName = name: "app-${name}";
  statePath = name: cfg.apps.${name}.state.hostPath;
  stateRelativePath = types.addCheck (types.strMatching "[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*")
    (path: lib.all (part: part != "." && part != "..") (lib.splitString "/" path));
  backupRuntime = name: "/run/restic-backups-${backupName name}";
  sqliteBackup = "${pkgs.python3}/bin/python3 ${./sqlite-backup.py}";
  postgresBackup = "${pkgs.bash}/bin/bash ${./postgres-backup.sh}";
  backupJob = name: app: { ... }: {
    imports = [ cfg.backup.defaults app.backup.settings ];
    repository = mkIf (cfg.backup.repositoryBase != null)
      (mkDefault "${lib.removeSuffix "/" cfg.backup.repositoryBase}/${name}");
    paths = mkIf (app.state.mount != null) (mkDefault [ (statePath name) ]);
    # Keep generated file lists alongside app-provided Restic flags.
    extraBackupArgs = lib.optionals app.backup.enableSqlite [
      "--exclude-file=${backupRuntime name}/sqlite/excludes"
    ] ++ lib.optionals app.backup.enablePostgres [
      "--files-from-verbatim=${backupRuntime name}/postgres-includes"
    ];
  };
  backendPort = name: app: if isHost app then app.proxy.port else
    20000 + lib.mod (lib.fromHexString (shortHash name)) 20000;
  routeLabel = name: app: if app.proxy.name == null then name else app.proxy.name;
  routeLabels = lib.mapAttrsToList routeLabel proxied;
  secretVolumes = app:
    lib.mapAttrsToList (secret: spec:
      "${config.sops.secrets.${secret}.path}:${spec.path}:ro") app.secretFiles;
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
  reservedTcpPorts = lib.unique ([ 80 443 ] ++ config.services.openssh.ports ++ cfg.reservedTCPPorts
    ++ lib.optional podmanExporter.enable podmanExporter.port);
  forwardRules = lib.concatStrings (lib.mapAttrsToList (name: shared: ''
    iifname "${bridge name}" oifname "${cfg.uplink}" accept
    ${lib.optionalString shared ''iifname "${bridge name}" oifname "${bridge name}" accept''}
  '') bridges);
  # Extend native Quadlet definitions with managed state, networking, and secrets.
  mkContainer = name: app:
    let
      raw = app.quadlet;
      cc = raw.containerConfig or { };
      nets = appNetworks name app;
      onBridge = !(builtins.elem nets [ [ "host" ] [ "none" ] ]);
      managed = app.state.mount != null;
      stateDir = statePath name;
      mounts = secretVolumes app;
      unit = raw.unitConfig or { };
      stateCondition = key: paths: lib.optionalAttrs (paths != [ ]) {
        ${key} = lib.toList (unit.${key} or [ ]) ++ map (path: "${stateDir}/${path}") paths;
      };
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
      } // stateCondition "ConditionPathExists" app.state.requiredFiles
        // stateCondition "ConditionPathIsDirectory" app.state.requiredDirectories;
      containerConfig = cc // {
        pull = cc.pull or (mkDefault "missing");
        noNewPrivileges = cc.noNewPrivileges or (mkDefault true);
        readOnly = cc.readOnly or (mkDefault true);
        dropCapabilities = cc.dropCapabilities or (mkDefault [ "ALL" ]);
        networks = map (net: if builtins.hasAttr net bridges then
          config.virtualisation.quadlet.networks.${net}.ref else net) nets;
        networkAliases = lib.unique ((cc.networkAliases or [ ]) ++ lib.optional onBridge name);
      } // lib.optionalAttrs (managed || mounts != [ ]) {
        volumes = (cc.volumes or [ ]) ++ mounts
          ++ lib.optional managed "${stateDir}:${app.state.mount}:rw,nocopy";
      } // lib.optionalAttrs (app.environmentSecrets != { }) {
        environmentFiles = (cc.environmentFiles or [ ])
          ++ [ config.sops.templates."${name}-env".path ];
      } // {
        publishPorts = (cc.publishPorts or [ ]) ++ lib.optional (app.proxy.port != null && onBridge)
          "127.0.0.1:${toString (backendPort name app)}:${toString app.proxy.port}/tcp";
      };
      serviceConfig = {
        Restart = mkDefault (if (service.Type or "") == "oneshot" then "no" else "always");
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
    imagePrune.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Weekly cleanup of unused local Podman images created more than seven days ago.";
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
      type = types.attrsOf (types.submodule ({ name, ... }: {
        options = {
          quadlet = mkOption {
            type = types.attrsOf types.anything;
            default = { };
            description = ''
              Native quadlet-nix container object. Supported top-level keys are
              autoStart, containerConfig, quadletConfig, serviceConfig, and
              unitConfig; nested settings follow quadlet-nix's container schema.
              Assign the object as a whole. Network names may reference declared
              shared bridges, or be host or none. rawConfig is rejected because
              it bypasses managed networking and state.
            '';
          };
          postgresql = {
            enable = lib.mkEnableOption "a database and owner role on the guest's native PostgreSQL instance";
            name = mkOption {
              type = types.strMatching "[a-z_][a-z0-9_-]{0,62}";
              default = name;
              description = "Name shared by the PostgreSQL database and its owner role; override if the app key is not a suitable SQL identifier.";
            };
          };
          backup = {
            enable = lib.mkEnableOption "a Restic backup for this app";
            enablePostgres = lib.mkEnableOption "a native PostgreSQL dump alongside this app's managed state";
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
              description = ''
                Native services.restic.backups job settings for this app.
                Machine defaults, generated repository, and managed paths use
                mkDefault so app settings may replace them. The generated SQLite
                exclude argument is added at normal priority, so additions to
                extraBackupArgs are appended alongside it; avoid mkForce on
                extraBackupArgs unless intentionally replacing it.
              '';
            };
          };
          state = {
            mount = mkOption {
              type = types.nullOr (types.strMatching "/[^:[:space:]]+");
              default = null;
              description = "Container path for managed state, or null to leave state unmanaged.";
            };
            hostPath = mkOption {
              type = types.strMatching "(/[A-Za-z0-9._-]+)+";
              default = "/var/lib/apps/${name}";
              description = "Host directory for managed state. Override independently of the app, unit, and backup names.";
            };
            requiredFiles = mkOption {
              type = types.listOf stateRelativePath;
              default = [ ];
              example = [ "db.json" "credentials/secret" ];
              description = "Paths relative to the managed host directory that must exist for the unit to start (ConditionPathExists).";
            };
            requiredDirectories = mkOption {
              type = types.listOf stateRelativePath;
              default = [ ];
              example = [ "rec" ];
              description = "Paths relative to the managed host directory that must be directories for the unit to start (ConditionPathIsDirectory).";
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
          environmentSecrets = mkOption {
            type = types.attrsOf types.str;
            default = { };
            description = ''
              Map of container environment variable names to top-level SOPS keys.
              The module declares each secret, renders the <app>-env template with
              mode 0400, appends it to containerConfig.environmentFiles, and adds
              the app service to the secret and template restartUnits. Secret
              permissions may still be set directly under sops.secrets.<key>.
            '';
          };
          secretFiles = mkOption {
            type = types.attrsOf (types.submodule ({ config, ... }: {
              options = {
                path = mkOption {
                  type = types.strMatching "/[^:[:space:]]+";
                  default = "/run/${config._module.args.name}";
                  description = "Container path for the read-only mounted secret file.";
                };
                owner = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "SOPS file owner; passed to sops.secrets.<name>.owner when set.";
                };
                group = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "SOPS file group; passed to sops.secrets.<name>.group when set.";
                };
                uid = mkOption {
                  type = types.nullOr types.int;
                  default = null;
                  description = "SOPS file numeric UID; passed to sops.secrets.<name>.uid when set.";
                };
                gid = mkOption {
                  type = types.nullOr types.int;
                  default = null;
                  description = "SOPS file numeric GID; passed to sops.secrets.<name>.gid when set.";
                };
                mode = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "SOPS file mode; passed to sops.secrets.<name>.mode when set.";
                };
              };
            }));
            default = { };
            description = ''
              SOPS secrets mounted read-only into the container, keyed by top-level
              SOPS key. Each entry's path defaults to /run/<secret>. The module
              declares sops.secrets.<secret>, mounts its runtime file at path:ro,
              and adds the app service to its restartUnits. Optional permission
              fields are passed to sops.secrets when set. Reference the mounted
              file path through containerConfig.environments where needed.
            '';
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
            aliases = mkOption {
              type = types.listOf aliasType;
              default = [ ];
              description = ''
                Additional Caddy hostnames for this app's proxy route. Each entry
                is a hostname string or an attrset with host, mode (copy, proxy,
                or redirect), and extraConfig. Requires proxy.port.
              '';
            };
            canonicalHost = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = ''
                Canonical public hostname for this route. When set, the primary
                <route>.<machineBase.ingress.domain> host 308-redirects here
                and this host reverse-proxies to the backend (like an alias
                with mode = "proxy"), replacing a manual Caddy redirect plus
                alias. Requires proxy.port and a non-empty ingress domain.
              '';
            };
            canonicalExtraConfig = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = ''
                Explicit Caddy extraConfig for canonicalHost; overrides the
                generated reverse_proxy for it. The primary host still
                redirects to canonicalHost.
              '';
            };
          };
        };
      }));
      description = "Apps with optional Caddy routes.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      { assertion = cfg.backup.repositoryBase == null || (cfg.backup.repositoryBase != "" && cfg.backup.repositoryBase != "/");
        message = "machineBase.containers.backup.repositoryBase must be a nonempty repository prefix, not /; use app backup settings for a complete repository."; }
      { assertion = lib.all isLabel (lib.attrNames cfg.apps);
        message = "Quadlet app names must be lowercase DNS labels."; }
      { assertion = postgresApps == { } || config.services.postgresql.enable;
        message = "App PostgreSQL databases require services.postgresql.enable on the guest."; }
      { assertion = lib.unique postgresNames == postgresNames && lib.all (name:
          !(lib.hasPrefix "pg_" name) && !(builtins.elem name [ "postgres" "template0" "template1" "public" ])) postgresNames;
        message = "App PostgreSQL database and role names must be distinct and cannot use reserved names."; }
      { assertion = postgresBackups == { } || lib.all (app:
          let path = app.state.hostPath; in app.state.mount == null || (
            path != postgresStageRoot && !(lib.hasPrefix "${path}/" postgresStageRoot)
            && !(lib.hasPrefix "${postgresStageRoot}/" path))) (lib.attrValues cfg.apps);
        message = "Managed app state must not overlap the private PostgreSQL backup staging directory."; }
      { assertion = let
          paths = lib.mapAttrsToList (name: _: statePath name)
            (lib.filterAttrs (_: app: app.state.mount != null) cfg.apps);
        in lib.unique paths == paths && lib.all (path:
          !(builtins.elem "." (lib.splitString "/" path))
          && !(builtins.elem ".." (lib.splitString "/" path))) paths;
        message = "Managed state host paths must be distinct and must not contain . or .. segments."; }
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
    }) cfg.apps ++ lib.mapAttrsToList (name: app: {
      assertion = !app.backup.enablePostgres || (app.backup.enable && app.postgresql.enable
        && app.state.mount != null && (let job = config.services.restic.backups.${backupName name}; in
          job.user == "root" && job.command == [ ] && job.paths != null
          && builtins.elem (statePath name) job.paths));
      message = "App ${name}: enablePostgres requires backup.enable, postgresql.enable, a root Restic file job, and managed state in its backup paths.";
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
        { assertion = app.state.mount != null || (app.state.requiredFiles == [ ] && app.state.requiredDirectories == [ ]);
          message = "App ${name}: state.requiredFiles and state.requiredDirectories require state.mount."; }
        { assertion = app.proxy.aliases == [ ] || app.proxy.port != null;
          message = "App ${name}: proxy.aliases requires proxy.port."; }
        { assertion = app.proxy.canonicalHost == null
            || (app.proxy.port != null && config.machineBase.ingress.domain != ""
              && isHostname app.proxy.canonicalHost
              && app.proxy.canonicalHost != "${routeLabel name app}.${config.machineBase.ingress.domain}"
              && !(builtins.elem app.proxy.canonicalHost (map (a: a.host) app.proxy.aliases)));
          message = "App ${name}: proxy.canonicalHost requires proxy.port, a non-empty ingress domain, and a valid hostname distinct from the primary host and proxy.aliases."; }
        { assertion = lib.all (env: builtins.match "[A-Za-z_][A-Za-z0-9_]*" env != null)
            (lib.attrNames app.environmentSecrets);
          message = "App ${name}: environmentSecrets keys must be valid environment variable names."; }
        { assertion =
            let
              q = app.quadlet;
              autoStart = q.autoStart or true;
            in
            lib.all (key: builtins.isAttrs (q.${key} or { }))
              [ "containerConfig" "unitConfig" "serviceConfig" "quadletConfig" ]
            && (builtins.isBool autoStart || builtins.isString autoStart);
          message = "App ${name}: quadlet must use attrset containerConfig/unitConfig/serviceConfig/quadletConfig and bool or string autoStart."; }
      ]) cfg.apps);

    systemd.tmpfiles.rules = [ "d /var/lib/apps 0755 root root -" ]
      ++ lib.optional (postgresBackups != { }) "d ${postgresStageRoot} 0700 root root -";

    services.postgresql = mkIf (postgresApps != { }) {
      ensureDatabases = postgresNames;
      ensureUsers = map (name: { inherit name; ensureDBOwnership = true; }) postgresNames;
    };

    services.restic.backups = lib.mapAttrs' (name: app:
      lib.nameValuePair (backupName name) (backupJob name app)) backedUp;

    # ExecStopPost runs even when preparation or Restic fails. Keep generated
    # cleanup separate from app cleanup so an error in one doesn't prevent the other.
    systemd.services = lib.mkMerge [
      (lib.mapAttrs' (name: app: lib.nameValuePair "restic-backups-${backupName name}" {
        unitConfig.RequiresMountsFor = [ (statePath name) ];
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
      }) (lib.filterAttrs (_: app: app.backup.enableSqlite) backedUp))
      (lib.mapAttrs' (name: app: lib.nameValuePair "restic-backups-${backupName name}" {
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        unitConfig.RequiresMountsFor = [ postgresStageRoot ] ++ lib.optional (!app.backup.enableSqlite) (statePath name);
        path = [ pkgs.coreutils pkgs.util-linux ];
        serviceConfig = {
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = false;
          ExecStopPost = lib.mkBefore [
            "${postgresBackup} cleanup ${lib.escapeShellArgs [ (postgresStage name) (backupRuntime name) ]}"
          ];
        };
        preStart = lib.mkBefore ''
          ${postgresBackup} prepare ${lib.escapeShellArgs [
            (postgresStage name) (backupRuntime name) (statePath name) app.postgresql.name
            "/run/postgresql" (toString config.services.postgresql.settings.port)
            "${config.services.postgresql.finalPackage}/bin/pg_dump"
          ]}
        '';
      }) postgresBackups)
      {
        prometheus-podman-exporter = mkIf podmanExporter.enable {
          requires = [ "podman.socket" ];
          after = [ "podman.socket" ];
          # The socket is root-equivalent; only the exporter needs access.
          serviceConfig.SupplementaryGroups = lib.mkForce [ ];
        };
        machine-base-podman-image-prune = mkIf (cfg.imagePrune.enable && config.virtualisation.podman.enable) {
          description = "Prune unused Podman images older than seven days";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe config.virtualisation.podman.package} image prune --all --force --filter until=168h";
          };
        };
      }
    ];
    systemd.timers.machine-base-podman-image-prune = mkIf (cfg.imagePrune.enable && config.virtualisation.podman.enable) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "weekly";
        Persistent = true;
      };
    };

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
    services.prometheus.exporters.podman = {
      enable = mkDefault true;
      collector.enhanceMetrics = mkDefault true;
      openFirewall = mkDefault true;
      # o11y scrapes over its private metrics bridge; other guests allow o11y only.
      firewallRules = mkDefault (if cfg.networks ? metrics then ''
        iifname "${bridge "metrics"}" tcp dport ${toString podmanExporter.port} accept comment "podman-exporter"
      '' else ''
        iifname "${cfg.uplink}" ip saddr 10.10.10.80 tcp dport ${toString podmanExporter.port} accept comment "podman-exporter"
      '');
    };
    systemd.sockets.podman = {
      wantedBy = lib.mkForce (lib.optional podmanExporter.enable "sockets.target");
      socketConfig.SocketGroup = mkIf podmanExporter.enable (lib.mkForce podmanExporter.group);
    };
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

    machineBase.ingress.aliases = lib.concatLists (lib.mapAttrsToList (name: app:
      map (alias: alias // { route = routeLabel name app; }) app.proxy.aliases) proxied)
      ++ lib.mapAttrsToList (name: app: {
        host = app.proxy.canonicalHost;
        mode = "proxy";
        extraConfig = app.proxy.canonicalExtraConfig;
        route = routeLabel name app;
      }) canonicalApps;

    # Primary hosts of canonical routes redirect to the canonical hostname;
    # the canonical hostname itself reaches the backend via the generated alias.
    services.caddy.virtualHosts = lib.mapAttrs' (name: app:
      lib.nameValuePair "${routeLabel name app}.${config.machineBase.ingress.domain}" {
        extraConfig = lib.mkForce "redir https://${app.proxy.canonicalHost}{uri} 308\n";
      }) canonicalApps;

    sops.secrets = lib.mkMerge (lib.concatLists (lib.mapAttrsToList (name: app:
      let
        service = [ "${name}.service" ];
        envSecrets = lib.unique (lib.attrValues app.environmentSecrets);
        envDefs = map (secret: {
          ${secret}.restartUnits = service;
        }) envSecrets;
        fileDefs = lib.mapAttrsToList (secret: spec: {
          ${secret} = {
            restartUnits = service;
          } // lib.optionalAttrs (spec.owner != null) { inherit (spec) owner; }
            // lib.optionalAttrs (spec.group != null) { inherit (spec) group; }
            // lib.optionalAttrs (spec.uid != null) { inherit (spec) uid; }
            // lib.optionalAttrs (spec.gid != null) { inherit (spec) gid; }
            // lib.optionalAttrs (spec.mode != null) { inherit (spec) mode; };
        }) app.secretFiles;
      in envDefs ++ fileDefs) cfg.apps));

    sops.templates = lib.mkMerge (lib.mapAttrsToList (name: app:
      lib.optionalAttrs (app.environmentSecrets != { }) {
        "${name}-env" = {
          mode = "0400";
          content = lib.concatStrings (lib.mapAttrsToList
            (env: secret: "${env}=${config.sops.placeholder.${secret}}\n")
            app.environmentSecrets);
          restartUnits = [ "${name}.service" ];
        };
      }) cfg.apps);
  };
}
