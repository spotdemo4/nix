{
  self,
  config,
  lib,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
  inherit (import (self + /lib/container) { inherit lib; })
    mkContainer
    mkImageOption
    ;
  inherit (config.virtualisation.quadlet)
    networks
    ;
  cfg = config.trev.containers.monerod;
in
{
  options.trev.containers.monerod = {
    enable = mkEnableOption "the Monero daemon container";

    image = mkImageOption "ghcr.io/sethforprivacy/simple-monerod:v0.18.5.5@sha256:643dd99132ca1455d1825d612b99a346b676039529f3cccbfcdbd040b9d03c23";

    dataDir = mkOption {
      type = types.str;
      default = "/mnt/monero";
      description = "Host directory containing the Monero blockchain data.";
    };

    domain = mkOption {
      type = types.str;
      default = "xmr.trev.kiwi";
      description = "Public domain routed to the restricted RPC endpoint.";
    };

    p2pPort = mkOption {
      type = types.port;
      default = 18080;
      description = "Monero peer-to-peer port.";
    };

    zmqPort = mkOption {
      type = types.port;
      default = 18084;
      description = "Monero ZMQ publisher port.";
    };

    rpcPort = mkOption {
      type = types.port;
      default = 18089;
      description = "Restricted RPC and metrics port.";
    };

    networkName = mkOption {
      type = types.str;
      default = "monero";
      description = "Quadlet network shared with P2Pool.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.monerod = {
      domains = [ cfg.domain ];
      port = cfg.rpcPort;
    };

    virtualisation.quadlet = {
      containers.monerod.containerConfig = mkContainer {
        inherit (cfg) image;
        pull = "missing";
        volumes = [
          "${cfg.dataDir}:/home/monero"
        ];
        networks = [
          networks.${cfg.networkName}.ref
        ];
        publishPorts = [
          "${toString cfg.p2pPort}:${toString cfg.p2pPort}"
          "${toString cfg.zmqPort}:${toString cfg.zmqPort}"
          "${toString cfg.rpcPort}:${toString cfg.rpcPort}"
        ];
        exec = [
          "--rpc-restricted-bind-ip=0.0.0.0"
          "--rpc-restricted-bind-port=${toString cfg.rpcPort}"
          "--public-node"
          "--no-igd"
          "--enforce-dns-checkpointing"
          "--enable-dns-blocklist"
          "--prune-blockchain"
          "--zmq-pub=tcp://0.0.0.0:${toString cfg.zmqPort}"
          "--in-peers=50"
          "--out-peers=50"
        ];
      };

      networks.${cfg.networkName} = { };
    };
  };
}
