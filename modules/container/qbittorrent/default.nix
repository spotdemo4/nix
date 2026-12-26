{
  lib,
  config,
  self,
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
    secretType
    ;
  inherit (config.virtualisation.quadlet)
    containers
    volumes
    ;
  cfg = config.trev.containers.qbittorrent;
  gluetunConfig = lib.attrByPath [ "trev" "containers" "gluetun" ] {
    enable = false;
    instances = { };
  } config;
  gluetun = lib.attrByPath [ "instances" "qbittorrent" ] {
    enable = false;
    ref = "gluetun-qbittorrent";
  } gluetunConfig;
  gluetunContainer = lib.attrByPath [ gluetun.ref ] { inherit (gluetun) ref; } containers;
in
{
  options.trev.containers.qbittorrent = {
    enable = mkEnableOption "qBittorrent container";
    image = mkImageOption "lscr.io/linuxserver/qbittorrent:latest@sha256:9bcd82a33cb07a1e22b132f3cc68bb3ac999442da8bed17728d5cf1f4b3eb5af";
    uid = mkOption {
      type = types.int;
      default = 1000;
      description = "UID used by qBittorrent.";
    };
    gid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID used by qBittorrent.";
    };
    timeZone = mkOption {
      type = types.str;
      default = "America/Detroit";
      description = "Time zone used by qBittorrent.";
    };
    downloadPath = mkOption {
      type = types.str;
      default = "/mnt/pool/download/qbittorrent";
      description = "Host path for qBittorrent downloads.";
    };
    domains = mkOption {
      type = types.listOf types.str;
      default = [
        "qbittorrent.trev.zip"
        "qbittorrent.trev.kiwi"
      ];
      description = "Domains routed to qBittorrent.";
    };
    webUiPort = mkOption {
      type = types.port;
      default = 8185;
      description = "qBittorrent Web UI port, published on the host by its Gluetun instance.";
    };
    dockerMods = mkOption {
      type = types.str;
      default = "ghcr.io/vuetorrent/vuetorrent-lsio-mod:latest";
      description = "LinuxServer Docker mods enabled for qBittorrent.";
    };
    protonVpnSecret = mkOption {
      type = secretType;
      default = {
        ref = "protonvpn-qbittorrent";
        file = self + /secrets/protonvpn-qbittorrent.age;
      };
      description = "Proton VPN WireGuard private key secret.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.qbittorrent = {
      inherit (cfg) domains;
      port = cfg.webUiPort;
      auth = "trev";
    };

    assertions = [
      {
        assertion = gluetunConfig.enable && gluetun.enable;
        message = "trev.containers.qbittorrent requires trev.containers.gluetun.enable = true and trev.containers.gluetun.instances.qbittorrent.enable = true";
      }
    ];

    virtualisation.quadlet = {
      secrets.${cfg.protonVpnSecret.ref} = cfg.protonVpnSecret;

      containers.qbittorrent = {
        containerConfig = mkContainer {
          inherit (cfg) image;
          pull = "missing";
          environments = {
            PUID = toString cfg.uid;
            PGID = toString cfg.gid;
            TZ = cfg.timeZone;
            WEBUI_PORT = toString cfg.webUiPort;
            DOCKER_MODS = cfg.dockerMods;
          };
          volumes = [
            "${volumes.qbittorrent.ref}:/config"
            "${cfg.downloadPath}:/pool/download/qbittorrent"
          ];
          networks = [ "container:${gluetun.ref}" ];
        };

        unitConfig = {
          BindsTo = gluetunContainer.ref;
          After = gluetunContainer.ref;
          ReloadPropagatedFrom = gluetunContainer.ref;
        };

        serviceConfig.RestartSec = "20s";
      };

      volumes.qbittorrent = { };
    };
  };
}
