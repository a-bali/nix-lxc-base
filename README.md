# nix-lxc-base

A shared NixOS baseline and flake template for headless x86_64 Proxmox LXC guests. Use the `proxmox-lxc` template to create an independent guest checkout with its own configuration and lockfile. The template is source code, not an LXC image; each guest builds its own bootstrap image.

## What the baseline provides

- Proxmox-managed hostname and networking, with defaults for a privileged CT.
- The `bali` admin account with Bash in the bootstrap image and Fish in the deployed configuration, passwordless sudo, and SSH public-key access. Root SSH is disabled; password SSH is an optional per-guest SOPS setting.
- UTC system time and Budapest time in `bali`’s Fish sessions, plus optional shared Home Manager shell, tmux, and Linux settings.
- Nix store optimisation and weekly garbage collection, ordinary NixOS help and tools, and deployment via deploy-rs or an OrbStack builder.
- Prometheus Node Exporter is enabled by default and listens on all IPv4 interfaces on TCP 9100, with the port open in the guest firewall. In addition to the upstream defaults, the LXC baseline enables the `systemd` and `processes` collectors for guest unit states and process counts. Set `services.prometheus.exporters.node.openFirewall = false;` to keep the port closed, or `services.prometheus.exporters.node.enable = false;` to disable the exporter.
- Deployed guests forward their systemd journal to `http://logcollector.lan:9429/insert/journald` by default. `systemd-journal-upload` automatically retries without a start limit. Set `services.journald.upload.enable = false;` to opt out or override `services.journald.upload.settings.Upload.URL` to use another collector. The bootstrap image does not upload logs by default. Use the plain HTTP endpoint only on a trusted network.
- Optional managed Quadlet apps (`nixosModules.containers`): private per-app networks, Caddy/ACME ingress (including `proxy.canonicalHost` redirects), SOPS secret wiring, per-app Restic backups with online SQLite/PostgreSQL staging, and SFTP backup defaults (`machineBase.containers.backup.sftp`) so a guest only supplies its backup account, schedule, and the backup host key.

Guests with HTTPS ingress routes get a static Homer directory at the bare ingress domain, served by Caddy with no extra daemon. Point that hostname at the guest separately from the app wildcard DNS record, or set `machineBase.ingress.portal.enable = false;` to opt out.

Managed Quadlets enable the Podman exporter by default on TCP 9156. A guest with a shared `metrics` network (like `o11y`) allows scrapes over that bridge only; other guests allow `10.10.10.80` (`o11y`) on the uplink only. Override `services.prometheus.exporters.podman.firewallRules` for a different scraper, set `openFirewall = false` under the same option to keep the port closed, or set `services.prometheus.exporters.podman.enable = false;` to disable both the exporter and its socket. The local rootful Podman Unix socket is restricted to the exporter’s service group because socket access grants Podman control, not just metrics access. Keep Node Exporter for guest-level metrics.

Guests own their state version, credentials, firewall policy, mounts, and services. The baseline enables Nix sandbox fallback for LXC compatibility; set `machineBase.proxmoxLxc.sandboxFallback = false;` in a guest to fail a sandboxed build rather than retry it unsandboxed if sandbox setup fails. The guest helper (`machine-base.lib.mkProxmoxLxcGuest`) keeps Home Manager opt-in via `home = true`; the template defaults to `home = false` and therefore does not evaluate the shared Home Manager modules. The baseline flake still pins the private `my-home` input, so guest evaluation still needs access to that repository unless you use a compatible fork.

## Create a guest checkout

> **For other operators:** Before building or encrypting secrets, replace `keys/bali.pub` with your own SSH login public key and replace the age recovery recipient in `.sops.yaml` with your own. The bundled public keys belong to the maintainer. This is a public personal baseline, not a standalone distribution: the baseline flake pins the private `my-home` input, so guest evaluation requires access to it or a compatible fork (even when `home = false`, since the input is still fetched).

Create a separate guest checkout from GitHub:

```sh
mkdir my-guest
cd my-guest
nix flake init -t 'github:a-bali/nix-lxc-base#proxmox-lxc'
```

This copies `flake.nix`, `.sops.yaml`, `keys/bali.pub`, and a guest `README.md`. No private key, encrypted secrets, or built image is copied.

In `flake.nix`, set `name` to the guest name, review `stateVersion` (and `home`), and keep `machine-base` pointed at `github:a-bali/nix-lxc-base` unless you are using a fork. Use that guest name in the deployment commands. Leave `deployHost = null` until you know the CT’s address.

Run `nix flake lock` in the guest checkout and keep that lockfile under version control. The guest imports the shared modules and deployment launcher from its pinned baseline; it does not need copies of the baseline’s `modules/` or `scripts/` directories.

Follow the [guest README](templates/proxmox-lxc/README.md) to build the bootstrap image, create the CT, deploy subsequent generations, and optionally enroll it for password SSH.

The guest guide also covers [optional Quadlet apps and LAN HTTPS](templates/proxmox-lxc/README.md#6-optional-quadlet-apps-and-lan-https).
