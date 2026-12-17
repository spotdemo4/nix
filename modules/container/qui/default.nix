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
    ;
  inherit (config.virtualisation.quadlet)
    networks
    volumes
    ;
  cfg = config.trev.containers.qui;
  qbittorrent = lib.attrByPath [ "trev" "containers" "qbittorrent" ] {
    enable = false;
    downloadPath = "/mnt/pool/download/qbittorrent";
  } config;
in
{
  options.trev.containers.qui = {
    enable = mkEnableOption "qui container";
    image = mkImageOption "ghcr.io/autobrr/qui:v1.39.0@sha256:3ad3ceb59fafe6789d7081eb88790c8a9a33d49b7dc868103639bf5c9edf7064";
    uid = mkOption {
      type = types.int;
      default = 1000;
      description = "UID used by qui.";
    };
    gid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID used by qui.";
    };
    timeZone = mkOption {
      type = types.str;
      default = "America/Detroit";
      description = "Time zone used by qui.";
    };
    downloadPath = mkOption {
      type = types.str;
      default = qbittorrent.downloadPath;
      defaultText = lib.literalExpression "config.trev.containers.qbittorrent.downloadPath";
      description = "Host path for qBittorrent downloads, mounted where qBittorrent sees it.";
    };
    domains = mkOption {
      type = types.listOf types.str;
      default = [ "qui.trev.xyz" ];
      description = "Domains routed to qui.";
    };
    port = mkOption {
      type = types.port;
      default = 7476;
      description = "qui port published on the host.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.qui = {
      inherit (cfg) domains port;
      auth = "trev";
    };

    assertions = [
      {
        assertion = qbittorrent.enable;
        message = "trev.containers.qui requires trev.containers.qbittorrent.enable = true";
      }
    ];

    virtualisation.quadlet = {
      containers.qui.containerConfig = mkContainer {
        inherit (cfg) image;
        pull = "missing";
        environments = {
          PUID = toString cfg.uid;
          PGID = toString cfg.gid;
          TZ = cfg.timeZone;
          QUI__SESSION_COOKIE_SECURE = "true";
          QUI__CHECK_FOR_UPDATES = "false";
          QUI__DISABLE_SELF_UPDATE = "true";
        };
        volumes = [
          "${volumes.qui.ref}:/config"
          "${cfg.downloadPath}:/pool/download/qbittorrent"
        ];
        publishPorts = [ "${toString cfg.port}:7476" ];
        networks = [ networks.qui.ref ];
      };

      volumes.qui = { };
      networks.qui = { };
    };
  };
}
