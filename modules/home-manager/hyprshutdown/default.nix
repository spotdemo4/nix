{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Start hyprshutdown in its own session after a short delay, so the shell
  # that ran the alias redraws its prompt before hyprshutdown asks windows to
  # close. Otherwise kitty sees the shell mid-command and asks to confirm.
  hyprshutdown =
    label: postCmd:
    "setsid -f sh -c \"sleep 1; exec hyprshutdown --top-label '${label}' --post-cmd '${postCmd}'\" >/dev/null 2>&1";
in
{
  options.trev.programs.hyprshutdown.enable = lib.mkEnableOption "Trev's Hyprshutdown configuration";

  config = lib.mkIf config.trev.programs.hyprshutdown.enable {
    home.packages = with pkgs; [
      hyprshutdown
    ];

    home.shellAliases = {
      shutdown = hyprshutdown "Shutting down..." "shutdown --poweroff 0";
      reboot = hyprshutdown "Rebooting..." "reboot";
    };
  };
}
