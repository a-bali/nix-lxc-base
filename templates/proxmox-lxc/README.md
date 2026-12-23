# Proxmox LXC guest

This checkout defines one NixOS guest. The bootstrap image starts with SSH public-key access for `bali`. After the CT is running, deploy new generations in place; you don’t need to rebuild or re-upload the image.

> **Before building or encrypting secrets:** If you’re not the baseline maintainer, replace `keys/bali.pub` with your own SSH login public key and replace the age recovery recipient in `.sops.yaml` with your own. The bundled public keys belong to the maintainer. Guest evaluation still requires access to the private `my-home` input pinned by the baseline, or a compatible fork. The template defaults to `home = false`, so the shared Home Manager modules are not evaluated; set `home = true` to import them when available.

## 1. Build the bootstrap image

From this checkout, review `name`, `stateVersion`, `home`, and the `machine-base` input in `flake.nix`. Confirm that `keys/bali.pub` matches the login key you intend to use. Leave `passwordAuth = false` for a new guest. If the checkout uses Git, add `flake.nix`, `keys/bali.pub`, and any other Nix source files to Git before building so Nix can see them.

Run `nix flake lock` and keep `flake.lock` with this guest. On x86_64 Linux, build the image with:

```sh
nix build .#packages.x86_64-linux.image
ls result/tarball/
```

From the Mac with the existing OrbStack builder, build remotely and copy the tarball back instead (Bash syntax):

```sh
builder='ssh-ng://nix-builder@orb?remote-program=sudo%20-n%20/nix/var/nix/profiles/default/bin/nix-daemon'
image=$(nix build --eval-store auto --store "$builder" --no-link --print-out-paths \
  .#packages.x86_64-linux.image) &&
mkdir -p artifacts &&
scp "nix-builder@orb:$image/tarball/nixos-*-x86_64-linux.tar.xz" artifacts/
```

The bootstrap image is for a **fresh CT**, not for restoring an enrolled guest. Its password option stays disabled even if the deployable configuration later enables it. The bootstrap login shell is Bash; the full configuration defaults to Fish. This prevents Fish from creating a starter `~/.config/fish/config.fish` before the first Home Manager deployment.

## 2. Create and boot the CT on Proxmox

Upload `nixos-<guest>-x86_64-linux.tar.xz` to the node’s **CT Templates** storage. From a Proxmox root shell, check the storage names (`pvesm status`) and adjust the example for your guest and network. This uses a privileged CT, the existing `vmbr0` bridge on VLAN 10, and `local-lvm` for the root disk. The DHCP example assumes a DHCP server already serves that VLAN; it does not create a bridge or a DHCP server.

```sh
GUEST=my-guest  # Match name in flake.nix and the uploaded filename.
CT=$(pvesh get /cluster/nextid)
printf 'Creating CT %s (%s)\n' "$CT" "$GUEST"
pct create "$CT" "local:vztmpl/nixos-$GUEST-x86_64-linux.tar.xz" \
  --ostype nixos --arch amd64 --hostname "$GUEST" \
  --unprivileged 0 --features nesting=1 \
  --net0 name=eth0,bridge=vmbr0,tag=10,ip=dhcp \
  --nameserver 10.10.10.1 --searchdomain lan \
  --rootfs local-lvm:4 --cores 2 --memory 1024 &&
printf '%s\n' 'lxc.mount.entry: tmpfs run tmpfs rw,nosuid,nodev,mode=0755,create=dir 0 0' \
  >> "/etc/pve/lxc/$CT.conf" && pct start "$CT"
```

### Use a fixed IPv4 address instead

Allocate an unused address outside the DHCP server’s dynamic pool, or have the network administrator reserve it so it cannot be leased to another device. Replace the `--net0` line in `pct create` with this line, substituting your allocated address, prefix length, and gateway:

```sh
--net0 name=eth0,bridge=vmbr0,tag=10,ip=10.10.10.200/24,gw=10.10.10.1
```

`10.10.10.200` is an example, not a confirmed free address. Keep `--nameserver` and `--searchdomain` set to the DNS settings for your network. Proxmox writes the static configuration for `systemd-networkd`; do not also set the address in `flake.nix`.

