# shellcheck shell=bash
# Edits a secret with agenix, decrypting with trev's post-quantum identity or SSH key, or
# with -r, re-encrypts every secret this machine can decrypt to the recipients secrets.nix
# lists for it. Run in the secrets directory.
# usage: secret FILE | secret -r

# agenix warns that finding secrets.nix in the current directory is deprecated
export AGENIX_RULES=./secrets.nix

identities=()
for identity in "${XDG_CONFIG_HOME:-$HOME/.config}/age/identity.txt" "$HOME/.ssh/id_ed25519"; do
  if [[ -f $identity ]]; then
    identities+=(--identity "$identity")
  fi
done

if [[ ${1:-} != -r && ${1:-} != --rekey ]]; then
  EDITOR="nano -L" exec agenix "${identities[@]}" -e "$@"
fi

# Unlike `agenix -r`, keep going past the secrets this machine can't decrypt, since no one
# machine can decrypt them all
skipped=()
while IFS= read -r file; do
  echo "rekeying $file..." >&2
  if ! EDITOR=: agenix "${identities[@]}" -e "$file" </dev/null; then
    skipped+=("$file")
  fi
done < <(nix-instantiate --eval --json -E 'builtins.attrNames (import ./secrets.nix)' | jq -r '.[]')

if ((${#skipped[@]} > 0)); then
  echo "couldn't rekey these here, so rekey them on a machine that can decrypt them:" >&2
  printf '  %s\n' "${skipped[@]}" >&2
  exit 1
fi
