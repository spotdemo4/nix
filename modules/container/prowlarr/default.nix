{
  self,
  lib,
  config,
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
    networks
    ;
  inherit (config.virtualisation.quadlet)
    volumes
    ;
  cfg = config.trev.containers.prowlarr;
  sonarr = lib.attrByPath [ "trev" "containers" "sonarr" ] { enable = false; } config;
  radarr = lib.attrByPath [ "trev" "containers" "radarr" ] { enable = false; } config;
  quadletNetworks = lib.attrByPath [ "virtualisation" "quadlet" "networks" ] { } config;
  sonarrNetwork = lib.attrByPath [ "sonarr" ] { ref = "sonarr"; } quadletNetworks;
  radarrNetwork = lib.attrByPath [ "radarr" ] { ref = "radarr"; } quadletNetworks;
in
{
  options.trev.containers.prowlarr = {
    enable = mkEnableOption "Prowlarr container";
    image = mkImageOption "lscr.io/linuxserver/prowlarr:3.1.0@sha256:1aa1afd6c10534389d0659d61108d9a5a983dff0e7e03e39c93b53a64c2df0e0";
    uid = mkOption {
      type = types.int;
      default = 1000;
      description = "UID used by Prowlarr.";
    };
    gid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID used by Prowlarr.";
    };
    timeZone = mkOption {
      type = types.str;
      default = "America/Detroit";
      description = "Time zone used by Prowlarr.";
    };
    domains = mkOption {
      type = types.listOf types.str;
      default = [
        "prowlarr.trev.zip"
        "prowlarr.trev.kiwi"
      ];
      description = "Domains routed to Prowlarr.";
    };
    port = mkOption {
      type = types.port;
      default = 9696;
      description = "Prowlarr port published on the host.";
    };
    networks = networks // {
      default = [
        sonarrNetwork.ref
        radarrNetwork.ref
      ];
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.prowlarr = {
      inherit (cfg) domains port;
      auth = "trev";
    };

    assertions = [
      {
        assertion = sonarr.enable;
        message = "trev.containers.prowlarr requires trev.containers.sonarr.enable = true";
      }
      {
        assertion = radarr.enable;
        message = "trev.containers.prowlarr requires trev.containers.radarr.enable = true";
      }
    ];

    virtualisation.quadlet = {
      containers.prowlarr.containerConfig = mkContainer {
        inherit (cfg) image;
        pull = "missing";
        environments = {
          PUID = toString cfg.uid;
          PGID = toString cfg.gid;
          TZ = cfg.timeZone;
        };
        volumes = [ "${volumes.prowlarr.ref}:/config" ];
        publishPorts = [ "${toString cfg.port}:9696" ];
        inherit (cfg) networks;
      };

      volumes.prowlarr = { };
    };
  };
}
