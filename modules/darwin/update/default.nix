# nix-darwin counterpart of modules/nixos/update: keeps the host switched to origin/main of a
# checkout in /etc/nix-darwin, with the same update and listener scripts (lib/update).
#
# launchd stops a daemon whose plist changed when the system activates, which would kill an
# update in the middle of its own switch. So the daemons' plists only point at
# /run/current-system, and stay the same from one generation to the next.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.trev.update;
  stateDirectory = "/var/lib/trev-update";
  retryFile = "${stateDirectory}/retry";

  # idle while every check is, and always without any
  idleCheck = pkgs.writeShellApplication {
    name = "update-idle-check";
    text = lib.concatMapStringsSep "\n" (
      check: "${lib.escapeShellArgs check} || exit 1"
    ) cfg.gc.idle.checks;
  };
  # asks the running update to check again once it's done
  pendingFile = "${stateDirectory}/pending";
  updateLabel = "${config.launchd.labelPrefix}.update";
  listenerLabel = "${config.launchd.labelPrefix}.update-listener";
  updateLog = "/var/log/update.log";
  listenerLog = "/var/log/update-listener.log";
  gcLog = "/var/log/update-gc.log";
  # nix-darwin doesn't manage Nix itself (e.g. with Determinate), so use the installer's
  nixBin =
    if config.nix.enable then "${config.nix.package}/bin" else "/nix/var/nix/profiles/default/bin";

  switch = pkgs.writeShellApplication {
    name = "update-switch";
    runtimeInputs = [
      pkgs.coreutils
      config.system.build.darwin-rebuild
    ];
    text = ''
      PATH="$PATH:${nixBin}"

      echo "switching to the configuration in ${cfg.directory}"
      touch ${lib.escapeShellArg retryFile}
      for attempt in 1 2; do
        if darwin-rebuild switch --flake ${lib.escapeShellArg "${cfg.directory}#${cfg.hostname}"}; then
          rm -f ${lib.escapeShellArg retryFile}
          echo "update successful"
          # the listener isn't restarted by the switch (see above); it doesn't run the
          # update, so restarting it can't interrupt this one
          launchctl kickstart -k system/${listenerLabel} || true
          exit 0
        fi

        if [ "$attempt" -lt 2 ]; then
          sleep 1m
        fi
      done

      echo "update failed" >&2
      exit 1
    '';
  };

  collect = pkgs.writeShellApplication {
    name = "update-gc-collect";
    runtimeInputs = [ pkgs.sqlite ];
    text = ''
      PATH="$PATH:${nixBin}"
      # background priority, for both CPU and disk
      /usr/sbin/taskpolicy -b nix-collect-garbage ${lib.escapeShellArgs cfg.gc.options}
    ''
    + builtins.readFile ../../../lib/update/clean-build-traces.sh
    + lib.optionalString cfg.gc.optimise ''
      /usr/sbin/taskpolicy -b nix-store --optimise
    '';
  };

  updater = pkgs.writeShellApplication {
    name = "update-run";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
      pkgs.util-linux
    ];
    text =
      lib.replaceStrings
        [
          "@directory@"
          "@stateDirectory@"
          "@retryFile@"
          "@wrapper@"
          "@inhibit@"
          "@switch@"
        ]
        [
          (lib.escapeShellArg cfg.directory)
          (lib.escapeShellArg stateDirectory)
          (lib.escapeShellArg retryFile)
          (lib.escapeShellArgs cfg.wrapper)
          (lib.escapeShellArgs [
            "/usr/bin/caffeinate"
            "-i"
          ])
          (lib.getExe switch)
        ]
        (builtins.readFile ../../../lib/update/update.sh);
  };

  # what the garbage collection daemon runs, once a day
  gc = pkgs.writeShellApplication {
    name = "update-gc";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      mkdir -p ${lib.escapeShellArg stateDirectory}
    ''
    +
      lib.replaceStrings
        [
          "@stateDirectory@"
          "@retryFile@"
          "@intervalDays@"
          "@waitForIdle@"
          "@idleMinutes@"
          "@idleCheck@"
          "@wrapper@"
          "@collect@"
        ]
        [
          (lib.escapeShellArg stateDirectory)
          (lib.escapeShellArg retryFile)
          (toString cfg.gc.intervalDays)
          (lib.boolToString cfg.gc.idle.enable)
          (toString cfg.gc.idle.minutes)
          (lib.getExe idleCheck)
          (lib.escapeShellArgs cfg.wrapper)
          (lib.getExe collect)
        ]
        (builtins.readFile ../../../lib/update/gc.sh);
  };

  # what the update daemon runs, by the fallback interval or when the listener starts it
  updateDaemon = pkgs.writeShellApplication {
    name = "update-daemon";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      mkdir -p ${lib.escapeShellArg stateDirectory}
      # starting the daemon while it runs does nothing, so the listener leaves this file to
      # have it check again
      while true; do
        rm -f ${lib.escapeShellArg pendingFile}
        status=0
        ${lib.getExe updater} || status=$?
        if [ ! -e ${lib.escapeShellArg pendingFile} ]; then
          exit "$status"
        fi
      done
    '';
  };

  updateListener = pkgs.writeShellApplication {
    name = "update-listener";
    runtimeInputs = [ pkgs.ntfy-sh ];
    text =
      lib.replaceStrings
        [ "@ntfyUrl@" "@trigger@" ]
        [
          (lib.escapeShellArg cfg.ntfyUrl)
          (lib.getExe (
            pkgs.writeShellScriptBin "update-trigger" ''
              # the update always goes to origin/main, so it doesn't need the revision
              ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg stateDirectory}
              ${pkgs.coreutils}/bin/touch ${lib.escapeShellArg pendingFile}
              exec /bin/launchctl kickstart system/${updateLabel}
            ''
          ))
        ]
        (builtins.readFile ../../../lib/update/update-listener.sh);
  };

  # updates right away, in the terminal
  updateNow = pkgs.writeShellApplication {
    name = "update";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [ "$(id -u)" -ne 0 ]; then
        exec sudo "$0" "$@"
      fi
      mkdir -p ${lib.escapeShellArg stateDirectory}
      exec ${lib.getExe updater}
    '';
  };

  updateLogs = pkgs.writeShellApplication {
    name = "update-logs";
    text = ''
      exec tail -n 200 -F ${updateLog} ${listenerLog} ${gcLog}
    '';
  };

  daemonPath = lib.concatStringsSep ":" [
    "/run/current-system/sw/bin"
    nixBin
    "/usr/bin"
    "/bin"
    "/usr/sbin"
    "/sbin"
  ];
