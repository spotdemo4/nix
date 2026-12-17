{
  self,
  config,
  lib,
  ...
}:
let
  inherit (lib)
    concatStringsSep
    mkEnableOption
    mkIf
    mkOption
    types
    ;
  inherit (import (self + /lib/container) { inherit lib; })
    mkContainer
    mkImageOption
    ;
  cfg = config.trev.containers.nix-shield;
in
{
  options.trev.containers.nix-shield = {
    enable = mkEnableOption "nix-shield container";

    image = mkImageOption "trev.zip/llc/nix-shield:0.5.0@sha256:042c6a7a51c7cfc62d01a121bac6ae34697f5eb2b1303e06238f8574d0f0a71a";

    allowedIPs = mkOption {
      type = types.listOf types.str;
      default = [ "10.10.10.105" ];
      description = "IP addresses nix-shield is allowed to fetch from in addition to public addresses.";
    };

    domain = mkOption {
      type = types.str;
      default = "nix-shield.trev.zip";
      description = "Domain routed to nix-shield.";
    };

    shieldsUrl = mkOption {
      type = types.str;
      default = "https://shields.trev.zip";
      description = "Base URL of the Shields instance that shortcut badges redirect to.";
    };

    port = mkOption {
      type = types.port;
      default = 3000;
      description = "nix-shield port published on the host.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.nix-shield = {
      domains = [ cfg.domain ];
      inherit (cfg) port;
      compress = [
        "zstd"
        "br"
        "gzip"
      ];
    };

    virtualisation.quadlet.containers.nix-shield.containerConfig = mkContainer {
      inherit (cfg) image;
      pull = "missing";
      publishPorts = [ "${toString cfg.port}:3000" ];
      environments = {
        NIX_SHIELD_ALLOWED_IPS = concatStringsSep "," cfg.allowedIPs;
        NIX_SHIELD_SHIELDS_URL = cfg.shieldsUrl;
      };
    };
  };
}
