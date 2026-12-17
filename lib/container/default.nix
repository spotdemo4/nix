{ lib }:
let
  inherit (lib) mkOption types;
  toLabel = import ../label;
  toStructuredSecret =
    {
      ref,
      type ? null,
      target ? null,
      uid ? null,
      gid ? null,
      mode ? null,
    }:
    if
      type != null
      && !builtins.elem type [
        "mount"
        "env"
      ]
    then
      throw "container secret type must be either mount or env"
    else if type == "env" && (uid != null || gid != null || mode != null) then
      throw "container secret uid, gid, and mode options require type = mount"
    else
      let
        attrs = {
          inherit
            type
            target
            uid
            gid
            mode
            ;
        };
        options =
          builtins.concatMap (name: lib.optional (attrs.${name} != null) "${name}=${toString attrs.${name}}")
            [
              "type"
              "target"
              "uid"
              "gid"
              "mode"
            ];
      in
      lib.concatStringsSep "," ([ ref ] ++ options);
  toSecret = secret: if builtins.isString secret then secret else toStructuredSecret secret;
  toContentPath =
    path:
    builtins.path {
      inherit path;
      name = baseNameOf (builtins.unsafeDiscardStringContext (toString path));
    };
in
{
  inherit toContentPath;

  mkContainer =
    config:
    config
    // lib.optionalAttrs ((config ? labels) && builtins.isAttrs config.labels) {
      labels = toLabel { attrs = config.labels; };
    }
    // lib.optionalAttrs (config ? secrets) {
      secrets = map toSecret config.secrets;
    };

  # Units for a container that reads the `cert.pem` and `key.pem` trev-proxy exports to
  # `directory` only at startup: set `unitConfig` on the container, and `paths` and `services`
  # in `systemd`. The container waits for `key.pem` rather than failing without it, since the
  # gateway may export a new certificate after this host switches, and restarts when a renewal
  # replaces it. The gateway writes `key.pem` after `cert.pem`, so a change to `key.pem` means
  # both are new.
  mkCertificateWatch =
    {
      pkgs,
      name,
      directory,
    }:
    let
      keyFile = "${directory}/key.pem";
      unit = "${name}.service";
      systemctl = lib.getExe' pkgs.systemd "systemctl";
    in
    {
      unitConfig.ConditionPathExists = keyFile;

      paths."${name}-certificate" = {
        description = "Watch the ${name} certificate";
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathChanged = keyFile;
      };

      services."${name}-certificate" = {
        description = "Start or restart ${name} to load its certificate";
        serviceConfig.Type = "oneshot";
        # A start skipped because the certificate was missing leaves ConditionResult=no; a
        # container stopped on purpose keeps the yes from its last start, and stays stopped.
        script = ''
          if [ "$(${systemctl} show --property ConditionResult --value ${unit})" = no ]; then
            ${systemctl} start --no-block ${unit}
          else
            ${systemctl} try-restart --no-block ${unit}
          fi
        '';
      };
    };

  mkImageOption =
    default:
    mkOption {
      inherit default;
      type = types.str;
      description = "Container image reference.";
    };

  networks = mkOption {
    type = types.listOf types.str;
    default = [ ];
    description = "Quadlet network references to attach to the container.";
  };

  publishPorts = mkOption {
    type = types.listOf types.str;
    default = [ ];
    description = "Ports to publish from the container.";
  };

  args = mkOption {
    type = types.listOf types.str;
    default = [ ];
    description = "Additional arguments passed to the container application.";
  };

  secretType = types.submodule (import ../secrets/secret.nix);
}