For an **existing CT**, use **CT → Network → eth0 → Edit** in Proxmox to set **IPv4/CIDR** and **Gateway (IPv4)**. Keep the existing bridge, VLAN, and MAC address. Make the change from the Proxmox UI or node shell, not over guest SSH, then shut down and start the CT so Proxmox regenerates the guest configuration. Update `deployHost` to the new address once verified. If you prefer a fixed address assigned by DHCP instead, keep `ip=dhcp` and bind the CT’s MAC address to a reserved lease on your DHCP server.

### Verify networking and SSH

Use `ostype=nixos`, not `unmanaged`: the baseline expects Proxmox to populate hostname and network configuration. After boot, check the guest address and default route, and get the public host key from the trusted node shell:

```sh
pct exec "$CT" -- /run/current-system/sw/bin/ip -brief address
pct exec "$CT" -- /run/current-system/sw/bin/ip -4 route show default
pct exec "$CT" -- /run/current-system/sw/bin/cat /etc/ssh/ssh_host_ed25519_key.pub
```

Verify the guest’s SSH host key against that public key before accepting it. Log in as `bali` with your login key and check `hostname`, `networkctl status eth0`, `systemctl --failed`, and `systemctl list-timers nix-gc.timer`. Reboot and repeat the checks. If SSH or networking fails, `pct enter "$CT"` from the Proxmox root shell gives you a recovery shell on the running CT without guest credentials.

## 3. Deploy new generations

Run these commands from the guest checkout. Replace `test` with `name` from `flake.nix` and `GUEST` with the CT’s IP or SSH hostname. For deploy-rs, set `deployHost` in `flake.nix` to that address. The CT’s name does not create a DNS record.

| Command | What it does |
| --- | --- |
| `nix run .#deploy-rs -- .#test` | Builds on the CT and activates a persistent generation, with deploy-rs activation confirmation and rollback. |
| `nix run .#deploy-builder -- test bali@GUEST test` | Builds on OrbStack, copies the closure to the CT, and activates temporarily without changing the boot default. |
| `nix run .#deploy-builder -- test bali@GUEST switch` | Builds on OrbStack and makes the new generation the boot default. This path does not provide deploy-rs’s automatic rollback. |

The builder takes its SSH destination from the command line, not `deployHost`. It uses your installed Bash, Nix, and SSH, and expects trusted host keys and noninteractive sudo on both endpoints. Override `BUILDER_STORE` if your builder differs. Neither deployment needs a sibling checkout for its scripts when using a published baseline input.

Edit the guest configuration and rerun your chosen target for later generations. Run `nix flake update machine-base` to pick up a newer shared baseline, review the lockfile diff, then deploy. You don’t need to repeat enrollment unless the guest’s SOPS identity changes.

### Journal uploads

The deployed guest sends its systemd journal to `http://logcollector.lan:9429/insert/journald`. If the uploader exits, systemd restarts it without a start limit. Use this plain HTTP endpoint only on a trusted network. The bootstrap image does not send logs by default.

To opt out, set `services.journald.upload.enable = false;` in a guest module. To use a different collector, set `services.journald.upload.settings.Upload.URL` instead. After deployment, check the uploader with `systemctl status systemd-journal-upload.service`.

## 4. Optional: enroll the guest for secrets

The template includes `.sops.yaml` with the operator’s public recovery recipient, not a pre-populated `secrets.yaml`. After the first key-only boot, verify and accept the CT’s Ed25519 host key as described above, then run `nix run .#enroll-secrets -- bali@GUEST` from the guest checkout, replacing `GUEST` with the CT’s IP or SSH hostname. The app comes from the pinned baseline and requires `sops`, Mike Farah `yq` v4, and either `ssh-to-age` on your PATH or Nix to run it. It connects to the address you pass with strict SSH host-key checking. It adds the guest recipient, retains existing recipients, and updates the recipient list of `secrets.yaml` if that file already exists. It does not create secrets, enable password SSH, or deploy. For an existing file, the operator needs a SOPS identity that can already decrypt it.

Create or edit your per-guest `secrets.yaml` with `sops edit secrets.yaml`. The deployable configuration uses it as `sops.defaultSopsFile` when present. Declare each app secret explicitly in the guest-only module in `flake.nix` or a module it imports (for example, `sops.secrets.my_app_token = { owner = "my-app"; mode = "0400"; };`), or use the container module’s `environmentSecrets`/`secretFiles` options described in section 6 to declare and wire app secrets automatically. Pass `config.sops.secrets.my_app_token.path` to the app rather than reading or interpolating the secret at evaluation time. The bootstrap image omits these guest-only modules. If a rebuilt CT has a new host key, verify it, rerun enrollment, and remove any retired recipient from `.sops.yaml` and the ciphertext with `sops updatekeys secrets.yaml`. When revoking a recipient that previously had access, also consider rotating the SOPS data key and the credentials themselves; old ciphertext may still exist in history or backups.

