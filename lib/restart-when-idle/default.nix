# Lets a switch leave a busy service running, and restarts it later, once it's idle. Shared by
# the NixOS module (modules/nixos/restart-when-idle) and home-manager services.
{ lib, pkgs }:
{
  # the service's name, without .service
  name,
  # command that succeeds while the service is idle
  idleCheck,
  # whether the service runs in the user's service manager
  user ? false,
  systemd ? pkgs.systemd,
  interval ? 60,
  quietChecks ? 2,
}:
let
  watch = pkgs.writeShellApplication {
    name = "restart-when-idle-${name}";
    runtimeInputs = [
      pkgs.coreutils
      systemd
    ];
    text = ''
      UNIT=${lib.escapeShellArg "${name}.service"}
      SCOPE=${if user then "--user" else "--system"}
      # gone after a reboot, like the service it's about
      STAMP=${
        if user then "\"$XDG_RUNTIME_DIR\"" else "/run"
      }/restart-when-idle/${lib.escapeShellArg name}
      INTERVAL=${toString interval}
      QUIET_CHECKS=${toString quietChecks}
      IDLE_CHECK=${lib.escapeShellArg idleCheck}
    ''
    + builtins.readFile ./watch.sh;
  };
in
{
  # The service's ExecStartPost. A failure doesn't stop the service, and the system's services
  # run it as root whatever user they have.
  startHook = "-${lib.optionalString (!user) "+"}${lib.getExe watch} --record";
  # ExecStart of the service that restarts it
  watch = lib.getExe watch;
}
