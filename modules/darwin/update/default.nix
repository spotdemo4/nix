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
  # under /etc, the current generation's updater, for runs of an older one to switch to
  currentUpdater = "trev-update/update";

  # idle while every check is, and always without any
  idleCheck = pkgs.writeShellApplication {
    name = "update-idle-check";
    text = lib.concatMapStringsSep "\n" (
      check: "${lib.escapeShellArgs check} || exit 1"
    ) cfg.idle.checks;
  };
  # asks the running update to check again once it's done
  pendingFile = "${stateDirectory}/pending";
  updateLabel = "${config.launchd.labelPrefix}.update";
  listenerLabel = "${config.launchd.labelPrefix}.update-listener";
  updateLog = "/var/log/update.log";
  listenerLog = "/var/log/update-listener.log";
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

  gc = pkgs.writeShellApplication {
    name = "update-gc";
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
          "@waitForIdle@"
          "@idleMinutes@"
          "@idleCheck@"
          "@wrapper@"
          "@inhibit@"
          "@switch@"
          "@gcEnable@"
          "@gcIntervalDays@"
          "@gc@"
          "@current@"
          "@holdDirectory@"
          "@ps@"
        ]
        [
          (lib.escapeShellArg cfg.directory)
          (lib.escapeShellArg stateDirectory)
          (lib.escapeShellArg retryFile)
          (lib.boolToString cfg.idle.enable)
          (toString cfg.idle.minutes)
          (lib.getExe idleCheck)
          (lib.escapeShellArgs cfg.wrapper)
          (lib.escapeShellArgs [
            "/usr/bin/caffeinate"
            "-i"
          ])
          (lib.getExe switch)
          (lib.boolToString cfg.gc.enable)
          (toString cfg.gc.intervalDays)
          (lib.getExe gc)
          (lib.escapeShellArg "/etc/${currentUpdater}")
          (lib.escapeShellArg cfg.holdDirectory)
          # the same as the CI workers'
          (lib.escapeShellArg "/bin/ps")
        ]
        (builtins.readFile ../../../lib/update/update.sh);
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
      exec ${lib.getExe updater} --now
    '';
  };

  updateLogs = pkgs.writeShellApplication {
    name = "update-logs";
    text = ''
      exec tail -n 200 -F ${updateLog} ${listenerLog}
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

    idle = {
      enable = lib.mkEnableOption "" // {
        description = ''
          Whether automatic updates wait until the host has been idle for
          {option}`trev.update.idle.minutes` before switching. The `update` command
          always updates right away.
        '';
      };

      minutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 15;
        description = "How long the host has to stay idle before an automatic update switches.";
      };

      checks = lib.mkOption {
        type = lib.types.listOf (lib.types.nonEmptyListOf lib.types.str);
        default = [ ];
        description = ''
          Commands, each an argument list, that exit 0 while the host is idle, checked every
          minute. Modules add their own, such as the CI workers' check that no job is running.
          Without any, the host is always idle.
        '';
      };
    };

    holdDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/run/trev-update/hold";
      readOnly = true;
      description = ''
        Directory where an automatic update holds off new CI jobs from its last idle check to
        the end of its switch, and the update command for its switch. CI workers start no job
        while a file in it names a running process.
      '';
    };

    gc = {
      enable = lib.mkEnableOption "" // {
        default = true;
        description = ''
          Whether automatic updates also collect garbage, and optimise the Nix store, once
          every {option}`trev.update.gc.intervalDays`. They do so after waiting for the host
          to be idle, and only after a successful switch.
        '';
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
      description = "Command prefix the switch runs under, e.g. to keep other work off the host while it switches.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment = {
      systemPackages = [
        updateNow
        updateLogs
        updateDaemon
        updateListener
      ];

      etc = {
        ${currentUpdater}.source = lib.getExe updater;

        "newsyslog.d/update.conf".text = ''
          # logfilename  [owner:group]  mode count size when flags
          ${updateLog}  root:wheel  644  3     10240 *    NJ
          ${listenerLog}  root:wheel  644  3     10240 *    NJ
        '';
      };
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
    };
  };
}