## 5. Optional: enable password SSH

1. After enrollment, add a top-level `bali_password` containing a **password hash**, not the password. For a new `secrets.yaml`, use Bash to prompt for a new password and stream its hash directly into SOPS. This example uses Nix, `jq`, and `sops` and works without `mkpasswd` on the Mac. Don’t use shell tracing:

   ```bash
   (
     set -euo pipefail
     test ! -e secrets.yaml
     tmp=$(mktemp .secrets.XXXXXXXX)
     trap 'rm -f "$tmp"' EXIT
     nix shell nixpkgs#openssl -c openssl passwd -6 \
       | jq -Rs '{bali_password: sub("\n$"; "") | select(startswith("$6$"))}' \
       | sops encrypt --input-type json --output-type yaml \
           --filename-override secrets.yaml /dev/stdin > "$tmp"
     grep -q '^bali_password: ENC\[' "$tmp"
     mv "$tmp" secrets.yaml
   )
   ```

   If `secrets.yaml` already exists, use `sops edit secrets.yaml` rather than overwriting it. Only commit ciphertext and public recipients, never a plaintext password, unencrypted hash, or private key.
2. Set `passwordAuth = true` in `flake.nix`. Merely including `bali_password` does not enable SSH passwords. If using Git, add the encrypted YAML and `.sops.yaml`. Run `nix run .#deploy-builder -- test bali@GUEST test`, substituting your guest name for the first `test` if needed. During activation, sops-nix uses the guest’s private host key to decrypt the hash before NixOS configures `bali`.
3. Keep a working key-based session open. From a fresh terminal, verify password SSH without public-key fallback (replace `GUEST` with the actual address):

   ```sh
   ssh -o ControlPath=none -o PubkeyAuthentication=no \
     -o PreferredAuthentications=password bali@GUEST
   ```

   If it works, rerun the builder command with `switch` instead of the final `test`, or use deploy-rs as shown in step 3. If it fails, check from the existing key session or Proxmox node shell whether `/run/secrets-for-users/bali_password` exists and whether `sshd` allows password authentication. Do not print the hash. If a rebuilt CT generates a different host key, add its new recipient and run `sops updatekeys` before activating password auth again.

## 6. Optional: Quadlet apps and LAN HTTPS

Import `machine-base.nixosModules.containers` into the **deployable guest only** (not the bootstrap image), then enable `machineBase.containers`. The module uses rootful system Quadlets with nftables/Netavark. Individual apps keep their image’s user unless you specify `containerConfig.user`/`group`. Managed apps default to `noNewPrivileges = true`, `readOnly = true`, and `dropCapabilities = [ "ALL" ]`; opt out per app with `noNewPrivileges = false`, `readOnly = false`, or `dropCapabilities = [ ]`, and add needed capabilities with `addCapabilities`.

```nix
machineBase.ingress.domain = "guest.example.com";
machineBase.containers = {
  enable = true;
  networks.tools = { };
  apps.dashboard = {
    proxy = { name = "status"; port = 8080; };
    state.mount = "/data";
    quadlet.containerConfig = {
      image = "ghcr.io/example/dashboard:1.2.3";
      networks = [ "tools" ];
      volumes = [ "/mnt/shared:/shared:ro" ];
      environments.BACKEND_URL = "http://worker:9000";
    };
  };
  apps.worker.quadlet.containerConfig = {
    image = "ghcr.io/example/worker:2.0.0";
    networks = [ "tools" ];
  };
};
```

