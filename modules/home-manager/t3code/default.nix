{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  cfg = config.trev.services.t3code;

  # T3 Code holds a sleep inhibitor while its agents work, or wait for background work or a pull
  # request's checks, and for a minute after (its "keep awake while agents work" setting, which
  # has to stay on for this).
  idleCheck = pkgs.writeShellApplication {
    name = "t3code-idle";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      # Where logind doesn't let the user take one, T3 Code couldn't either, so its absence
      # wouldn't mean anything
      if ! systemd-inhibit --what=sleep --who="T3 Code idle check" \
        --why="Checking that inhibitors work" --mode=block true; then
        echo "can't take sleep inhibitors, so can't tell whether T3 Code is idle" >&2
        exit 1
      fi
      # logind lists each inhibitor as [what, who, why, mode, uid, pid]
      inhibitors=$(busctl call --json=short org.freedesktop.login1 /org/freedesktop/login1 \
        org.freedesktop.login1.Manager ListInhibitors)
      held=0
      jq -e --argjson uid "$(id -u)" \
        'any(.data[0][]; .[1] == "T3 Code" and .[3] == "block" and .[4] == $uid)' \
        <<<"$inhibitors" >/dev/null || held=$?
      # jq -e exits 1 when none is held, 0 when one is, and higher when it fails
      ((held == 1))
    '';
  };

  restart = import (self + /lib/restart-when-idle) { inherit lib pkgs; } {
    name = "t3code";
    user = true;
    idleCheck = lib.getExe idleCheck;
  };
in
{
  options.trev.services.t3code = {
    enable = lib.mkEnableOption "T3 Code server";

    package = lib.mkPackageOption pkgs [ "trev" "t3code" ] { };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address on which the T3 Code server listens.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3773;
      description = "Port on which the T3 Code server listens.";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.t3code = {
      enable = true;
      inherit (cfg) package;
    };

    systemd.user.services = {
      t3code = {
        Unit = {
          Description = "T3 Code server";
          # Restarting stops every agent, so a switch leaves it running, and
          # t3code-restart-when-idle restarts it once no agent is working
          X-SwitchMethod = "keep-old";
        };

        Service = {
          Type = "simple";
          WorkingDirectory = config.home.homeDirectory;
          Environment = [ "T3CODE_HOME=${config.home.homeDirectory}/.t3" ];
          ExecStart = "${lib.getExe' cfg.package "t3"} serve --host ${lib.escapeShellArg cfg.host} --port ${toString cfg.port}";
          ExecStartPost = restart.startHook;
          KillMode = "mixed";
          OOMPolicy = "continue";
          Restart = "always";
          RestartSec = 5;
        };

        Install.WantedBy = [ "default.target" ];
      };

      t3code-restart-when-idle = {
        Unit.Description = "Restart the T3 Code server once it's idle after it changed";

        Service = {
          Type = "exec";
          ExecStart = restart.watch;
          Restart = "always";
          RestartSec = 10;
        };

        Install.WantedBy = [ "default.target" ];
      };
    };
  };
}
