{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (lib)
    all
    concatStringsSep
    elem
    filterAttrs
    getExe
    hasInfix
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalAttrs
    optionals
    recursiveUpdate
    types
    unique
    ;
  inherit (import (self + /lib/container) { inherit lib; })
    mkContainer
    mkImageOption
    networks
    ;
  inherit (config.virtualisation.quadlet) volumes;

  cfg = config.trev.containers.forgejo-runner;
  enabledInstances = filterAttrs (_: instance: instance.enable) cfg.instances;
  settingsFormat = pkgs.formats.yaml { };
  refs = mapAttrsToList (_: instance: instance.ref) enabledInstances;
  volumeNames = mapAttrsToList (_: instance: instance.volumeName) enabledInstances;

  # also the cache server's default, so it matches the runners' cache proxies
  image = "code.forgejo.org/forgejo/runner:13.3.0@sha256:99467ac759767c1e47088d766dc452d70a64cd737b077e9a374cf97927c2f015";

  # one cache server shared by every instance, so actions/cache entries saved by a job
  # on one runner are found by jobs on the others
  cache = cfg.cacheServer;
  cacheRef = "forgejo-runner-cache";
  cacheSecretService = "forgejo-runner-cache-secret";
  cacheSecretFile = "/var/lib/forgejo-runner-cache/secret";
  # the runners' cache proxies and the server authenticate to each other with this secret;
  # it never leaves the host, so generate it here instead of keeping it in agenix
  generateCacheSecret = pkgs.writeShellApplication {
    name = "forgejo-runner-cache-secret";
    runtimeInputs = [ pkgs.openssl ];
    text = ''
      if [ ! -s ${cacheSecretFile} ]; then
        umask 077
        mkdir -p "$(dirname ${cacheSecretFile})"
        openssl rand -hex 64 > ${cacheSecretFile}
      fi
    '';
  };
  cacheSettings.secret_url = "file:/cache-secret";
  entrypoint = pkgs.writeText "forgejo-runner-entrypoint.sh" ''
    set -eu

    : "''${TOKEN:?TOKEN must be set}"
    : "''${FORGEJO_INSTANCE_URL:?FORGEJO_INSTANCE_URL must be set}"
    : "''${FORGEJO_RUNNER_NAME:?FORGEJO_RUNNER_NAME must be set}"
    : "''${CONFIG_FILE:?CONFIG_FILE must be set}"

    cd /data

    if [ ! -s /data/.runner ]; then
      set -- register \
        --no-interactive \
        --instance "$FORGEJO_INSTANCE_URL" \
        --token "$TOKEN" \
        --name "$FORGEJO_RUNNER_NAME" \
        --config "$CONFIG_FILE"

      if [ -n "''${FORGEJO_RUNNER_LABELS:-}" ]; then
        set -- "$@" --labels "$FORGEJO_RUNNER_LABELS"
      fi

      forgejo-runner "$@"
    fi

    exec forgejo-runner daemon --config "$CONFIG_FILE"
  '';
in
{
  options.trev.containers.forgejo-runner = {
    enable = mkEnableOption "Forgejo runner container instances";

    cacheServer = {
      enable = mkEnableOption "one actions/cache server shared by every instance, instead of one per instance";

      image = mkImageOption image;

      port = mkOption {
        type = types.port;
        default = 8099;
        description = "Port the cache server listens on, published on the host's loopback only.";
      };
    };

    instances = mkOption {
      default = { };
      description = "Forgejo runner container instances.";
      type = types.attrsOf (
        types.submodule (
          { name, ... }:
          {
            options = {
              enable = mkEnableOption "the ${name} Forgejo runner container";

              image = mkImageOption image;

              url = mkOption {
                type = types.str;
                default = "";
                description = "Forgejo instance URL.";
              };

              tokenFile = mkOption {
                type = types.str;
                default = "";
                description = "Environment file containing TOKEN.";
              };

              name = mkOption {
                type = types.str;
                default = name;
                description = "Runner name registered with Forgejo.";
              };

              labels = mkOption {
                type = types.listOf types.str;
                default = [ ];
                description = "Runner labels registered with Forgejo.";
              };

              capacity = mkOption {
                type = types.ints.positive;
                default = 1;
                description = "Maximum number of concurrent jobs.";
              };

              settings = mkOption {
                inherit (settingsFormat) type;
                default = { };
                description = "Additional Forgejo runner configuration.";
              };

              dockerSocket = mkOption {
                type = types.str;
                default = "/run/docker.sock";
                description = "Host rootful Docker socket exposed to the runner.";
              };

              inherit networks;

              volumeName = mkOption {
                type = types.str;
                default = "forgejo-runner-${name}";
                description = "Name of the generated persistent data volume.";
              };

              ref = mkOption {
                type = types.str;
                default = "forgejo-runner-${name}";
                description = "Reference name for the Forgejo runner container.";
              };
            };
          }
        )
      );
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions =
        mapAttrsToList (name: instance: {
          assertion = instance.url != "";
          message = "trev.containers.forgejo-runner.instances.${name}.url must be set";
        }) enabledInstances
        ++ mapAttrsToList (name: instance: {
          assertion = instance.tokenFile != "";
          message = "trev.containers.forgejo-runner.instances.${name}.tokenFile must be set";
        }) enabledInstances
        ++ mapAttrsToList (name: instance: {
          assertion = hasInfix "@sha256:" instance.image;
          message = "trev.containers.forgejo-runner.instances.${name}.image must be pinned by digest";
        }) enabledInstances
        ++ [
          {
            assertion = enabledInstances == { } || config.virtualisation.docker.enable;
            message = "Enabled Forgejo runner instances require virtualisation.docker.enable.";
          }
          {
            assertion = builtins.length refs == builtins.length (unique refs);
            message = "Enabled Forgejo runner instances must have unique refs";
          }
          {
            assertion = builtins.length volumeNames == builtins.length (unique volumeNames);
            message = "Enabled Forgejo runner instances must have unique volume names";
          }
          {
            assertion = !cache.enable || hasInfix "@sha256:" cache.image;
            message = "trev.containers.forgejo-runner.cacheServer.image must be pinned by digest";
          }
          {
            # the cache server is only published on the host's loopback
            assertion =
              !cache.enable
              || all (instance: elem "host" instance.networks) (builtins.attrValues enabledInstances);
            message = "trev.containers.forgejo-runner.cacheServer requires every enabled instance to use the host network";
          }
        ];
    }

    (mkIf (enabledInstances != { }) {
      virtualisation.quadlet = {
        containers = mapAttrs' (
          name: instance:
          let
            configFile = settingsFormat.generate "forgejo-runner-${name}.yaml" (
              recursiveUpdate instance.settings (
                {
                  runner = {
                    file = "/data/.runner";
                    inherit (instance) capacity labels;
                  };
                  container.docker_host = "unix:///var/run/docker.sock";
                }
                // optionalAttrs cache.enable {
                  cache = cacheSettings // {
                    external_server = "http://127.0.0.1:${toString cache.port}/";
                  };
                }
              )
            );
          in
          nameValuePair instance.ref {
            containerConfig = mkContainer {
              inherit (instance) image;
              pull = "missing";
              entrypoint = "/bin/sh";
              exec = [ "/entrypoint.sh" ];
              environments = {
                CONFIG_FILE = "/config.yaml";
                FORGEJO_INSTANCE_URL = instance.url;
                FORGEJO_RUNNER_LABELS = concatStringsSep "," instance.labels;
                FORGEJO_RUNNER_NAME = instance.name;
              };
              environmentFiles = optional (instance.tokenFile != "") instance.tokenFile;
              volumes = [
                "${instance.dockerSocket}:/var/run/docker.sock"
                "${configFile}:/config.yaml:ro"
                "${entrypoint}:/entrypoint.sh:ro"
                "${volumes.${instance.volumeName}.ref}:/data"
              ]
              ++ optional cache.enable "${cacheSecretFile}:/cache-secret:ro";
              inherit (instance) networks;
              user = "0";
              workdir = "/data";
            };

            # the runner needs the secret file to start, but can run jobs without the cache server
            unitConfig = {
              Requires = [
                "docker.service"
                "docker.socket"
              ]
              ++ optional cache.enable "${cacheSecretService}.service";
              Wants = optional cache.enable "${cacheRef}.service";
              After = [
                "docker.service"
                "docker.socket"
              ]
              ++ optionals cache.enable [
                "${cacheSecretService}.service"
                "${cacheRef}.service"
              ];
              PartOf = "docker.service docker.socket";
            };
          }
        ) enabledInstances;

        volumes = mapAttrs' (_: instance: nameValuePair instance.volumeName { }) enabledInstances;
      };
    })

    (mkIf (cache.enable && enabledInstances != { }) {
      systemd.services.${cacheSecretService} = {
        description = "Generate the secret shared by the Forgejo runners and their cache server";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = getExe generateCacheSecret;
        };
      };

      virtualisation.quadlet = {
        containers.${cacheRef} = {
          containerConfig = mkContainer {
            inherit (cache) image;
            pull = "missing";
            entrypoint = "/bin/forgejo-runner";
            exec = [
              "cache-server"
              "--config"
              "/config.yaml"
            ];
            volumes = [
              "${
                settingsFormat.generate "forgejo-runner-cache.yaml" {
                  cache = cacheSettings // {
                    dir = "/data";
                    inherit (cache) port;
                  };
                }
              }:/config.yaml:ro"
              "${cacheSecretFile}:/cache-secret:ro"
              "${volumes.${cacheRef}.ref}:/data"
            ];
            publishPorts = [ "127.0.0.1:${toString cache.port}:${toString cache.port}" ];
            user = "0";
          };

          unitConfig = {
            Requires = "${cacheSecretService}.service";
            After = "${cacheSecretService}.service";
          };
        };

        volumes.${cacheRef} = { };
      };
    })
  ]);
}
