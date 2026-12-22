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
    volumes
    ;
  cfg = config.trev.containers.discord-embedder;
in
{
  options.trev.containers.discord-embedder = {
    enable = mkEnableOption "Discord embedder container";
    image = mkImageOption "ghcr.io/spotdemo4/discord-embedder:0.20.0@sha256:d97e89842649631a2eb3ad9dddd4771049b08f1cf98eda7e33ab78928b3a6051";
    uid = mkOption {
      type = types.int;
      default = 1000;
      description = "UID used by Discord embedder.";
    };
    gid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID used by Discord embedder.";
    };
    devices = mkOption {
      type = types.listOf types.str;
      default = [
        "/dev/dri/card0:/dev/dri/card0"
        "/dev/dri/renderD128:/dev/dri/renderD128"
      ];
      description = "Host devices exposed to Discord embedder.";
    };
    filesPath = mkOption {
      type = types.str;
      default = "/mnt/pool/memes";
      description = "Host path containing files served by Discord embedder.";
    };
    publicUrl = mkOption {
      type = types.str;
      default = "https://embed.trev.xyz";
      description = "Public URL advertised by Discord embedder.";
    };
    domains = mkOption {
      type = types.listOf types.str;
      default = [
        "embed.trev.xyz"
        "embed.trev.zip"
        "embed.trev.kiwi"
      ];
      description = "Domains routed to Discord embedder.";
    };
    port = mkOption {
      type = types.port;
      default = 8095;
      description = "Discord embedder port, inside the container and published on the host.";
    };
    discordApplicationId = mkOption {
      type = types.str;
      default = "1279604203001610260";
      description = "Discord application ID.";
    };
    discordChannelIds = mkOption {
      type = types.str;
      default = "150459222637805570";
      description = "Comma-separated Discord channel IDs.";
    };
    cookiesSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-cookies";
        file = self + /secrets/embedder-cookies.age;
      };
      description = "Key used to encrypt saved cookies.";
    };
    discordSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-discord";
        file = self + /secrets/embedder-discord.age;
      };
      description = "Discord token secret.";
    };
    instagramSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-instagram";
        file = self + /secrets/embedder-instagram.age;
      };
      description = "Instagram password secret.";
    };
    redditSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-reddit";
        file = self + /secrets/embedder-reddit.age;
      };
      description = "Reddit password secret.";
    };
    tiktokSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-tiktok";
        file = self + /secrets/embedder-tiktok.age;
      };
      description = "TikTok password secret.";
    };
    xSecret = mkOption {
      type = secretType;
      default = {
        ref = "embedder-x";
        file = self + /secrets/embedder-x.age;
      };
      description = "X password secret.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.discord-embedder = {
      inherit (cfg) domains port;
    };

    virtualisation.quadlet = {
      secrets = {
        ${cfg.cookiesSecret.ref} = cfg.cookiesSecret;
        ${cfg.discordSecret.ref} = cfg.discordSecret;
        ${cfg.instagramSecret.ref} = cfg.instagramSecret;
        ${cfg.redditSecret.ref} = cfg.redditSecret;
        ${cfg.tiktokSecret.ref} = cfg.tiktokSecret;
        ${cfg.xSecret.ref} = cfg.xSecret;
      };

      containers.discord-embedder.containerConfig = mkContainer {
        inherit (cfg) image;
        pull = "missing";
        user = "${toString cfg.uid}:${toString cfg.gid}";
        inherit (cfg) devices;
        environments = {
          DISCORD_APPLICATION_ID = cfg.discordApplicationId;
          DISCORD_CHANNEL_IDS = cfg.discordChannelIds;
          FILES_DIR = "/files";
          TMP_DIR = "/tmp";
          COOKIES_DIR = "/cookies";
          HOST = cfg.publicUrl;
          PORT = toString cfg.port;
          QUICKSYNC = "true";
          INSTAGRAM_USERNAME = "spam@trev.xyz";
          REDDIT_USERNAME = "spotemo7";
          TIKTOK_USERNAME = "embedder@trev.xyz";
          X_USERNAME = "embedder@trev.xyz";
        };
        secrets = [
          {
            inherit (cfg.cookiesSecret) ref;
            type = "env";
            target = "COOKIES_KEY";
          }
          {
            inherit (cfg.discordSecret) ref;
            type = "env";
            target = "DISCORD_TOKEN";
          }
          {
            inherit (cfg.instagramSecret) ref;
            type = "env";
            target = "INSTAGRAM_PASSWORD";
          }
          {
            inherit (cfg.redditSecret) ref;
            type = "env";
            target = "REDDIT_PASSWORD";
          }
          {
            inherit (cfg.tiktokSecret) ref;
            type = "env";
            target = "TIKTOK_PASSWORD";
          }
          {
            inherit (cfg.xSecret) ref;
            type = "env";
            target = "X_PASSWORD";
          }
        ];
        volumes = [
          "${cfg.filesPath}:/files"
          "${volumes.discord-embedder.ref}:/tmp"
          "${volumes.discord-embedder-cookies.ref}:/cookies:U"
        ];
        publishPorts = [ "${toString cfg.port}:${toString cfg.port}" ];
      };

      volumes.discord-embedder = { };
      volumes.discord-embedder-cookies = { };
    };
  };
}