in
{
  options.trev.update = {
    enable = lib.mkEnableOption "host update script";

    hostname = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Hostname passed to darwin-rebuild.";
    };

    directory = lib.mkOption {
      type = lib.types.str;
      default = "/etc/nix-darwin";
      description = "Git checkout of this flake that updates switch to, owned by root.";
    };

    ntfyUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://ntfy.sh/spotdemo4-nix-main";
      description = "ntfy topic URL that announces new main branch revisions.";
    };

    fallbackInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24 * 60 * 60;
      description = "Seconds between update checks used to recover missed notifications.";
    };

    gc = {
      enable = lib.mkEnableOption "" // {
        default = true;
        description = ''
          Whether to collect garbage, and optimise the Nix store, once every
          {option}`trev.update.gc.intervalDays`, unless the last update failed.
        '';
      };

      idle = {
        enable = lib.mkEnableOption "" // {
          description = ''
            Whether to wait until the host has been idle for
            {option}`trev.update.gc.idle.minutes` before collecting garbage. Updates never
            wait.
          '';
        };

        minutes = lib.mkOption {
          type = lib.types.ints.positive;
          default = 15;
          description = "How long the host has to stay idle before garbage is collected.";
        };

        checks = lib.mkOption {
          type = lib.types.listOf (lib.types.nonEmptyListOf lib.types.str);
          default = [ ];
          description = ''
            Commands, each an argument list, that exit 0 while the host is idle, checked every
            minute. Without any, the host is always idle.
          '';
        };
      };

      intervalDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 7;
        description = "Days between garbage collections.";
      };

      options = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "--delete-older-than"
          "7d"
        ];
        description = "Options passed to nix-collect-garbage.";
      };

      optimise = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to optimise the Nix store after collecting garbage.";
      };
    };

    wrapper = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = lib.literalExpression ''[ "/usr/bin/nice" ]'';
      description = ''
        Command prefix that switches and garbage collections run under, e.g. to keep other work
        off the host meanwhile.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment = {
      systemPackages = [
        updateNow
        updateLogs
        updateDaemon
        updateListener
      ]
      ++ lib.optional cfg.gc.enable gc;

      etc."newsyslog.d/update.conf".text = ''
        # logfilename  [owner:group]  mode count size when flags
        ${updateLog}  root:wheel  644  3     10240 *    NJ
        ${listenerLog}  root:wheel  644  3     10240 *    NJ
        ${gcLog}  root:wheel  644  3     10240 *    NJ
      '';
    };

    launchd.daemons = {
      update = {
        command = "/run/current-system/sw/bin/update-daemon";
        environment.PATH = daemonPath;
        serviceConfig = {
          Label = updateLabel;
          StartInterval = cfg.fallbackInterval;
          StandardOutPath = updateLog;
          StandardErrorPath = updateLog;
        };
      };

      update-listener = {
        command = "/run/current-system/sw/bin/update-listener";
        environment.PATH = daemonPath;
        serviceConfig = {
          Label = listenerLabel;
          RunAtLoad = true;
          KeepAlive = true;
          ThrottleInterval = 10;
          StandardOutPath = listenerLog;
          StandardErrorPath = listenerLog;
        };
      };
    }
    // lib.optionalAttrs cfg.gc.enable {
      update-gc = {
        command = "/run/current-system/sw/bin/update-gc";
        environment.PATH = daemonPath;
        serviceConfig = {
          Label = "${config.launchd.labelPrefix}.update-gc";
          StartInterval = 24 * 60 * 60;
          StandardOutPath = gcLog;
          StandardErrorPath = gcLog;
        };
      };
    };
  };
}
