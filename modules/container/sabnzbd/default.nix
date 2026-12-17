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
  cfg = config.trev.containers.sabnzbd;
  sonarr = lib.attrByPath [ "trev" "containers" "sonarr" ] { enable = false; } config;
  radarr = lib.attrByPath [ "trev" "containers" "radarr" ] { enable = false; } config;
  quadletNetworks = lib.attrByPath [ "virtualisation" "quadlet" "networks" ] { } config;
  sonarrNetwork = lib.attrByPath [ "sonarr" ] { ref = "sonarr"; } quadletNetworks;
  radarrNetwork = lib.attrByPath [ "radarr" ] { ref = "radarr"; } quadletNetworks;
in
{
  options.trev.containers.sabnzbd = {
    enable = mkEnableOption "SABnzbd container";
    image = mkImageOption "lscr.io/linuxserver/sabnzbd:5.2.0@sha256:21977cca8cc4a4ff31b0c0ae1469bc31d2c3b4265f9a9ad74186e40c8efde850";
    uid = mkOption {
      type = types.int;
      default = 1000;
      description = "UID used by SABnzbd.";
    };
    gid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID used by SABnzbd.";
    };
    timeZone = mkOption {
      type = types.str;
      default = "America/Detroit";
      description = "Time zone used by SABnzbd.";
    };
    downloadPath = mkOption {
      type = types.str;
      default = "/mnt/pool/download/sabnzbd";
      description = "Host path for SABnzbd downloads.";
    };
    domains = mkOption {
      type = types.listOf types.str;
      default = [
        "sabnzbd.trev.zip"
        "sabnzbd.trev.kiwi"
      ];
      description = "Domains routed to SABnzbd.";
    };
    port = mkOption {
      type = types.port;
      default = 8080;
      description = "SABnzbd port published on the host.";
    };
    networks = networks // {
      default = [
        sonarrNetwork.ref
        radarrNetwork.ref
      ];
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.sabnzbd = {
      inherit (cfg) domains port;
      auth = "trev";
    };

    assertions = [
      {
        assertion = sonarr.enable;
        message = "trev.containers.sabnzbd requires trev.containers.sonarr.enable = true";
      }
      {
        assertion = radarr.enable;
        message = "trev.containers.sabnzbd requires trev.containers.radarr.enable = true";
      }
    ];

    virtualisation.quadlet = {
      containers.sabnzbd.containerConfig = mkContainer {
        inherit (cfg) image;
        pull = "missing";
        environments = {
          PUID = toString cfg.uid;
          PGID = toString cfg.gid;
          TZ = cfg.timeZone;
        };
        volumes = [
          "${volumes.sabnzbd.ref}:/config"
          "${cfg.downloadPath}:/pool/download/sabnzbd"
        ];
        publishPorts = [ "${toString cfg.port}:8080" ];
        inherit (cfg) networks;
      };

      volumes.sabnzbd = { };
    };
  };
}
