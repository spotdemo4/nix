# Runs the Rayfish mesh VPN daemon and joins its network (see lib/rayfish/options.nix).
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
in
{
  imports = [ ../../../lib/rayfish/options.nix ];

  config = lib.mkIf cfg.enable {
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
        ExecStart = lib.getExe cfg.setup;
      };
    };
  };
}
