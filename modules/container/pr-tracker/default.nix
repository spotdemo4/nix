{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    boolToString
    concatStringsSep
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
  inherit (config.virtualisation.quadlet) volumes;
  cfg = config.trev.containers.pr-tracker;
in
{
  options.trev.containers.pr-tracker = {
    enable = mkEnableOption "pr-tracker server container";

    image = mkImageOption "trev.zip/llc/pr-tracker/server:1.0.3@sha256:b91080024196d103ff8300d4912958e7f10441ad1bce0bec8e5dc5077a686d3e";

    domain = mkOption {
      type = types.str;
      default = "pr-tracker.trev.zip";
      description = "Domain routed to pr-tracker.";
    };

    port = mkOption {
      type = types.port;
      default = 8081;
      description = "pr-tracker TCP and UDP port published on the host.";
    };

    certificateDirectory = mkOption {
      type = types.str;
      default = "/mnt/certs/${cfg.domain}";
      defaultText = lib.literalExpression ''"/mnt/certs/''${config.trev.containers.pr-tracker.domain}"'';
      description = ''
        Host directory with the `cert.pem` and `key.pem` for `domain`, as trev-proxy exports them.
        The certificate must cover only `domain`: the gateway passes pr-tracker's connections
        through, so a browser would send requests for any other name it covers to pr-tracker.
      '';
    };

    certificateGid = mkOption {
      type = types.int;
      default = 1000;
      description = "GID that can read `key.pem` in `certificateDirectory`.";
    };

    signupEnabled = mkOption {
      type = types.bool;
      default = false;
      description = "Whether new pr-tracker accounts can be created.";
    };

    trustedProxyCIDRs = mkOption {
      type = types.listOf types.str;
      default = [ "10.10.10.105/32" ];
      description = "Proxy CIDRs that send a PROXY protocol header with every TCP connection and QUIC datagram.";
    };

    encryptionKeySecret = mkOption {
      type = secretType;
      default = {
        ref = "pr-tracker-encryption-key";
        file = self + /secrets/pr-tracker-encryption-key.age;
      };
      description = "pr-tracker secret used to encrypt saved forge API keys.";
    };

    volumeName = mkOption {
      type = types.str;
      default = "pr-tracker";
      description = "Name of the persistent pr-tracker data volume.";
    };
  };

  config = mkIf cfg.enable {
    # pr-tracker terminates TLS itself, for QUIC and WebTransport, so the
    # gateway passes TLS and QUIC through and tells it the client's address
    # with PROXY headers, which it requires from trustedProxyCIDRs.
    trev.proxy.routes.pr-tracker = {
      domains = [ cfg.domain ];
      inherit (cfg) port;
      passthrough = true;
      http3 = true;
      proxyProtocol = true;
      quicProxyProtocol = true;
    };

    virtualisation.quadlet = {
      secrets.${cfg.encryptionKeySecret.ref} = cfg.encryptionKeySecret;

      containers.pr-tracker.containerConfig = mkContainer {
        image = cfg.image;
        pull = "missing";
        user = "65532";
        group = "65532";
        addGroups = [ (toString cfg.certificateGid) ];
        # The server advertises HTTP/3 on its own port, so it listens on 443
        # like the gateway; that needs no capability inside its network.
        sysctl."net.ipv4.ip_unprivileged_port_start" = "0";
        # The SQLite database lives under $XDG_CONFIG_HOME/pr-tracker.
        environments = {
          XDG_CONFIG_HOME = "/data";
          PORT = "443";
          TLS_CERT = "/certs/cert.pem";
          TLS_KEY = "/certs/key.pem";
          SIGNUP_ENABLED = boolToString cfg.signupEnabled;
          TRUSTED_PROXY_CIDRS = concatStringsSep "," cfg.trustedProxyCIDRs;
        };
        volumes = [
          "${volumes.${cfg.volumeName}.ref}:/data:U"
          "${cfg.certificateDirectory}:/certs:ro"
        ];
        secrets = [
          {
            inherit (cfg.encryptionKeySecret) ref;
            type = "env";
            target = "ENCRYPTION_KEY";
          }
        ];
        publishPorts = [
          "${toString cfg.port}:443/tcp"
          "${toString cfg.port}:443/udp"
        ];
      };

      volumes.${cfg.volumeName} = { };
    };

    # The server only reads its certificate at startup. The gateway writes
    # key.pem after cert.pem when it renews them, so a change to key.pem means
    # both are new.
    systemd.paths.pr-tracker-certificate = {
      description = "Watch the pr-tracker certificate for renewals";
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "${cfg.certificateDirectory}/key.pem";
    };

    systemd.services.pr-tracker-certificate = {
      description = "Restart pr-tracker to load its renewed certificate";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe' pkgs.systemd "systemctl"} try-restart pr-tracker.service";
      };
    };
  };
}
