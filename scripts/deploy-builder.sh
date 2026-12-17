#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 || ! $1 =~ ^[[:alnum:]_-]+$ || ! $2 =~ ^[[:alnum:]_.-]+@[[:alnum:]_.-]+$ || ! $3 =~ ^(test|switch)$ ]]; then
  echo 'Usage: deploy-builder CONFIG SSH_USER@TARGET test|switch' >&2
  exit 2
fi

config=$1 target=$2 action=$3
builder_store=${BUILDER_STORE:-'ssh-ng://nix-builder@orb?remote-program=sudo%20-n%20/nix/var/nix/profiles/default/bin/nix-daemon'}
target_store="ssh-ng://$target?remote-program=sudo%20-n%20/run/current-system/sw/bin/nix-daemon"
export NIX_SSHOPTS='-o BatchMode=yes -o StrictHostKeyChecking=yes'

# Evaluate locally (only the operator needs private Git access), build on OrbStack.
closure=$(nix build --eval-store auto --store "$builder_store" --no-link --print-out-paths \
  ".#nixosConfigurations.$config.config.system.build.toplevel")
[[ $closure =~ ^/nix/store/[a-z0-9]+-[a-zA-Z0-9._+-]+$ ]]

# Both endpoints are explicitly privileged via sudo; no daemon trust change.
nix copy --from "$builder_store" --to "$target_store" --no-check-sigs "$closure"
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "$target" \
  "sudo -n /run/current-system/sw/bin/nixos-rebuild $action --store-path '$closure' --no-reexec"
