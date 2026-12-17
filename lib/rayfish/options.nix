# Options shared by the NixOS and nix-darwin Rayfish modules (modules/nixos/rayfish,
# modules/darwin/rayfish), which run the daemon and rayfish-setup in systemd and launchd.
#
# Rayfish is a peer-to-peer mesh VPN without a control server (https://rayfish.xyz).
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
  hostName = config.networking.hostName;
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
      default = if hostName != null && hostName != "" then hostName else null;
      defaultText = lib.literalExpression "config.networking.hostName, or null when it's unset or empty";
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
        Whether to accept all inbound traffic from peers on the network, through Rayfish's
        own firewall, which denies inbound TCP and UDP by default, and on NixOS the host
        firewall too.
      '';
    };

    setup = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      description = "Joins the network and trusts its peers, for the platform modules to run.";
      default = pkgs.writeShellApplication {
        name = "rayfish-setup";
        runtimeInputs = [
          cfg.package
          pkgs.coreutils
          pkgs.jq
        ];
        text =
          builtins.replaceStrings
            [
              "@network@"
              "@hostname@"
              "@joinKeyFile@"
              "@trustPeers@"
            ]
            [
              (lib.escapeShellArg cfg.network)
              (lib.escapeShellArg (lib.defaultTo "" cfg.hostname))
              (lib.escapeShellArg (lib.defaultTo "" cfg.joinKeyFile))
              (lib.boolToString cfg.trustPeers)
            ]
            (builtins.readFile ./setup.sh);
      };
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];

    age.secrets = lib.mkIf (cfg.joinKeySecret != null) {
      rayfish-join.file = cfg.joinKeySecret;
    };
  };
}
