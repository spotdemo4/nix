# Keeps switches from interrupting services in the middle of their work: a switch leaves these
# running when they changed, and a watcher restarts each one once it's idle.
#
# Only for services that can't tell when to restart by themselves. The CI workers
# (modules/nixos/ci-microvm) can, between two jobs, which leaves no window for a job to start
# right before the restart.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  restartWhenIdle = import (self + /lib/restart-when-idle) { inherit lib pkgs; };
in
{
  options.trev.restartWhenIdle = lib.mkOption {
    default = { };
    example = lib.literalExpression ''{ my-runner.idleCheck = "''${check}/bin/my-runner-idle"; }'';
    description = "Services, by name, that a switch leaves running until they're idle.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          idleCheck = lib.mkOption {
            type = lib.types.str;
            description = "Path of a program that succeeds while the service is idle, run as root.";
          };

          interval = lib.mkOption {
            type = lib.types.ints.positive;
            default = 60;
            description = "Seconds between checks.";
          };

          quietChecks = lib.mkOption {
            type = lib.types.ints.positive;
            default = 2;
            description = "How many checks in a row have to find the service idle before it restarts.";
          };
        };
      }
    );
  };

  config.systemd.services = lib.mkMerge (
    lib.mapAttrsToList (
      name: service:
      let
        inherit
          (restartWhenIdle {
            inherit name;
            inherit (service) idleCheck interval quietChecks;
            systemd = config.systemd.package;
          })
          startHook
          watch
          ;
      in
      {
        ${name} = {
          restartIfChanged = false;
          serviceConfig.ExecStartPost = [ startHook ];
        };

        "restart-when-idle-${name}" = {
          description = "Restart ${name} once it's idle after it changed";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "exec";
            ExecStart = watch;
            Restart = "always";
            RestartSec = 10;
          };
        };
      }
    ) config.trev.restartWhenIdle
  );
}
