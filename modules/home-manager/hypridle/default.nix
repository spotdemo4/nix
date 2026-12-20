{
  config,
  lib,
  pkgs,
  ...
}:
let
  touch = lib.getExe' pkgs.coreutils "touch";
  rm = lib.getExe' pkgs.coreutils "rm";
  # Kept while the user hasn't touched the keyboard or mouse for 5 minutes, even while
  # something holds an idle inhibitor (an agent at work, a video, the bar's toggle), for the
  # NixOS updater's idle check (trev.update.idle). With the inhibitors counted, an agent
  # that's always working kept the updater waiting for days.
  idleFile = "idle";
  # Kept while hypridle counts down to its suspend below, which inhibitors hold off, for
  # whatever has to stop before the host suspends, such as the desktop's CI
  # (hosts/desktop/ci.nix)
  suspendPendingFile = "suspend-pending";
in
{
  options.trev.services.hypridle.enable = lib.mkEnableOption "Trev's Hypridle configuration";

  config = lib.mkIf config.trev.services.hypridle.enable {
    services.hypridle = {
      enable = true;
      settings = {
        general = {
          lock_cmd = "pidof hyprlock || hyprlock";
          before_sleep_cmd = "loginctl lock-session";
          after_sleep_cmd = "hyprctl dispatch dpms on";
        };

        listener = [
          {
            timeout = 300; # 5 minutes
            ignore_inhibit = true;
            on-timeout = "${touch} \"$XDG_RUNTIME_DIR/${idleFile}\"";
            on-resume = "${rm} -f \"$XDG_RUNTIME_DIR/${idleFile}\"";
          }
          {
            timeout = 300; # 5 minutes
            on-timeout = "${touch} \"$XDG_RUNTIME_DIR/${suspendPendingFile}\"";
            on-resume = "${rm} -f \"$XDG_RUNTIME_DIR/${suspendPendingFile}\"";
          }
          {
            timeout = 600; # 10 minutes
            on-timeout = "loginctl lock-session";
          }
          {
            timeout = 900; # 15 minutes
            on-timeout = "hyprctl dispatch dpms off";
            on-resume = "hyprctl dispatch dpms on";
          }
          {
            timeout = 1800; # 30 minutes
            on-timeout = "systemctl suspend";
          }
        ];
      };
    };

    # a new hypridle starts out active, so it would never remove the files left by the last one
    systemd.user.services.hypridle.Service.ExecStartPre =
      "${rm} -f %t/${idleFile} %t/${suspendPendingFile}";
  };
}
