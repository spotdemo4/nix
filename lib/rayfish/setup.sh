# shellcheck shell=bash
# Joins the Rayfish network unless this host is already in it, and trusts its peers.
# Shared by the NixOS and nix-darwin Rayfish modules (lib/rayfish/options.nix).

# local name of the network
network=@network@
# this host's name in the network, or empty to let Rayfish pick it
hostname=@hostname@
# file holding a reusable invite, or empty to skip the join
join_key_file=@joinKeyFile@
# "true" to allow all inbound traffic from the network's peers
trust_peers=@trustPeers@

# The CLI talks to the daemon over its IPC socket, which comes up shortly after it starts
status=""
for _ in $(seq 60); do
  if status=$(ray status --json 2>/dev/null); then
    break
  fi
  sleep 1
done
if [[ -z $status ]]; then
  echo "the rayfish daemon didn't answer" >&2
  exit 1
fi

if [[ -n $join_key_file ]]; then
  # Joined, still restoring, or waiting for the coordinator to come online
  if jq -e --arg network "$network" \
    '[.networks[].name, .inactive_networks[].name, .pending_networks[]] | index($network)' \
    <<<"$status" >/dev/null; then
    echo "already in network $network"
  else
    # agenix can decrypt the secret after this starts, in its own service or launchd daemon
    for _ in $(seq 60); do
      if [[ -s $join_key_file ]]; then
        break
      fi
      sleep 1
    done

    args=(--name "$network")
    if [[ -n $hostname ]]; then
      args+=(--hostname "$hostname")
    fi
    # The invite is briefly visible to local users in the process list, as ray only takes it
    # as an argument
    ray join "$(<"$join_key_file")" "${args[@]}"
  fi
fi

if [[ $trust_peers == true ]]; then
  # A rule with the same selector replaces the old one, so this is idempotent
  ray firewall add in allow --network "$network"
fi
