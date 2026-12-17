# nix-darwin counterpart of modules/nixos/rayfish: runs the Rayfish mesh VPN daemon as a root
# launchd daemon, as upstream's standalone macOS install does, and joins its network (see
# lib/rayfish/options.nix). Its config lives in /var/root/Library/Application Support/rayfish.
{
  config,
  lib,
  ...
}:
let
  cfg = config.trev.rayfish;
  daemonLog = "/var/log/rayfish.log";
  setupLog = "/var/log/rayfish-setup.log";
in
{
  imports = [ ../../../lib/rayfish/options.nix ];

  config = lib.mkIf cfg.enable {
    launchd.daemons = {
      # Adapted from upstream's contrib/com.rayfish.vpn.plist
      rayfish = {
        command = "${lib.getExe cfg.package} daemon";
        serviceConfig = {
          Label = "com.rayfish.vpn";
          RunAtLoad = true;
          KeepAlive = true;
          StandardOutPath = daemonLog;
          StandardErrorPath = daemonLog;
        };
      };

      rayfish-setup = lib.mkIf (cfg.joinKeyFile != null || cfg.trustPeers) {
        command = lib.getExe cfg.setup;
        serviceConfig = {
          Label = "com.rayfish.setup";
          RunAtLoad = true;
          # launchd has no ordering, so retry until the daemon answers and the join succeeds
          KeepAlive.SuccessfulExit = false;
          ThrottleInterval = 30;
          StandardOutPath = setupLog;
          StandardErrorPath = setupLog;
        };
      };
    };

    environment.etc."newsyslog.d/rayfish.conf".text = ''
      # logfilename  [owner:group]  mode count size when flags
      ${daemonLog}  root:wheel  644  3     10240 *    NJ
      ${setupLog}  root:wheel  644  3     1024  *    NJ
    '';
  };
}
