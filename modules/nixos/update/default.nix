{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.trev.update;

  # The session is idle when none of busyInhibitors holds a blocking inhibitor, and the user
  # hasn't touched the keyboard or mouse for a while. hypridle keeps the idle file in the
  # user's runtime directory for that, even while something holds an idle inhibitor (see the
  # hypridle home-manager module).
  sessionCheck = pkgs.writeShellApplication {
    name = "update-session-idle";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.procps
      config.systemd.package
    ];
    text = ''
      # Not idle unless logind says none of them holds a blocking inhibitor. It lists each
      # one as [what, who, why, mode, uid, pid].
      inhibitors=$(busctl call --json=short org.freedesktop.login1 /org/freedesktop/login1 \
        org.freedesktop.login1.Manager ListInhibitors) || exit 1
      held=0
      jq -e --args 'any(.data[0][]; .[3] == "block" and IN(.[1]; $ARGS.positional[]))' \
        ${lib.escapeShellArgs cfg.gc.idle.busyInhibitors} <<<"$inhibitors" >/dev/null || held=$?
      # jq -e exits 1 when none is held, 0 when one is, and higher when it fails
      ((held == 1)) || exit 1
      uid=$(id -u ${lib.escapeShellArg cfg.user})
      # nothing tracks activity without hypridle, e.g. before the user logs in
      if ! pgrep -x -u "$uid" hypridle > /dev/null; then
        exit 0
      fi
      test -e "/run/user/$uid/idle"
    '';
  };
