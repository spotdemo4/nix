{
  config,
  lib,
  pkgs,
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
  cfg = config.trev.niks3-server;
  owners = {
    github = {
      issuer = "https://token.actions.githubusercontent.com";
      owners = [ "spotdemo4" ];
    };
    trevzip = {
      issuer = "https://trev.zip/api/actions";
      owners = [
        "trev"
        "llc"
        "template"
      ];
    };
  };
  secret = file: {
    inherit file;
    owner = config.services.niks3.user;
    inherit (config.services.niks3) group;
  };
in
{
  options.trev.niks3-server = {
    enable = mkEnableOption "Niks3 server";

    domain = mkOption {
      type = types.str;
      default = "niks3.trev.zip";
      description = "Domain routed to Niks3.";
    };

    port = mkOption {
      type = types.port;
      default = 5751;
      description = "Port Niks3 listens on.";
    };
  };

  config = mkIf cfg.enable {
    trev.proxy.routes.niks3 = {
      domains = [ cfg.domain ];
      inherit (cfg) port;
    };

    age.secrets = {
      niks3-api-token = secret (self + /secrets/niks3.age);
      niks3-signing-key = secret (self + /secrets/niks3-signing-key.age);
      garage-nix-key = secret (self + /secrets/garage-nix-key.age);
      garage-nix-secret = secret (self + /secrets/garage-nix-secret.age);
    };

    services.niks3 = {
      enable = true;
      package = pkgs.trev.niks3;
      serverPackage = pkgs.trev.niks3;

      # trev-proxy reaches it on the host's LAN address
      httpAddr = "0.0.0.0:${toString cfg.port}";

      # A local database reached over the Unix socket with peer authentication
      database.createLocally = true;

      cacheUrl = "https://nix.trev.zip";
      s3 = {
        endpoint = "s3.trev.zip";
        bucket = "nix";
        accessKeyFile = config.age.secrets.garage-nix-key.path;
        secretKeyFile = config.age.secrets.garage-nix-secret.path;
      };

      apiTokenFile = config.age.secrets.niks3-api-token.path;
      signKeyFiles = [ config.age.secrets.niks3-signing-key.path ];

      oidc.providers = lib.mapAttrs (_: provider: {
        inherit (provider) issuer;
        audience = "https://${cfg.domain}";
        boundClaims.repository_owner = provider.owners;
      }) owners;

      # niks3 only collects by age, so this bounds the bucket's size
      gc = {
        enable = true;
        olderThan = "336h"; # 14 days
      };
    };

    systemd.services.niks3-gc.serviceConfig.TimeoutStartSec = "2h";

    # The database was restored from the postgres:18 container
    services.postgresql.package = pkgs.postgresql_18;
  };
}