- `quadlet` takes structured native quadlet-nix settings (`containerConfig`, `unitConfig`, `serviceConfig`, `quadletConfig`, and `autoStart`). Assign the app's quadlet object as a whole; `rawConfig` is rejected. `state.mount` creates and bind-mounts `/var/lib/apps/<app>` before starting the unit. Use `state.hostPath` to override the host directory without changing the app or backup name. New state directories default to root:root and `0700`; `state.owner` and `state.group` affect new directories only. Other bind sources are not auto-created; manage their ownership and mount dependencies separately. Use runtime files for secrets, not plaintext `environments` values.
- `state.requiredFiles` and `state.requiredDirectories` can gate startup on existing data, for example `state.requiredFiles = [ "db.json" "credentials/secret" ];`. They require `state.mount` and take paths relative to `state.hostPath`, with no `.` or `..` segments. They add systemd conditions alongside any native conditions: the unit is skipped if a prerequisite is missing. They do not create files or directories. `requiredFiles` checks existence, not file type.
- `environmentSecrets` maps container environment variable names to top-level SOPS keys. The module declares each secret, renders the `<app>-env` template with mode `0400`, appends it to `containerConfig.environmentFiles`, and adds `<app>.service` to both the secret and template `restartUnits`. Secret permissions can still be set directly under `sops.secrets.<key>`. Avoid defining a manual `sops.templates."<app>-env"` for the same app.
- `secretFiles` mounts SOPS secrets read-only into the container, keyed by top-level SOPS key. Each entry’s `path` defaults to `/run/<secret>`; optional `owner`, `group`, `uid`, `gid`, and `mode` fields are passed to the corresponding `sops.secrets.<secret>` options. The module declares the secret and adds the app service to its `restartUnits`. Set the app’s own environment variable to the mounted path (for example `ENCRYPTION_KEY_FILE = "/run/pocket-id-encryption-key"`). Use manual `sops.templates` for transformed file contents.
- By default each app gets a private bridge. Apps that join the same named bridge reach each other by **app name** and container port without publishing it. Shared bridges allow mutual traffic and outbound access; they are not per-port ACLs. `networks = [ "none" ];` disables container networking.
- `proxy.port` adds an HTTPS route. `proxy.name` changes only the DNS label. `proxy.aliases` adds extra hostnames to the same route and ACME certificate; entries are hostname strings or `{ host; mode = "copy" | "proxy" | "redirect"; extraConfig; }` objects. `copy` copies the primary host's effective Caddy config, `proxy` proxies directly to the route port, and `redirect` redirects to the primary host; `extraConfig` overrides the alias config. For the common "public canonical name, guest hostname redirects to it" shape, set `proxy.canonicalHost = "app.example.com";` instead of a manual Caddy `mkForce` redirect plus a proxy alias: the primary `<route>.<domain>` host then 308-redirects to the canonical host and the canonical host proxies to the backend (`proxy.canonicalExtraConfig` overrides that generated proxy config, e.g. for path matchers). A bridged backend gets a deterministic loopback port; collisions with managed or reserved TCP ports fail evaluation. List additional native TCP listeners (for example SMTP) in `machineBase.containers.reservedTCPPorts`. With `networks = [ "host" ];`, the app must bind its HTTP server to `127.0.0.1` itself. Host mode cannot be combined with bridge membership or port publishing.
- For a direct publication use native `publishPorts = [ "10.10.10.50:9443:8443/tcp" ];` (explicit IPv4 bind address). A LAN bind intentionally bypasses Caddy: Netavark DNAT traffic is allowed by the NixOS forward chain, so **do not rely on leaving the port out of `allowedTCPPorts` to block it**. Use `127.0.0.1` for guest-local access.
- Point the app DNS names (or a wildcard DNS record) at the guest. NixOS requests an ACME DNS-01 certificate for the configured names, not a wildcard certificate. Put a zone-scoped `cloudflare_dns_token` in the guest’s encrypted `secrets.yaml` and set `sops.defaultSopsFile` to it (the template already does this). Ingress registers the secret and passes its runtime file to ACME; routes require the encrypted file. No public forwarding is needed. Caddy logs JSON requests without headers or query strings; paths remain visible. Override `services.caddy.virtualHosts."status.guest.example.com".logFormat` for apps with path credentials.
- To proxy a native service without Podman, import `machine-base.nixosModules.ingress` and set `machineBase.ingress.routes.<label> = <port>;`; optional extra hosts go in `machineBase.ingress.aliases` as `{ host; route; mode; extraConfig; }` entries, where `route` names an existing route label and `mode` defaults to `copy`. The service must listen on guest loopback. The containers module already imports ingress.

