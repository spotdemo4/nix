# shellcheck shell=bash
# Checks that each secret is encrypted to as many recipients of each kind as its rule in
# secrets.nix lists, so a secret can't stay encrypted to SSH keys after its keys all get
# post-quantum recipients, or miss a key added to its rule, for want of a `secret -r`.
# usage: check-recipients RULES_JSON, in the secrets directory, where RULES_JSON maps each
# file to its public keys

status=0

while IFS=$'\t' read -r file expected; do
  if [[ ! -f $file ]]; then
    echo "✗ $file: missing"
    status=1
    continue
  fi

  # each recipient gets a "-> TYPE ..." stanza in the text header, which ends at "---"
  actual=$(sed -n '/^---/q; /^-> [^ ]*-grease/d; s/^-> \([^ ]*\).*/\1/p' "$file" | sort | paste -sd ' ')

  if [[ $actual != "$expected" ]]; then
    echo "✗ $file: encrypted to [$actual], but its rule lists [$expected]; run \`secret -r\`"
    status=1
  fi
done < <(jq -r '
  to_entries[]
  | [.key, (.value | map(if startswith("age1pq1") then "mlkem768x25519" else split(" ")[0] end) | sort | join(" "))]
  | @tsv
' "$1")

exit "$status"
