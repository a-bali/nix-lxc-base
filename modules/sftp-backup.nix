{ config, lib, ... }:
let
  cfg = config.machineBase.containers.backup;
  sftp = cfg.sftp;
  inherit (lib) mkDefault mkIf mkOption types;
  safeName = "[A-Za-z0-9._-]+";
in
{
  options.machineBase.containers.backup.sftp = {
    enable = lib.mkEnableOption ''
      SFTP Restic backup defaults under machineBase.containers.backup, derived
      from user, host and schedule. Each opted-in app gets the repository
      sftp:<user>@<host>:<repoPath>/<app> unless overridden in backup.settings
    '';
    user = mkOption {
      type = types.str;
      description = "SFTP-only backup account on the backup host (e.g. backup-core).";
    };
    host = mkOption {
      type = types.str;
      default = "nas";
      description = "Backup host name or address used in the repository and passed to ssh as the knownHosts key name.";
    };
    repoPath = mkOption {
      type = types.str;
      default = "/repo";
      description = "Repository base path on the backup host, as seen inside its SFTP chroot.";
    };
    onCalendar = mkOption {
      type = types.str;
      default = "*-*-* 04:00:00 UTC";
      description = "systemd OnCalendar for every app backup job unless overridden per app.";
    };
    randomizedDelay = mkOption {
      type = types.str;
      default = "1h";
      description = "RandomizedDelaySec applied to every app backup timer, spreading the jobs around onCalendar.";
    };
    hostKey = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Verified SSH host public key for host; sets programs.ssh.knownHosts.<host>.publicKey. Leave null and manage knownHosts in the guest instead.";
    };
  };

  config = mkIf sftp.enable {
    assertions = [
      {
        assertion = config.machineBase.containers.enable;
        message = "machineBase.containers.backup.sftp requires machineBase.containers.enable.";
      }
      {
        assertion = builtins.match safeName sftp.user != null
          && builtins.match safeName sftp.host != null
          && builtins.match "[A-Za-z0-9._/-]+" sftp.repoPath != null;
        message = "SFTP backup user and host must be plain names ([A-Za-z0-9._-]); repoPath may contain only [A-Za-z0-9._/-] (they are interpolated into the ssh sftp.command).";
      }
    ];

    sops.secrets.restic_password.mode = mkDefault "0400";
    sops.secrets.restic_sftp_key.mode = mkDefault "0400";

    programs.ssh.knownHosts = lib.optionalAttrs (sftp.hostKey != null) {
      ${sftp.host}.publicKey = sftp.hostKey;
    };

    machineBase.containers.backup = {
      repositoryBase = mkDefault "sftp:${sftp.user}@${sftp.host}:${sftp.repoPath}";
      defaults = {
        passwordFile = mkDefault config.sops.secrets.restic_password.path;
        initialize = mkDefault true;
        timerConfig = {
          OnCalendar = mkDefault sftp.onCalendar;
          Persistent = mkDefault true;
          RandomizedDelaySec = mkDefault sftp.randomizedDelay;
        };
        pruneOpts = mkDefault [ "--keep-daily 7" "--keep-weekly 4" "--keep-monthly 12" ];
        extraOptions = mkDefault [
          "sftp.command='ssh -i ${config.sops.secrets.restic_sftp_key.path} -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes ${sftp.user}@${sftp.host} -s sftp'"
        ];
      };
    };
  };
}
