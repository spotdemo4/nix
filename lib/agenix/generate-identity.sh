# shellcheck shell=bash
# Generates a post-quantum (ML-KEM-768 + X25519) age identity at the given path unless
# there's one already, the way sshd generates its host keys when it first starts.
# usage: agenix-generate-identity PATH

identity=$1

if [[ -s $identity ]]; then
  exit 0
fi

mkdir -p -- "$(dirname -- "$identity")"

# age-keygen won't overwrite a file, and writing it next to the identity first keeps an
# interrupted run from leaving a truncated identity behind
rm -f -- "$identity.tmp"
(umask 077 && age-keygen -pq -o "$identity.tmp" 2>/dev/null)
mv -f -- "$identity.tmp" "$identity"

echo "generated a post-quantum age identity at $identity; its recipient for secrets/keys.nix is:" >&2
age-keygen -y "$identity" >&2