in
{
  options.trev.update = {
    enable = lib.mkEnableOption "host update script";

    hostname = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Hostname passed to nixos-rebuild.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "trev";
      description = "User that owns the NixOS checkout.";
    };

    ntfyUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://ntfy.sh/spotdemo4-nix-main";
      description = "ntfy topic URL that announces new main branch revisions.";
    };

    fallbackInterval = lib.mkOption {
      type = lib.types.str;
      default = "1d";
      description = "Interval between update checks used to recover missed notifications.";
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

        busyInhibitors = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "T3 Code" ];
          description = ''
            Programs, by the name they give logind (the WHO column of `systemd-inhibit --list`),
            that keep the host busy while they hold a blocking inhibitor of any kind, such as
            T3 Code while its agents are working.
          '';
        };

        checks = lib.mkOption {
          type = lib.types.listOf (lib.types.nonEmptyListOf lib.types.str);
          default = [ ];
          example = lib.literalExpression ''[ [ "bench-run" "--idle" ] ]'';
          description = ''
            Commands, each an argument list, that exit 0 while the host is idle. They're checked
            every minute, on top of one that none of
            {option}`trev.update.gc.idle.busyInhibitors` holds a blocking inhibitor, and that
            the user is idle according to hypridle, or isn't running it.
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

      userGenerationsOlderThan = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "7d";
        example = "30d";
        description = ''
          Age, in the `Nd` form nix-env's `--delete-generations` takes, past which generations
          of {option}`trev.update.user`'s profiles (e.g. home-manager's) are deleted before
          collecting garbage. nix-collect-garbage runs as root, so it only deletes old
          generations of root's and the system's profiles. `null` keeps them all.
        '';
      };

      optimise = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to optimise the Nix store after collecting garbage.";
      };
    };

    session.enable = lib.mkEnableOption "a greeter session that runs `update` before starting Hyprland";

    wrapper = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = lib.literalExpression ''[ "flock" "/run/my-work.lock" ]'';
      description = ''
        Command prefix that switches and garbage collections run under, e.g. to keep other work
        off the host meanwhile.
      '';
    };
  };

  config =
    let
      nix = config.nix.package.out;
      nixos-rebuild = pkgs.nixos-rebuild.override { inherit nix; };
      stateDirectory = "/var/lib/trev-update";

      retryFile = "${stateDirectory}/retry";

      # idle while every check is
      idleCheck = pkgs.writeShellApplication {
        name = "update-idle-check";
        text = lib.concatMapStringsSep "\n" (check: "${lib.escapeShellArgs check} || exit 1") (
          [ [ (lib.getExe sessionCheck) ] ] ++ cfg.gc.idle.checks
        );
      };

      switch = pkgs.writeShellApplication {
        name = "update-switch";

        runtimeInputs = [
          pkgs.coreutils
          pkgs.libnotify
          pkgs.util-linux
          nixos-rebuild
        ];

        text =
          lib.replaceStrings
            [ "@hostname@" "@retryFile@" "@user@" ]
            [
              (lib.escapeShellArg cfg.hostname)
              (lib.escapeShellArg retryFile)
              (lib.escapeShellArg cfg.user)
            ]
            (builtins.readFile ./switch.sh);
      };

      collect = pkgs.writeShellApplication {
        name = "update-gc-collect";

        runtimeInputs = [
          pkgs.coreutils
          pkgs.util-linux
          pkgs.sqlite
          nix
        ];

        text =
          lib.optionalString (cfg.gc.userGenerationsOlderThan != null) ''
            home=${lib.escapeShellArg config.users.users.${cfg.user}.home}
            for profile in "$home"/.local/state/nix/profiles/*; do
              # each generation is also a <profile>-<n>-link symlink next to its profile
              if [[ -L $profile && ! $profile =~ -[0-9]+-link$ ]]; then
                runuser -u ${lib.escapeShellArg cfg.user} -- env HOME="$home" \
                  nix-env --profile "$profile" \
                  --delete-generations ${lib.escapeShellArg cfg.gc.userGenerationsOlderThan} ||
                  echo "failed to delete old generations of $profile" >&2
              fi
            done
          ''
          + ''
            nice -n 19 ionice -c 3 nix-collect-garbage ${lib.escapeShellArgs cfg.gc.options}
          ''
          + builtins.readFile ../../../lib/update/clean-build-traces.sh
          + lib.optionalString cfg.gc.optimise ''
            nice -n 19 ionice -c 3 nix-store --optimise
          '';
      };

      updater = pkgs.writeShellApplication {
        name = "update";

        runtimeInputs = [
          pkgs.coreutils
          pkgs.git
          pkgs.openssh
          pkgs.systemd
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
              "/etc/nixos"
              (lib.escapeShellArg stateDirectory)
              (lib.escapeShellArg retryFile)
              (lib.escapeShellArgs cfg.wrapper)
              (lib.escapeShellArgs [
                "systemd-inhibit"
                "--what=sleep:shutdown"
                "--who=update"
                "--why=Updating NixOS"
              ])
              (lib.getExe switch)
            ]
            (builtins.readFile ../../../lib/update/update.sh);
      };

      gc = pkgs.writeShellApplication {
        name = "update-gc";

        runtimeInputs = [ pkgs.coreutils ];

        text =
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

      updateListener = pkgs.writeShellApplication {
        name = "update-listener";

        runtimeInputs = [
          pkgs.ntfy-sh
          pkgs.systemd
        ];

        text =
          lib.replaceStrings
            [ "@ntfyUrl@" "@trigger@" ]
            [
              (lib.escapeShellArg cfg.ntfyUrl)
              (lib.getExe (
                pkgs.writeShellScriptBin "update-trigger" ''
                  exec systemctl start --no-block "update@$1.service"
                ''
              ))
            ]
            (builtins.readFile ../../../lib/update/update-listener.sh);
      };

      updateNow = pkgs.writeShellApplication {
        name = "update";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.systemd
        ];
        text = ''
          since="$(date '+%Y-%m-%d %H:%M:%S.%6N')"
          journalctl --follow --output cat --since "$since" --identifier update &
          journal_pid=$!
          trap 'sleep 1; kill "$journal_pid" 2>/dev/null || true' EXIT

          # the update runs in the service, so interrupting systemctl alone leaves it running
          function stop_update() {
            # ignore further interrupts so the stop isn't abandoned partway
            trap "" INT TERM
            echo "stopping update"
            systemctl stop update-now.service
            exit 130
          }
          trap stop_update INT TERM

          systemctl start update-now.service
        '';
      };

      updateSession = pkgs.writeShellApplication {
        name = "update-session";
        runtimeInputs = [ updateNow ];
        text = ''
          update || read -rp "update failed, press enter to continue" || true
          exec start-hyprland
        '';
      };

      updateSessionDesktop = pkgs.writeTextFile {
        name = "update-session-desktop";
        destination = "/share/wayland-sessions/update.desktop";
        text = ''
          [Desktop Entry]
          Name=Hyprland (update first)
          Exec=${lib.getExe updateSession}
          Type=Application
        '';
        passthru.providedSessions = [ "update" ];
      };

      updateLogs = pkgs.writeShellApplication {
        name = "update-logs";
        runtimeInputs = [ pkgs.systemd ];
        text = ''
          exec journalctl --boot --pager-end \
            --identifier update \
            --identifier update-listener \
            --identifier update-gc \
            "$@"
        '';
      };
    in
    lib.mkIf cfg.enable {
      warnings =
        lib.optional (
          cfg.gc.enable && config.nix.gc.automatic
        ) "trev.update.gc and nix.gc.automatic both collect garbage; disable one of them"
        ++
          lib.optional (cfg.gc.enable && cfg.gc.optimise && config.nix.optimise.automatic)
            "trev.update.gc.optimise and nix.optimise.automatic both optimise the Nix store; disable one of them";

      environment.systemPackages = [
        updateNow
        updateLogs
      ];

      services.displayManager.sessionPackages = lib.optional cfg.session.enable updateSessionDesktop;

      systemd.services =
        let
          updateService = description: args: {
            inherit description;
            wants = [ "network-online.target" ];
            after = [ "network-online.target" ];
            restartIfChanged = false;
            serviceConfig = {
              Type = "oneshot";
              StateDirectory = "trev-update";
              ExecStart = "${lib.getExe updater}${args}";
            };
          };
        in
        {
          # started by the fallback timer
          update = updateService "Update NixOS" "";
          # started by the update listener
          "update@" = updateService "Update NixOS to revision %i" " %i";
          # started by the update command
          update-now = updateService "Update NixOS from the update command" "";

          update-listener = {
            description = "Listen for NixOS update notifications";
            wantedBy = [ "multi-user.target" ];
            wants = [ "network-online.target" ];
            after = [ "network-online.target" ];
            serviceConfig = {
              Type = "exec";
              Restart = "always";
              RestartSec = "10s";
              ExecStart = "${updateListener}/bin/update-listener";
            };
          };
        }
        // lib.optionalAttrs cfg.gc.enable {
          update-gc = {
            description = "Collect garbage once it's due and the host is idle";
            serviceConfig = {
              # A switch that changes it restarts it. Unlike a oneshot's, that restart doesn't
              # wait for it to finish, which would keep the switch waiting for an idle host.
              Type = "exec";
              StateDirectory = "trev-update";
              ExecStart = lib.getExe gc;
            };
          };
        };

      systemd.timers = {
        update = {
          description = "Fallback NixOS update check";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            # OnUnitInactiveSec only counts from a run of update.service since boot, so
            # without this the timer never fires after a reboot
            OnBootSec = "15min";
            OnUnitInactiveSec = cfg.fallbackInterval;
            RandomizedDelaySec = "1h";
          };
        };
      }
      // lib.optionalAttrs cfg.gc.enable {
        update-gc = {
          description = "Check whether garbage collection is due";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30min";
            OnUnitInactiveSec = "1d";
            RandomizedDelaySec = "1h";
          };
        };
      };
    };
}