Guests with HTTPS ingress routes also get a static Homer service directory at `https://<machineBase.ingress.domain>/`, served by the existing Caddy instance without a separate process. It lists one link per route (including native services), not aliases or live health. The bare hostname is added to the `lxc-apps` certificate; create a separate DNS-only record pointing it at the guest, because `*.<domain>` does not cover `<domain>`. Set `machineBase.ingress.portal.enable = false;` if that hostname is already in use or the guest should not list its services. Guests without ingress routes do not get a directory.

Managed Quadlets also enable the [Podman exporter](https://github.com/a-bali/nix-lxc-base#what-the-baseline-provides) by default. To turn off per-container metrics and the exporter's rootful Podman Unix socket, set `services.prometheus.exporters.podman.enable = false;`.

When `machineBase.containers` is enabled, a weekly timer prunes unused Podman images created more than seven days ago. It leaves containers, volumes, and networks alone, and keeps images referenced by existing containers (including stopped ones). An older, unreferenced rollback image may need to be pulled again. Set `machineBase.containers.imagePrune.enable = false;` on guests that should retain unused images.

## 7. Optional: per-app Restic backups

With `machine-base.nixosModules.containers` imported and `machineBase.containers.enable = true`, opt each managed app in separately. The module creates a native `services.restic.backups.app-<app>` job. It uses `/var/lib/apps/<app>` as the default source when the app has a managed `state.mount`; that is the **host** directory, not the container mount path. The destination defaults to the machine's `repositoryBase` with `/<app>` appended (a trailing slash on the base is removed). App names therefore determine both the job name and repository location.

When upgrading an older guest with data at `/var/lib/<app>`, either pin that path with `state.hostPath` or migrate the directory while its writers and backup jobs are stopped, before activating the new default. The module does not move data automatically; starting with a missing host directory can create empty state.

First create the encrypted secrets with `sops edit secrets.yaml`. Declare at least a `restic_password` secret; keep a recovery copy of the password somewhere independent of the backup and guest. SOPS paths below refer to runtime files, not secret values in Nix. The password file and any private credentials must be readable by the backup job user (root by default) and protected from other users. Do not put credentials in Nix strings or the Nix store.

### Machine defaults and SFTP

The containers module ships SFTP backup defaults; a guest only supplies its account, schedule, and the backup host's verified public key:

```nix
{
  machineBase.containers.backup.sftp = {
    enable = true;
    user = "backup-my-guest"; # SFTP-only account on the backup host
    host = "backup-host"; # default "nas"
    repoPath = "/backups/my-guest"; # default "/repo" (inside the SFTP chroot)
    onCalendar = "*-*-* 04:00:00 UTC"; # default shown
    randomizedDelay = "1h"; # default shown; spreads the per-app timers
    hostKey = "ssh-ed25519 AAAA..."; # optional; sets programs.ssh.knownHosts.<host>
  };
}
```

This declares the `restic_password` and `restic_sftp_key` SOPS secrets (mode `0400`), derives `repositoryBase = "sftp:<user>@<host>:<repoPath>"` (so a dashboard app backs up to `sftp:backup-my-guest@backup-host:/backups/my-guest/dashboard`), and sets the native `services.restic.backups` defaults at `mkDefault` priority — `passwordFile`, `initialize`, timer (`OnCalendar`, `Persistent`, `RandomizedDelaySec`), retention `7 daily / 4 weekly / 12 monthly`, and an `sftp.command` using the SOPS key with strict host-key checking — so apps can still override any of them normally in `backup.settings`. Prepare the server-side parent directory and permissions before enabling it. The job runs as root by default: SSH uses **root's on-guest** configuration and normal identity selection, not the operator's Mac key. Verify the server's host key before running a backup (`hostKey` above, or root's known-hosts file). Do not disable SSH host-key checking. For a non-SFTP backend (or different secret names), skip `backup.sftp` and set `machineBase.containers.backup.repositoryBase`/`defaults` manually as before.

