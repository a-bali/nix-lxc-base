#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || ! $1 =~ ^[[:alnum:]_.-]+@[[:alnum:]_.-]+$ ]]; then
  echo 'Usage: enroll-secrets.sh SSH_USER@TARGET' >&2
  exit 2
fi

config=.sops.yaml
secrets=secrets.yaml
[[ -f $config ]] || { echo "Missing $config; run this from the guest checkout." >&2; exit 1; }
for tool in sops yq; do
  command -v "$tool" >/dev/null || { echo "Install $tool (Mike Farah yq v4) first." >&2; exit 1; }
done

# Require the operator to have verified and accepted this host key first.
pub=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ControlPath=none \
  -o HostKeyAlgorithms=ssh-ed25519 "$1" 'cat /etc/ssh/ssh_host_ed25519_key.pub')
if command -v ssh-to-age >/dev/null; then
  recipient=$(printf '%s\n' "$pub" | ssh-to-age)
else
  recipient=$(printf '%s\n' "$pub" | nix run nixpkgs#ssh-to-age)
fi
[[ $recipient =~ ^age1[0-9a-z]+$ ]] || { echo 'Invalid guest age recipient.' >&2; exit 1; }

# Preserve existing recipients, and leave the checkout untouched if rekeying fails.
rule='.creation_rules[0]'
if [[ $(yq -r "$rule.path_regex" "$config") != '^secrets\.yaml$' ]]; then
  echo 'Expected the template secrets.yaml creation rule as the first rule in .sops.yaml.' >&2
  exit 1
fi
current=$(yq -r "$rule.age" "$config" | tr -d '[:space:]')
[[ $current == age1* ]] || { echo 'Missing age recipients in .sops.yaml.' >&2; exit 1; }
case ",$current," in
  *",$recipient,"*) updated=$current ;;
  *) updated="$current,$recipient" ;;
esac

staging=$(mktemp -d .secrets-enroll.XXXXXXXX)
trap 'rm -rf -- "$staging"' EXIT
cp -p "$config" "$staging/$config"
if [[ $updated != "$current" ]]; then
  AGE_RECIPIENTS="$updated" yq -i "$rule.age = strenv(AGE_RECIPIENTS)" "$staging/$config"
fi
if [[ -f $secrets ]]; then
  cp -p "$secrets" "$staging/$secrets"
  (cd "$staging" && sops --config "$config" updatekeys --yes "$secrets")
  if ! cmp -s "$staging/$secrets" "$secrets"; then
    mv "$staging/$secrets" "$secrets"
  fi
fi
if ! cmp -s "$staging/$config" "$config"; then
  mv "$staging/$config" "$config"
fi
printf '%s\n' 'Guest recipient enrolled. No deployment was performed.'
