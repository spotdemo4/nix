# Rayfish, a peer-to-peer mesh VPN without a control server (https://rayfish.xyz).
#
# Membership is runtime state, not configuration: one host (the coordinator) creates the
# network once, and the others join it with a reusable invite. To set it up:
#
#   coordinator:  sudo ray create --name <network>
#                 sudo ray invite <network> create --reusable --expires 365d
#   then encrypt the invite with agenix and point joinKeySecret at it on the other hosts.
#
# The network's secret key lives only in the coordinator's /etc/rayfish, so back it up:
# losing it means creating a new network and minting a new invite for every host.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.trev.rayfish;
  ray = lib.getExe cfg.package;

  # The interface the daemon creates on Linux, named from its `rayfish%d` pattern
  interface = "rayfish0";

  setup = pkgs.writeShellApplication {
    name = "rayfish-setup";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      network=${lib.escapeShellArg cfg.network}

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

      ${lib.optionalString (cfg.joinKeyFile != null) ''
        # Joined, still restoring, or waiting for the coordinator to come online
        if jq -e --arg network "$network" \
          '[.networks[].name, .inactive_networks[].name, .pending_networks[]] | index($network)' \
          <<<"$status" >/dev/null; then
          echo "already in network $network"
        else
          # The invite is briefly visible to local users in the process list, as ray only
          # takes it as an argument
          ray join "$(<${lib.escapeShellArg cfg.joinKeyFile})" \
            --name "$network"${
              lib.optionalString (cfg.hostname != null) " --hostname ${lib.escapeShellArg cfg.hostname}"
            }
        fi
      ''}

      ${lib.optionalString cfg.trustPeers ''
        # A rule with the same selector replaces the old one, so this is idempotent
        ray firewall add in allow --network "$network"
      ''}
    '';
  };
in
{
  options.trev.rayfish = {
    enable = lib.mkEnableOption "the Rayfish mesh VPN daemon";

    package = lib.mkPackageOption pkgs "rayfish" { };

    network = lib.mkOption {
      type = lib.types.str;
      default = "trev";
      description = ''
        Local name of the Rayfish network, which is also its DNS zone: peers are reachable at
        `<hostname>.<network>.ray`. The coordinator must create the network with this name.
      '';
    };

    hostname = lib.mkOption {
      type = with lib.types; nullOr str;
      # Empty in Proxmox containers, whose hostname Proxmox sets
      default = if config.networking.hostName != "" then config.networking.hostName else null;
      defaultText = lib.literalExpression ''config.networking.hostName, or null when it's ""'';
      description = ''
        This host's name within the network when it joins. Null leaves it to Rayfish, which
        uses the machine's hostname.
      '';
    };

    joinKeySecret = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      example = lib.literalExpression "self + /secrets/rayfish-join.age";
      description = ''
        agenix-encrypted reusable invite for the network, from
        `ray invite <network> create --reusable` on the coordinator. When set, it's
        decrypted to `age.secrets.rayfish-join` and used as joinKeyFile.
      '';
    };

    joinKeyFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = if cfg.joinKeySecret != null then config.age.secrets.rayfish-join.path else null;
      defaultText = lib.literalExpression "config.age.secrets.rayfish-join.path when joinKeySecret is set, else null";
      description = ''
        File holding a reusable invite for the network. When set, the host joins the
        network at boot unless it's already a member. Leave it unset on the coordinator,
        which creates the network itself.
      '';
    };

    trustPeers = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to accept all inbound traffic from peers on the network, through both
        Rayfish's own firewall, which denies inbound TCP and UDP by default, and the host
        firewall.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];

    age.secrets = lib.mkIf (cfg.joinKeySecret != null) {
      rayfish-join.file = cfg.joinKeySecret;
    };

    # The daemon makes its config group-readable by this group, which upstream's installer
    # creates with groupadd. Without it the config falls back to root:root.
    users.groups.rayfish = { };

    networking.firewall.trustedInterfaces = lib.mkIf cfg.trustPeers [ interface ];

    # Adapted from upstream's contrib/rayfish.service
    systemd.services.rayfish = {
      description = "Rayfish P2P mesh VPN";
      # Ordered after the network managers so that at shutdown rayfish stops, and hands
      # DNS back, while they are still running
      after = [
        "network-pre.target"
        "network-online.target"
        "NetworkManager.service"
        "systemd-resolved.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      # Tools the daemon runs for routes, DNS, sysctls, and the rules that keep
      # Tailscale from using mesh addresses as transport endpoints
      path = [
        config.systemd.package
        pkgs.getent
        pkgs.iproute2
        pkgs.iptables
        pkgs.nftables
        pkgs.procps
      ]
      ++ lib.optional config.networking.resolvconf.enable config.networking.resolvconf.package;
      serviceConfig = {
        Type = "simple";
        ExecStart = "${ray} daemon";
        # Undo DNS and exit node changes when the daemon died without its own teardown
        ExecStopPost = "-${ray} daemon --cleanup";
        Restart = "on-failure";
        RestartSec = 5;
        TimeoutStopSec = 20;
      };
    };

    systemd.services.rayfish-setup = lib.mkIf (cfg.joinKeyFile != null || cfg.trustPeers) {
      description = "Join the Rayfish network and trust its peers";
      # agenix decrypts in this service instead of at activation on hosts with sysusers
      after = [
        "rayfish.service"
        "agenix-install-secrets.service"
      ];
      requires = [ "rayfish.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe setup;
      };
    };
  };
}