To use a particular SOPS-managed private key instead, declare `sops.secrets.backup_ssh_key = { mode = "0400"; };` and add this native option to `defaults` (or to an individual app's `backup.settings`):

```nix
extraOptions = lib.mkDefault [
  "sftp.command='ssh -i ${config.sops.secrets.backup_ssh_key.path} -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes backup@backup-host -s sftp'"
];
```

The SSH destination in `sftp.command` must match the repository server. Avoid spaces and shell metacharacters in these values. If an app overrides the repository to another backend or host, also replace or clear the inherited `extraOptions` as needed.

### S3-compatible storage

Use a base such as `s3:https://s3.example.com/my-bucket/my-guest`, a Restic password, and an environment file for backend credentials. Set `repositoryBase` and use native `environmentFile` in `defaults`. For example, with SOPS secrets `s3_access_key` and `s3_secret_key`:

```nix
{ config, lib, ... }: {
  sops.secrets = {
    restic_password = { mode = "0400"; };
    s3_access_key = { };
    s3_secret_key = { };
  };
  sops.templates.restic-s3 = {
    mode = "0400";
    content = ''
      AWS_ACCESS_KEY_ID=${config.sops.placeholder.s3_access_key}
      AWS_SECRET_ACCESS_KEY=${config.sops.placeholder.s3_secret_key}
    '';
  };
  machineBase.containers.backup = {
    repositoryBase = "s3:https://s3.example.com/my-bucket/my-guest";
    defaults = {
      passwordFile = lib.mkDefault config.sops.secrets.restic_password.path;
      environmentFile = lib.mkDefault config.sops.templates.restic-s3.path;
    };
  };
}
```

The template must be a valid systemd `EnvironmentFile`; quote or escape values as required by its syntax. Grant only the bucket permissions required for backup and restoration. Refer to Restic's S3 backend documentation for provider-specific options. If overriding an S3 app to use SFTP, set `environmentFile = null;` if it should not inherit the S3 credentials.

### Configure an app

Define the opt-in and its native Restic options alongside the app, for example in `apps/dashboard.nix`:

```nix
{ pkgs, ... }: {
  machineBase.containers.apps.dashboard = {
    state.mount = "/data";
    # Existing quadlet.containerConfig settings go here.
    backup = {
      enable = true;
      settings = {
        # Optional: a complete repository, replacing the derived one.
        # repository = "sftp:backup@other-host:/backups/dashboard";
        timerConfig.OnCalendar = "hourly";
        exclude = [ "cache" "*.tmp" ];
        # Replace machine retention, or use [] to disable it for this app.
        # pruneOpts = [ ];
        backupPrepareCommand = ''
          #!${pkgs.runtimeShell}
          set -eu
          # Create any consistent database dump in an included path here.
        '';
        backupCleanupCommand = ''
          #!${pkgs.runtimeShell}
          set -eu
          # Remove staging files; tolerate failed or partial preparation.
        '';
      };
    };
  };
}
```

`settings` is a Nix module for the native Restic job: use its `paths`, `exclude`, `dynamicFilesFrom`, `extraBackupArgs`, `backupPrepareCommand`, `backupCleanupCommand`, `timerConfig`, `pruneOpts`, `initialize`, and other NixOS Restic options directly. Hooks are executable scripts and need a shebang. The cleanup hook runs as a systemd post-stop action, including after relevant failures; it is not a success notification and must tolerate incomplete preparation. Interruptions can leave plaintext staging files: protect and monitor them.

To replace the managed-state default or include additional roots, set `settings.paths` to the **complete** list, for example `[ "/var/lib/apps/dashboard" "/srv/dashboard-attachments" ]`. If there is no managed state, set `paths`, `dynamicFilesFrom`, or `command` explicitly. For a `command` backup on an app with managed state, set `paths = [ ];` because native Restic jobs cannot combine file and command backups. If using `repositoryFile` instead of a derived repository, also set `repository = null;`. `exclude` uses Restic exclusion patterns; `dynamicFilesFrom` and `extraBackupArgs` provide more advanced selection. See the NixOS Restic options and Restic documentation for their exact semantics.

Machine settings marked `mkDefault` are overridden by ordinary app definitions, including `pruneOpts = [ ];` or `environmentFile = null;`. Individual nested timer attributes merge, so override each inherited attribute you want to change. Native Nix module priorities and list merging apply. The generated SQLite exclude-file argument is non-overridable; app entries in `extraBackupArgs` are appended alongside it and cannot remove it. The effective jobs can also be inspected or configured through `services.restic.backups.app-dashboard`; conflicting normal-priority definitions need normal Nix module conflict resolution.

For SQLite in managed state, set `backup.enableSqlite = true;` alongside `backup.enable = true;`. The default `backup.sqliteDatabases` is `[ "**/*.db" "**/*.sqlite3" ]`, matching both the root and subdirectories of `/var/lib/apps/<app>`. Override it with relative paths or shell-style globs such as `[ "db.sqlite3" "indexer/*.db" "collections/**/tasks?.sqlite3" ]`. Overlapping patterns are deduplicated. A literal path must exist; globs may individually match nothing, but the job fails if there are no matches or any matched path cannot be backed up as SQLite. Use narrower patterns if the app keeps other formats with the same extension. If the set of database files changes during a run, the files selected for that run are those found during preparation.

The job uses SQLite's online backup API (including committed WAL data), checks each standalone copy, and generates exact exclusions for the matched live DBs and their `-wal`, `-shm`, and `-journal` sidecars. Each copy lives beside its source as `<stem>-backup<extension>` until the post-stop hook removes it, even after a failed backup. Budget for the full size of all matched databases on the state filesystem. Discovery skips the `-backup` stem suffix; a pre-existing file at the destination makes the job fail rather than overwrite it. After an abrupt host shutdown, inspect any leftover copy or `.restic-sqlite-*` temporary directory before removing it and retrying. Do not exclude the generated copy paths in custom Restic exclusions.

When restoring SQLite, stage the entire Restic snapshot separately. The DB copies are in their original directories under `var/lib/<app>/`. Rename them in place (e.g. `indexer/foo-backup.db` → `indexer/foo.db`) before starting the app. Do not mix restored databases with old SQLite sidecars. Each database is consistent on its own; separate databases and live files are not a single point-in-time snapshot.

### Native PostgreSQL

Enable `services.postgresql` on the guest and configure its version, extensions, listener, authentication and runtime credentials there. For an app, set:

```nix
machineBase.containers.apps.bookorbit = {
  postgresql.enable = true;
  # postgresql.name = "bookorbit"; # optional; defaults to the app key
  backup.enable = true;
  backup.enablePostgres = true;
};
```

This ensures one database and same-named owner role via the native NixOS module. Renaming or disabling the options does not delete the old database or role. The app still needs its own connection settings; this does not open a port, install per-database extensions, or create a password. Clients on Podman bridges need a separately configured route to PostgreSQL.

`enablePostgres` requires a root Restic file job with the managed state directory in `paths`. It can be combined with `enableSqlite`. The job needs the default `/run/postgresql` Unix socket and peer access for the `postgres` OS user. Before Restic runs, `pg_dump` writes a custom-format archive to `/var/lib/machine-base-postgres-backups/app-<app>/database.dump`, outside the container mount. Budget disk space on that filesystem for the dump. Keep this archive out of Restic exclusion rules and verify it's present in the first snapshot. Systemd cleans up after success or failure. After a crash, a leftover staging directory blocks the next backup: inspect it with the job stopped and remove it manually before retrying. Do not remove live staging files.

To recover, restore the Restic snapshot into a separate directory and use `pg_restore --list` to inspect `var/lib/machine-base-postgres-backups/app-<app>/database.dump`. Test `pg_restore --exit-on-error` into a scratch database first, with role and extension prerequisites in place. The archive does not include cluster roles or credentials; prepare those separately and recover SOPS keys and secrets independently. The dump is transactionally consistent, but it does not represent an atomic snapshot with the live app files. Arrange a write freeze if recovery requires a synchronized database and file snapshot.

### Run and restore

Initialize each repository deliberately (`initialize = true` on the job, or initialize it manually with the job's wrapper and credentials). Automatic pruning is **off** unless `pruneOpts` is configured. Each app should have its own repository; do not point multiple apps at the same one without understanding Restic's retention and locking behavior. Restic encryption does not replace destination access controls or off-site redundancy.

After deploying, check `systemctl status restic-backups-app-dashboard.timer` and `systemctl list-timers 'restic-backups-*'`. Run a backup with `sudo systemctl start restic-backups-app-dashboard.service`, then inspect its result with `systemctl status` and `journalctl -u restic-backups-app-dashboard.service`. Monitor failures and backup age; an active timer alone does not mean backups succeed.

List snapshots with `sudo restic-app-dashboard snapshots`. Test recovery to a separate directory, for example `sudo restic-app-dashboard restore latest --target /tmp/dashboard-restore`, and inspect the restored tree before relying on it. The generated wrapper reads the same runtime credentials as the job; never restore over live application data without an app-specific recovery procedure. Renaming an app changes its derived repository; removing an app removes its timer, not its stored backups. Keep the old repository location and credentials for recovery.
