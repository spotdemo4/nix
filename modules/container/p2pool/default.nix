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
    mkImageOption
    ;
  inherit (config.virtualisation.quadlet)
    networks
    volumes
    ;
  cfg = config.trev.containers.p2pool;
  monerod = lib.attrByPath [ "trev" "containers" "monerod" ] { enable = false; } config;
in
{
  options.trev.containers.p2pool = {
    enable = mkEnableOption "the P2Pool container";

    image = mkImageOption "ghcr.io/sethforprivacy/p2pool:v4.18@sha256:b6f8ae2fbe76ae6cff95ec70f6024f839e0066fc887f7c336d27c1167b6e702e";

    wallet = mkOption {
      type = types.str;
      description = "Monero wallet address receiving P2Pool payouts.";
    };

    monerodHost = mkOption {
      type = types.str;
      default = "monerod";
      description = "Container hostname of the Monero daemon.";
    };

    stratumPort = mkOption {
      type = types.port;
      default = 3333;
      description = "P2Pool stratum port.";
    };

    p2pPort = mkOption {
      type = types.port;
      default = 37889;
      description = "P2Pool peer-to-peer port.";
    };

    monerodZmqPort = mkOption {
      type = types.port;
      default = 18084;
      description = "Monero daemon ZMQ port.";
    };

    monerodRpcPort = mkOption {
      type = types.port;
      default = 18089;
      description = "Monero daemon restricted RPC port.";
    };

    volumeName = mkOption {
      type = types.str;
      default = "p2pool";
      description = "Quadlet volume containing P2Pool state.";
    };

    networkName = mkOption {
      type = types.str;
      default = "monero";
      description = "Quadlet network shared with the Monero daemon.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = monerod.enable;
        message = "trev.containers.p2pool requires trev.containers.monerod.enable = true";
      }
    ];

    virtualisation.quadlet = {
      containers.p2pool.containerConfig = {
        inherit (cfg) image;
        pull = "missing";
        volumes = [
          "${volumes.${cfg.volumeName}.ref}:/home/p2pool"
        ];
        networks = [
          networks.${cfg.networkName}.ref
        ];
        publishPorts = [
          "${toString cfg.stratumPort}:${toString cfg.stratumPort}"
          "${toString cfg.p2pPort}:${toString cfg.p2pPort}"
        ];
        exec = [
          "--wallet"
          cfg.wallet
          "--stratum"
          "0.0.0.0:${toString cfg.stratumPort}"
          "--p2p"
          "0.0.0.0:${toString cfg.p2pPort}"
          "--host"
          cfg.monerodHost
          "--zmq-port"
          (toString cfg.monerodZmqPort)
          "--rpc-port"
          (toString cfg.monerodRpcPort)
          "--loglevel"
          "0"
        ];
      };

      volumes.${cfg.volumeName} = { };
      networks.${cfg.networkName} = { };
    };
  };
}
