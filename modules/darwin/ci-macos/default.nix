# Runs Forgejo's macOS CI jobs on a Mac, each in a fresh macOS VM: a clone of the image for the
# job's label, which ./image.sh builds, deleted once its job is done.
#
# - The worker is modules/nixos/ci-microvm's worker.sh, with ./run.sh in place of
#   microvm.nix's runner: it asks Forgejo for waiting jobs it can take, and only starts a VM
#   for one, with a runner registration that Forgejo deletes after its one job.
# - In the VM, ./job.sh runs `forgejo-runner one-job` in the CI user's desktop session, where
#   Safari and the simulators work, as on GitHub's macOS runners. The user is an admin with
#   passwordless sudo, and System Integrity Protection is off, so jobs can trust a CA in the
#   System keychain without a dialog nobody would answer.
# - Nothing of the host's, its Nix store included, is shared with the VMs: each has its own
#   Nix, with the runner and the tools jobs get on their PATH, which the image already has
#   unless they changed since it was built.
# - Virtualization.framework only runs macOS guests for a user logged into the desktop, whose
#   keychain it keeps the VM's keys in, so the worker is a launch agent of a user that macOS
#   logs in at boot. Auto-login needs FileVault off.
# - The VMs get their address from Virtualization.framework's NAT; the pf rules of
#   ../ci-firewall keep them from the host, the LAN and other private networks.
# - With authorizedKeys, ./job.sh lets them log into the VM's SSH server as the CI user, for a
#   look at a job that seems stuck: `ci-macos-ssh-proxy` connects to it, for ssh's
#   ProxyCommand (see modules/home-manager/ssh). ./run.sh writes the VM's address where
#   other users of the host can read it.
# - Apple's licence allows two macOS VMs at a time, so there's one worker, which leaves room
#   for an image build. It takes the jobs of every image, one at a time.
# - The images can be on an external volume. While it's gone, or an image is, the worker leaves
#   the jobs that need it waiting.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  inherit (lib) mkEnableOption mkOption types;
  cfg = config.trev.ciMacos;

  inherit (cfg) user uid;
  home = "/Users/${user}";
  stateDirectory = "/var/lib/ci-macos";
  tartHome = if cfg.volume == null then "${stateDirectory}/tart" else "${cfg.volume}/tart";
  state = "${stateDirectory}/1";
  claims = "${stateDirectory}/claims";
  log = "${stateDirectory}/worker.log";
  label = "${config.launchd.labelPrefix}.ci-macos";
  # under /etc, the worker in the current configuration
  currentWorker = "ci-macos/worker";
  # Only the user loads it, from its own LaunchAgents rather than /Library/LaunchAgents, which
  # every user's session would load
  agent = "${home}/Library/LaunchAgents/${label}.plist";
  labels = lib.concatMap (image: image.labels) (lib.attrValues cfg.images);
  # `label=image` pairs, with the names jobs ask for in runs-on
  labelImages = lib.concatStringsSep " " (
    lib.concatLists (
      lib.mapAttrsToList (
        name: image: map (label: "${lib.head (lib.splitString ":" label)}=${name}") image.labels
      ) cfg.images
    )
  );
  # the running VM's address, for ci-macos-ssh-proxy; outside the state directory, which has
  # the runner's registration
  addressDirectory = "/var/lib/ci-macos-address";
  ssh = cfg.authorizedKeys != [ ];

  # Connects stdin and stdout to the running VM's SSH server, for ssh's ProxyCommand
  sshProxy = pkgs.writeShellApplication {
    name = "ci-macos-ssh-proxy";
    runtimeInputs = [ pkgs.socat ];
    text = ''
      address=$(cat ${addressDirectory}/address 2>/dev/null || true)
      if [[ -z $address ]]; then
        echo "error: no macOS CI VM is running, or it has no address yet" >&2
        exit 1
      fi
      exec socat STDIO "TCP:$address:22"
    '';
  };
  tart = lib.getExe pkgs.tart;

  # The runner, first, and the tools jobs get on their PATH, which the guest fetches by their
  # paths
  paths = pkgs.writeText "ci-macos-paths" (
    lib.concatMapStrings (package: "${lib.getBin package}\n") ([ pkgs.forgejo-runner ] ++ cfg.tools)
  );

  # The runner's config in the guest, whose CI user is `admin`
  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    log.level = "info";
    runner = {
      file = "/Users/admin/ci/runner.json";
      capacity = 1;
      inherit labels;
      # The tools and Nix on top of macOS's own
      envs.PATH = lib.concatStringsSep ":" (
        map (package: "${lib.getBin package}/bin") cfg.tools
        ++ [
          "/Users/admin/.nix-profile/bin"
          "/nix/var/nix/profiles/default/bin"
          "/usr/local/bin"
          "/usr/bin"
          "/bin"
          "/usr/sbin"
          "/sbin"
        ]
      );
    };
    cache = {
      enabled = true;
      dir = "/Users/admin/ci/cache";
    };
    host.workdir_parent = "/Users/admin/ci/work";
  };

  run = pkgs.writeShellApplication {
    name = "microvm-run";
    runtimeInputs = with pkgs; [
      coreutils
      gnutar
    ];
    runtimeEnv = {
      TART = tart;
      IMAGES = labelImages;
      VCPUS = cfg.vcpus;
      MEMORY_MIB = cfg.memoryMiB;
      CONFIG = runnerConfig;
      PATHS = paths;
      JOB = ./job.sh;
      START_TIMEOUT = cfg.startTimeout;
      AUTHORIZED_KEYS =
        if ssh then pkgs.writeText "ci-macos-authorized-keys" (lib.concatLines cfg.authorizedKeys) else "";
      ADDRESS = if ssh then "${addressDirectory}/address" else "";
    };
    text = builtins.readFile ./run.sh;
  };

  runner = pkgs.runCommand "ci-macos-runner" { } ''
    mkdir -p $out/bin
    ln -s ${lib.getExe run} $out/bin/microvm-run
  '';

  worker = pkgs.writeShellApplication {
    name = "ci-macos-worker";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      forgejo-runner
      gnused
      gnutar
      jq
    ];
    runtimeEnv = {
      URL = cfg.url;
      RUNNER_NAME = cfg.name;
      LABELS = lib.concatStringsSep "," labels;
      REGISTRATION_TOKEN = cfg.registrationTokenFile;
      API_TOKEN = cfg.apiTokenFile;
      STATE = state;
      DATA_DISK_MIB = 0;
      CLAIMS = claims;
      RUNNER = runner;
      TART_HOME = tartHome;
      TAP = "";
      HOST_ADDRESS = "";
      GUEST_ADDRESS = "";
      GATEWAY = "";
      JOB_TIMEOUT = cfg.jobTimeout;
      START_TIMEOUT = cfg.startTimeout;
      CPUS = "";
      CHECK_IDLE = "false";
      IDLE_CPUS = "";
      CI_CGROUP = "";
      MAX_BUSY = 0;
      SAMPLE = 0;
      WAIT_WHILE = "";
      # The labels whose image is there, so that a missing one, or a missing volume, only
      # leaves its own jobs waiting. Looks for tart's files, since it runs for every poll.
      AVAILABLE_LABELS = "${pkgs.writeShellScript "ci-macos-available-labels" ''
        for pair in ${labelImages}; do
          if [[ -e ${tartHome}/vms/''${pair#*=}/config.json ]]; then
            echo "''${pair%%=*}"
          fi
        done
      ''}";
      INTERVAL = cfg.pollInterval;
      WORKERS = 1;
      LAUNCHER = "";
      # The firewall needs root, which sudo gives the user for that alone
      PREPARE = "${pkgs.writeShellScript "ci-macos-prepare" ''
        exec /usr/bin/sudo -n ${lib.getExe config.trev.ciFirewall}
      ''}";
      # the worker's disk check takes Linux's flock
      HOST_MIN_FREE_MIB = "";
      CURRENT_WORKER = "/etc/${currentWorker}";
    };
    text = builtins.readFile ../../nixos/ci-microvm/worker.sh;
  };

  # Nix settings for the guest, where its CI user is `admin`
  nixConfig = pkgs.writeText "nix.custom.conf" (
    lib.concatStrings (
      lib.mapAttrsToList
        (name: value: "${name} = ${if lib.isBool value then lib.boolToString value else toString value}\n")
        (
          cfg.nixSettings
          // {
            trusted-users = [
              "root"
              "admin"
            ];
          }
        )
    )
  );

  provision = pkgs.runCommand "ci-macos-provision" { } ''
    mkdir $out
    cp ${./provision.sh} $out/provision.sh
    cp ${./bootstrap.sh} $out/bootstrap.sh
    cp ${./job.plist} $out/job.plist
    cp ${paths} $out/paths
    cp ${nixConfig} $out/nix.custom.conf
  '';

  # The command that builds an image: `<image>-image`
  imageBuild =
    name: image:
    pkgs.writeShellApplication {
      name = "${name}-image";
      runtimeInputs = with pkgs; [
        coreutils
        gnugrep
      ];
      runtimeEnv = {
        TART = tart;
        TART_HOME = tartHome;
        RUNNER_USER = user;
        RUNNER_UID = uid;
        IMAGE = name;
        BASE = if image.base == null then "" else image.base;
        WITH_XCODE = lib.boolToString image.xcode;
        DISK_GIB = cfg.diskGiB;
        PROVISION = provision;
        FIREWALL = lib.getExe config.trev.ciFirewall;
        VNCDO = lib.getExe' pkgs.vncdotool "vncdo";
        SSHPASS_BIN = lib.getExe pkgs.sshpass;
      };
      text = builtins.readFile ./image.sh;
    };

  agentPlist = pkgs.writeText "${label}.plist" (
    lib.generators.toPlist { escape = true; } {
      Label = label;
      # /nix is its own volume, which may not be mounted yet when macOS logs the user in. Claims
      # only keep workers from taking the same job, and there's one.
      # Activation restarts the agent when this file changes, which would cancel its job, so it
      # has no store paths. The worker exits between two jobs once it's not the current one.
      # It has to know which one it is, so it's run by the path the link has now.
      ProgramArguments = [
        "/bin/sh"
        "-c"
        ''
          /bin/wait4path /nix/store &&
            /bin/rm -rf ${claims} &&
            /bin/mkdir -p ${claims} ${state} &&
            exec "$(/usr/bin/readlink -f /etc/${currentWorker})"
        ''
      ];
      EnvironmentVariables.SLOT = "1";
      # not in SSH or background sessions of the user
      LimitLoadToSessionType = "Aqua";
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 10;
      # leave the worker time to shut its VM down, which cancels its job
      ExitTimeOut = 150;
      StandardOutPath = log;
      StandardErrorPath = log;
    }
  );

  # Writes the password in /etc/kcpassword's format, which loginwindow logs the auto-login
  # user in with: XORed with a fixed key and null-padded to a multiple of 12 bytes, with at
  # least one null.
  kcpassword = pkgs.writeShellScript "kcpassword" ''
    key=(125 137 82 35 210 188 221 234 163 185 31)
    password=$1
    length=$(( (''${#password} / 12 + 1) * 12 ))
    for (( i = 0; i < length; i++ )); do
      byte=0
      if (( i < ''${#password} )); then
        printf -v byte '%d' "\"''${password:i:1}"
      fi
      printf -v octal '%03o' $(( byte ^ key[i % 11] ))
      printf "\\$octal"
    done
  '';

  # Reads the password back from a file in that format, up to its first null
  kcpasswordDecode = pkgs.writeShellScript "kcpassword-decode" ''
    key=(125 137 82 35 210 188 221 234 163 185 31)
    i=0
    for byte in $(/usr/bin/od -An -v -tu1 "$1"); do
      (( char = byte ^ key[i % 11] )) || break
      printf -v octal '%03o' "$char"
      printf "\\$octal"
      i=$(( i + 1 ))
    done
  '';
in
{
  imports = [ ../ci-firewall ];

  options.trev.ciMacos = {
    enable = mkEnableOption "Forgejo's macOS CI jobs in per-job macOS VMs";

    name = mkOption {
      type = types.str;
      default = config.networking.hostName;
      description = "Name of the runners the VMs register.";
    };

    url = mkOption {
      type = types.str;
      default = "https://trev.zip/";
      description = "Forgejo instance the runners take jobs from.";
    };

    images = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            labels = mkOption {
              type = types.listOf types.str;
              example = [ "macos-latest:host" ];
              description = "Runner labels whose jobs run in the image, in the registration form `name:host`.";
            };

            base = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "ghcr.io/cirruslabs/macos-tahoe-base@sha256:...";
              description = ''
                Prebuilt tart image to build from, with an `admin` user whose password is
                `admin`, auto-login and SSH. An image of macOS 26 or older needs one, since
                only macOS 27 and later can be set up from Apple's restore image unattended.
              '';
            };

            xcode = mkOption {
              type = types.bool;
              default = true;
              description = "Whether to copy the host's newest Xcode in, and install the iOS simulator runtime.";
            };
          };
        }
      );
      description = ''
        Images that jobs run in, by tart's name for them. `sudo <name>-image` builds one, and
        its jobs wait until it has.
      '';
    };

    volume = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/Volumes/ci-macos";
      description = "Mount point of the APFS volume to keep the images and VMs on, or null for the startup disk.";
    };

    registrationTokenFile = mkOption {
      type = types.str;
      description = ''
        File with a `TOKEN=` line holding an instance-wide runner registration token, which
        the user can read.
      '';
    };

    apiTokenFile = mkOption {
      type = types.str;
      description = ''
        File with a `TOKEN=` line holding a `read:admin` token, to list waiting jobs, which
        the user can read.
      '';
    };

    user = mkOption {
      type = types.str;
      default = "runner";
      description = "User that macOS logs in at boot, which runs the worker and its VMs.";
    };

    uid = mkOption {
      type = types.int;
      # the first UID of a regular (desktop) account after the primary user's 501
      default = 502;
      description = "UID of the user.";
    };

    tools = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [
        git
        git-lfs
        jq
        nodejs_24
        zstd
      ];
      description = ''
        Tools jobs get on their PATH on top of macOS's own, from the guest's Nix. Only ones
        macOS lacks, so jobs still get the BSD userland a macOS runner is expected to have.
        They have to be in a binary cache the guest uses (cache.nixos.org).
      '';
    };

    nixSettings = mkOption {
      type = types.attrsOf (
        types.oneOf [
          types.bool
          types.int
          types.str
          (types.listOf types.str)
        ]
      );
      default = { };
      example = {
        extra-experimental-features = [ "recursive-nix" ];
      };
      description = ''
        Settings for the guests' Nix, which trusts its CI user. Takes effect with the next
        image build.
      '';
    };

    authorizedKeys = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        SSH keys that may log into the VMs as the CI user, which has passwordless sudo,
        through the host with `ci-macos-ssh-proxy` as ssh's ProxyCommand.
      '';
    };

    vcpus = mkOption {
      type = types.ints.positive;
      default = 4;
      description = "Virtual CPUs of each VM.";
    };

    memoryMiB = mkOption {
      type = types.ints.positive;
      default = 6 * 1024;
      description = "Memory of each VM, which macOS gets back once the VM's job is done.";
    };

    diskGiB = mkOption {
      type = types.ints.positive;
      default = 100;
      description = ''
        Size of the image's sparse disk, which each job's clone shares until it writes. Takes
        effect with the next image build.
      '';
    };

    pollInterval = mkOption {
      type = types.ints.between 1 30;
      default = 10;
      description = "Seconds the worker waits after finding no job it can take. The worker also checks its VM's runner this often, which has to leave time for its requests within the minute Forgejo keeps a runner online after its last request, so a runner that took its job is seen online.";
    };

    jobTimeout = mkOption {
      type = types.str;
      default = "4h";
      description = "How long a VM may run, longer than the runner's own 3 hour job timeout.";
    };

    startTimeout = mkOption {
      type = types.ints.positive;
      default = 600;
      description = "Seconds a VM gets to start its runner and take its job, after which it's shut down, such as when its guest couldn't mount the shares.";
    };

    idleCheck = mkOption {
      type = types.package;
      readOnly = true;
      description = "Command that succeeds while no VM is running, for garbage collection to wait for.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      trev.ciMacos.idleCheck = pkgs.writeShellScriptBin "ci-macos-idle" ''
        # tart's wrapper execs the app's binary
        ! /usr/bin/pgrep -f 'tart.app/Contents/MacOS/tart run' >/dev/null
      '';

      nixpkgs.config.allowUnfreePredicate = pkg: lib.getName pkg == "tart";

      environment = {
        systemPackages = lib.mapAttrsToList imageBuild cfg.images ++ lib.optional ssh sshProxy;
        etc = {
          ${currentWorker}.source = lib.getExe worker;

          # rotate the worker's log at 10 MB, keeping 3
          "newsyslog.d/ci-macos.conf".text = ''
            # logfilename        [owner:group]  mode count size when flags
            ${log}  ${user}:staff  640  3     10240 *    NJ
          '';
        };
      };

      # A regular account in staff, as GitHub's macOS runners' is, but not an admin
      users = {
        knownUsers = [ user ];
        users.${user} = {
          inherit uid home;
          gid = 20;
          createHome = true;
          shell = "/bin/bash";
          description = "CI runner";
        };
      };

      # Logs the user in at boot, with the password in /etc/kcpassword (see postActivation)
      system.defaults.loginwindow.autoLoginUser = user;

      # The worker loads the VMs' firewall rules before each VM
      security.sudo.extraConfig = ''
        ${user} ALL = (root) NOPASSWD: ${lib.getExe config.trev.ciFirewall}
      '';

      # nix-darwin only installs launch agents for the primary user, or in /Library/LaunchAgents
      # for every user, so the user's is installed, and restarted when it changes, here
      system.activationScripts.postActivation.text = ''
        echo "setting up the macOS CI worker..." >&2

        install -d -m 0700 -o ${toString uid} -g staff ${stateDirectory}
        ${
          if cfg.volume == null then
            ''
              install -d -m 0700 -o ${toString uid} -g staff ${tartHome}
            ''
          else
            ''
              # Not created while the volume is gone: the folder would be on the startup disk
              if /sbin/mount | /usr/bin/grep -F ' on ${cfg.volume} (' >/dev/null; then
                # macOS ignores the owners of files on external volumes by default, which would
                # let every user of the host read the VMs' disks
                if /usr/sbin/diskutil info ${cfg.volume} | /usr/bin/grep 'Owners: *Disabled' >/dev/null; then
                  /usr/sbin/diskutil enableOwnership ${cfg.volume} >&2
                  if [[ -d ${tartHome} ]]; then
                    chown -R ${toString uid}:staff ${tartHome}
                  fi
                fi
                /usr/bin/mdutil -i off ${cfg.volume} >/dev/null || true
                install -d -m 0700 -o ${toString uid} -g staff ${tartHome}
              else
                printf >&2 '\e[1;33mwarning: ${cfg.volume} is not mounted, so macOS CI jobs wait until it is\e[0m\n'
              fi
            ''
        }
        install -d -m 0755 -o ${toString uid} -g staff ${addressDirectory}

        # Auto-login needs the account's password in /etc/kcpassword, so the user gets a random
        # one that's kept nowhere else
        if [[ ! -s /etc/kcpassword ]]; then
          echo "setting a password for ${user} to log in with at boot..." >&2
          password=$(/usr/bin/openssl rand -hex 16)
          /usr/bin/dscl . -passwd /Users/${user} "$password"
          (umask 077 && ${kcpassword} "$password" >/etc/kcpassword)
          unset password
        fi

        # The user's session locks its screen a few minutes after the display sleeps, which
        # leaves the console at a password prompt nobody knows. The setting is per user and only
        # sysadminctl, run as that user in its session with its password, can turn it off.
        if /bin/launchctl print gui/${toString uid} &>/dev/null; then
          asUser=(/bin/launchctl asuser ${toString uid} /usr/bin/sudo --user=${user} --)
          if [[ $("''${asUser[@]}" /usr/sbin/sysadminctl -screenLock status 2>&1) != *"is off"* ]]; then
            echo "turning off ${user}'s screen lock..." >&2
            password=$(${kcpasswordDecode} /etc/kcpassword)
            "''${asUser[@]}" /usr/sbin/sysadminctl -screenLock off -password "$password" ||
              echo "warning: could not turn off ${user}'s screen lock" >&2
            unset password
          fi
        fi

        # Skips the Setup Assistant screens of a first login, which would wait for someone to
        # click through them; the last-seen versions skip the ones after a macOS update
        for screen in Accessibility ActivationLock AppearanceSetup ApplePaySetup AvatarSetup \
          CloudSetup iCloudLoginForStorageServices Intelligence LockdownMode Privacy ScreenTime \
          SiriSetup SyncSetup SyncSetup2 TermsOfAddress TouchIDSetup TrueTonePrivacy WalletSetup; do
          /usr/bin/sudo --user=${user} -- /usr/bin/defaults write com.apple.SetupAssistant \
            "DidSee$screen" -bool true
        done
        /usr/bin/sudo --user=${user} -- /usr/bin/defaults write com.apple.SetupAssistant \
          SkipFirstLoginOptimization -bool true
        /usr/bin/sudo --user=${user} -- /usr/bin/defaults write com.apple.SetupAssistant \
          LastSeenCloudProductVersion "$(/usr/bin/sw_vers -productVersion)"
        /usr/bin/sudo --user=${user} -- /usr/bin/defaults write com.apple.SetupAssistant \
          LastSeenBuddyBuildVersion "$(/usr/bin/sw_vers -buildVersion)"

        for image in ${lib.escapeShellArgs (lib.attrNames cfg.images)}; do
          if [[ ! -e ${tartHome}/vms/$image/config.json ]]; then
            printf >&2 '\e[1;33mwarning: there is no %s image, so its macOS CI jobs wait; build it with `sudo %s-image`\e[0m\n' "$image" "$image"
          fi
        done

        /usr/bin/install -d -o ${user} -g staff ${home}/Library/LaunchAgents
        if ! /usr/bin/cmp -s ${agentPlist} ${agent}; then
          echo "installing the macOS CI worker's launch agent..." >&2
          # root's, so the user can't change how the worker starts
          /usr/bin/install -m 0644 -o root -g wheel ${agentPlist} ${agent}
          # While the user is logged out, the agent starts when it logs in
          if /bin/launchctl print gui/${toString uid} &>/dev/null; then
            /bin/launchctl bootout gui/${toString uid}/${label} 2>/dev/null || true
            # bootout can return before launchd lets the label be bootstrapped again
            for attempt in 1 2 3 4 5; do
              if /bin/launchctl bootstrap gui/${toString uid} ${agent}; then
                break
              elif [[ $attempt == 5 ]]; then
                echo "warning: could not start the macOS CI worker's launch agent" >&2
              else
                sleep 2
              fi
            done
          fi
        fi
      '';
    })

    # Garbage collection waits until no job is running
    (lib.optionalAttrs (options ? trev.update) {
      trev.update.gc.idle.checks = lib.mkIf cfg.enable [ [ (lib.getExe cfg.idleCheck) ] ];
    })
  ];
}
