# Runs Forgejo CI jobs on the Mac mini.
#
# - macOS jobs run directly on the host (forgejo-runner's `host` backend) as a `runner` user,
#   one at a time. Before each, ./ci-reset.sh stops what earlier jobs left running, erases the
#   simulators and deletes what they wrote to runner's home and /tmp. That keeps jobs from
#   seeing each other's leftovers, but isn't a security boundary: the user is a trusted Nix
#   user, so jobs are root-equivalent, as they are in the privileged job containers on the
#   Linux runners, and the Nix store is shared.
# - The runner runs as a launch agent in `runner`'s desktop session, which macOS logs in at
#   boot, rather than as a daemon: Safari, and so safaridriver, only work in a logged-in GUI
#   session, as on GitHub's macOS runners. Auto-login needs FileVault off.
# - arm64 Linux jobs run in podman containers inside a NixOS VM on Apple's
#   Virtualization.framework (./linux-vm.nix), which registers as its own runner.
# - Both register instance-wide with the same token as the build host.
{
  config,
  hostname,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  url = "https://trev.zip/";
  user = "runner";
  # The first UID of a regular (desktop) account after the primary user's 501
  uid = 502;
  home = "/Users/${user}";
  # Kept from the hidden `forgejo-runner` user the runner used to run as, with its registration
  stateDir = "/var/lib/forgejo-runner";
  runnerLog = "${stateDir}/runner.log";
  runnerLabel = "${config.launchd.labelPrefix}.forgejo-runner";
  # Only `runner` loads it, from its own LaunchAgents rather than /Library/LaunchAgents, which
  # every user's session would load
  runnerAgent = "${home}/Library/LaunchAgents/${runnerLabel}.plist";

  # Bump with each macOS major upgrade, and install its Xcode in /Applications (see
  # postActivation); the files host's ci-bridge runs macos-26 on Blacksmith
  labels = [
    "macos-27:host"
    "macos-latest:host"
  ];

  # Tools for jobs on top of macOS's own. Only ones macOS lacks, so jobs still get the BSD
  # userland a macOS runner is expected to have.
  hostPackages = with pkgs; [
    git
    git-lfs
    jq
    nodejs_24
    zstd
  ];

  workDir = "${stateDir}/work";

  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    # `one-job --wait` logs every time it asks for a job at info, and job output goes to Forgejo
    log.level = "warn";
    runner = {
      file = "${stateDir}/global/.runner";
      inherit labels;
    };
    cache = {
      enabled = true;
      dir = "${stateDir}/cache";
    };
    host.workdir_parent = workDir;
  };

  register = pkgs.writeShellApplication {
    name = "forgejo-runner-register";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      forgejo-runner
      gnused
      jq
    ];
    runtimeEnv = {
      STATE = stateDir;
      URL = url;
      NAME = hostname;
      VERSION = "v${pkgs.forgejo-runner.version}";
      LABELS = lib.concatStringsSep " " labels;
      CONNECTIONS = "global=${config.age.secrets.forgejo-runner.path}";
    };
    text = builtins.readFile (self + /lib/forgejo-runner/register.sh);
  };

  reset = pkgs.writeShellApplication {
    name = "forgejo-runner-reset";
    runtimeEnv = {
      # set here rather than inherited, since the reset deletes most of it
      HOME = home;
      MARKER = jobMarker;
      STATE = stateDir;
      WORK = workDir;
    };
    text = builtins.readFile ./ci-reset.sh;
  };

  # Host jobs inherit the runner's environment, so this tells the reset which processes they
  # started, wherever those end up
  jobMarker = "FORGEJO_RUNNER_JOB";

  # A plain script rather than a writeShellApplication, whose PATH and variables jobs would
  # inherit
  runnerScript = pkgs.writeShellScript "forgejo-runner-agent" ''
    ${lib.getExe register}
    # Safari's WebDriver support is off by default, per user, and turning it on needs root.
    # safaridriver creates its files as the user that ran sudo.
    /usr/bin/sudo -n /usr/bin/safaridriver --enable ||
      echo "warning: could not enable Safari's WebDriver support" >&2

    # Passes launchd's SIGTERM on to the runner, which cancels the job. Bash only runs the
    # trap while it waits, which is why the runner and sleeps run in the background.
    child=
    trap 'if [[ -n $child ]]; then kill -TERM "$child" 2>/dev/null; wait "$child"; fi; exit 0' TERM INT

    # One job at a time, each after a reset, which also covers what a job left before a crash
    # or a restart of the agent
    while true; do
      until ${lib.getExe reset}; do
        echo "warning: could not reset for the next job, trying again in a minute" >&2
        sleep 60 &
        child=$!
        wait "$child"
        child=
      done
      echo "$(/bin/date '+%F %T') Waiting for a job"

      ${jobMarker}=1 ${lib.getExe pkgs.forgejo-runner} one-job --wait --config ${runnerConfig} &
      child=$!
      status=0
      wait "$child" || status=$?
      child=
      echo "$(/bin/date '+%F %T') forgejo-runner one-job exited with $status"

      # Errors are mostly Forgejo being unreachable; don't ask it again right away
      if [[ $status != 0 ]]; then
        sleep 30 &
        child=$!
        wait "$child"
        child=
      fi
    done
  '';

  runnerPlist = pkgs.writeText "${runnerLabel}.plist" (
    lib.generators.toPlist { escape = true; } {
      Label = runnerLabel;
      # /nix is its own volume, which may not be mounted yet when macOS logs `runner` in
      ProgramArguments = [
        "/bin/sh"
        "-c"
        "/bin/wait4path /nix/store && exec ${runnerScript}"
      ];
      EnvironmentVariables = {
        HOME = home;
        PATH = lib.concatStringsSep ":" [
          (lib.makeBinPath hostPackages)
          "/nix/var/nix/profiles/default/bin"
          "/run/current-system/sw/bin"
          "/usr/local/bin"
          "/usr/bin"
          "/bin"
          "/usr/sbin"
          "/sbin"
        ];
      };
      # not in SSH or background sessions of the user
      LimitLoadToSessionType = "Aqua";
      # without the resource limits and throttling of background agents
      ProcessType = "Interactive";
      WorkingDirectory = stateDir;
      RunAtLoad = true;
      KeepAlive = true;
      # also covers waiting for agenix on first boot, before the runner is registered
      ThrottleInterval = 30;
      # leave the runner time to cancel its jobs
      ExitTimeOut = 120;
      StandardOutPath = runnerLog;
      StandardErrorPath = runnerLog;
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

  # Whether no CI jobs are running, for updates to wait for
  idleCheck = pkgs.writeShellApplication {
    name = "ci-idle";
    runtimeInputs = [ pkgs.openssh ];
    text = ''
      # macOS jobs run as children of `forgejo-runner one-job`, which the agent runs in runner's
      # session, and which has none while it waits for a job. The agent's other children are
      # the reset and sleeps between jobs. There's no agent to print while runner is logged out.
      pid=$({ /bin/launchctl print gui/${toString uid}/${runnerLabel} 2>/dev/null || true; } |
        /usr/bin/awk '$1 == "pid" { print $3; exit }')
      if [[ -n $pid ]]; then
        for child in $(/usr/bin/pgrep -P "$pid" || true); do
          if /usr/bin/pgrep -P "$child" >/dev/null; then
            exit 1
          fi
        done
      fi

      # arm64 Linux jobs run in containers in the VM, whose root account lets this host's
      # key list them and nothing else. A VM that's unreachable isn't running jobs either.
      if containers=$(
        ssh -i /etc/ssh/ssh_host_ed25519_key -p 2222 \
          -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 \
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
          root@127.0.0.1
      ); then
        [[ -z $containers ]]
      fi
    '';
  };

  # The VM's state (its disks, and the token it registers with) lives here
  vmDir = "/var/lib/linux-vm";
  vm =
    (inputs.nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs self; };
      modules = [
        ./linux-vm.nix
        {
          nixpkgs.hostPlatform = "aarch64-linux";
          networking.hostName = "${hostname}-linux";
          virtualisation.host.pkgs = pkgs;
          virtualisation.sharedDirectories.secrets.source = "${vmDir}/secrets";
        }
      ];
    }).config.system.build.vm;
in
{
  # Switching restarts a runner when its config changed, which cancels its jobs
  trev.update.idle = {
    enable = true;
    minutes = 5;
    check = [ (lib.getExe idleCheck) ];
  };

  # A regular account in staff, as GitHub's macOS runners' is, but not an admin
  users = {
    knownUsers = [ user ];
    users.${user} = {
      inherit uid home;
      gid = 20;
      createHome = true;
      shell = "/bin/bash";
      # sysadminctl won't add a user whose full name another has, as the hidden forgejo-runner
      # user's "Forgejo runner" is
      description = "CI runner";
    };
  };

  # Logs runner in at boot, with the password in /etc/kcpassword (see postActivation)
  system.defaults.loginwindow.autoLoginUser = user;

  # The Safari interop lanes of llc/TrevRPC trust each run's CA in the System keychain, and
  # delete it afterwards, through `sudo -n security`; the runner enables Safari's WebDriver
  # support when it starts
  security.sudo.extraConfig = ''
    ${user} ALL = (root) NOPASSWD: /usr/bin/security add-trusted-cert *, /usr/bin/security delete-certificate *, /usr/bin/safaridriver --enable
  '';

  # Lets jobs pass the flake's substituters and keys to the daemon, and niks3 push with a
  # post-build hook
  determinateNix.customSettings.trusted-users = [ user ];

  age.secrets = {
    forgejo-runner = {
      file = self + /secrets/forgejo-runner.age;
      owner = user;
      group = "staff";
    };
    # A copy outside /run/agenix, whose generation symlinks wouldn't resolve in the VM
    forgejo-runner-vm = {
      file = self + /secrets/forgejo-runner.age;
      path = "${vmDir}/secrets/forgejo-runner";
      symlink = false;
    };
  };

  # rotate the runner's and the VM's logs at 10 MB, keeping 3
  environment.etc."newsyslog.d/ci.conf".text = ''
    # logfilename        [owner:group]  mode count size when flags
    ${runnerLog}  ${user}:staff  640  3     10240 *    NJ
    /var/log/linux-vm.log  root:wheel  640  3     10240 *    NJ
  '';

  system.activationScripts.preActivation.text = ''
    mkdir -p ${vmDir}
  '';

  # nix-darwin only installs launch agents for the primary user, or in /Library/LaunchAgents for
  # every user, so runner's is installed, and restarted when it changes, here
  system.activationScripts.postActivation.text = ''
    echo "setting up the Forgejo runner..." >&2

    # owned by the hidden forgejo-runner user the runner used to run as
    mkdir -p ${stateDir}
    if [[ $(/usr/bin/stat -f %u ${stateDir}) != ${toString uid} ]]; then
      chown -R ${toString uid}:staff ${stateDir}
    fi

    # Auto-login needs the account's password in /etc/kcpassword, so runner gets a random one
    # that's kept nowhere else
    if [[ ! -s /etc/kcpassword ]]; then
      echo "setting a password for ${user} to log in with at boot..." >&2
      password=$(/usr/bin/openssl rand -hex 16)
      /usr/bin/dscl . -passwd /Users/${user} "$password"
      (umask 077 && ${kcpassword} "$password" >/etc/kcpassword)
      unset password
    fi

    # runner's session locks its screen a few minutes after the display sleeps, which leaves
    # the console at a password prompt nobody knows, and UI tests in a locked session. The
    # setting is per user and only sysadminctl, run as that user in its session with its
    # password, can turn it off.
    if /bin/launchctl print gui/${toString uid} &>/dev/null; then
      asRunner=(/bin/launchctl asuser ${toString uid} /usr/bin/sudo --user=${user} --)
      if [[ $("''${asRunner[@]}" /usr/sbin/sysadminctl -screenLock status 2>&1) != *"is off"* ]]; then
        echo "turning off ${user}'s screen lock..." >&2
        password=$(${kcpasswordDecode} /etc/kcpassword)
        "''${asRunner[@]}" /usr/sbin/sysadminctl -screenLock off -password "$password" ||
          echo "warning: could not turn off ${user}'s screen lock" >&2
        unset password
      fi
    fi

    # safaridriver needs the com.apple.safaridriver.allow right without interaction, which
    # admins and members of _webdeveloper have; runner isn't an admin
    if ! /usr/sbin/dseditgroup -o checkmember -m ${user} _webdeveloper &>/dev/null; then
      echo "adding ${user} to _webdeveloper..." >&2
      /usr/sbin/dseditgroup -o edit -a ${user} -t user _webdeveloper
    fi

    # The Safari interop lanes trust a CA in the System keychain as root. Since macOS 15, that
    # shows an admin password dialog in runner's session, which nobody answers, unless System
    # Integrity Protection is disabled; Apple refuses to change the trust settings right that
    # decides it, even for root, and points to MDM or SIP instead.
    if ! /usr/bin/csrutil status | /usr/bin/grep -q disabled; then
      printf >&2 '\e[1;33mwarning: SIP is enabled, so the Safari interop lanes cannot trust their CA; run `csrutil disable` in recoveryOS\e[0m\n'
    fi

    # The iOS simulator needs the full Xcode, which can't come from Nix without a manual
    # download of Apple's xip, so it's installed by hand in /Applications (`xcodes install`
    # does it from the command line). Its licence and first-launch packages need root, which
    # runner doesn't have, so they're done here, also after each Xcode update.
    #
    # The newest Xcode is also the active developer directory, as on GitHub's macOS runners:
    # once an Xcode is installed, the Command Line Tools' `swift test` no longer finds the
    # Testing macros plugin, though both ship the same Swift.
    xcode=$(/usr/bin/find /Applications -maxdepth 1 -name 'Xcode*.app' | ${lib.getExe' pkgs.coreutils "sort"} -V | /usr/bin/tail -n 1)
    if [[ -z $xcode ]]; then
      printf >&2 '\e[1;33mwarning: no Xcode is installed in /Applications, so iOS simulator jobs cannot run; install the release for macOS %s\e[0m\n' "$(/usr/bin/sw_vers -productVersion | /usr/bin/cut -d. -f1)"
      if [[ $(/usr/bin/xcode-select --print-path) != /Library/Developer/CommandLineTools ]] &&
        [[ -d /Library/Developer/CommandLineTools ]]; then
        echo "selecting the Command Line Tools..." >&2
        /usr/bin/xcode-select --switch /Library/Developer/CommandLineTools
      fi
    else
      (
        export DEVELOPER_DIR=$xcode/Contents/Developer
        if [[ $(/usr/bin/xcode-select --print-path) != "$DEVELOPER_DIR" ]]; then
          echo "selecting $xcode..." >&2
          /usr/bin/xcode-select --switch "$xcode"
        fi
        if ! /usr/bin/xcodebuild -license check &>/dev/null; then
          echo "accepting the licence of $xcode..." >&2
          /usr/bin/xcodebuild -license accept
        fi
        if ! /usr/bin/xcodebuild -checkFirstLaunchStatus &>/dev/null; then
          echo "installing the first-launch packages of $xcode..." >&2
          /usr/bin/xcodebuild -runFirstLaunch
        fi
        # Downloading one takes several GB, so it's left to a person; runtimes are installed for
        # every user, and simulator devices are created per user the first time one uses simctl
        if ! /usr/bin/xcrun simctl list runtimes available --json |
          ${lib.getExe pkgs.jq} -e 'any(.runtimes[]; .platform == "iOS")' >/dev/null; then
          printf >&2 '\e[1;33mwarning: no iOS simulator runtime is installed for %s; run `sudo xcodebuild -downloadPlatform iOS`\e[0m\n' "$xcode"
        fi
      ) || echo "warning: could not set up $xcode" >&2
    fi

    # Skips the Setup Assistant screens of a first login, which would wait for someone to click
    # through them; the last-seen versions skip the ones after a macOS update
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

    /usr/bin/install -d -o ${user} -g staff ${home}/Library/LaunchAgents
    if ! /usr/bin/cmp -s ${runnerPlist} ${runnerAgent}; then
      echo "installing the runner's launch agent..." >&2
      # root's, so jobs can't change how the runner starts
      /usr/bin/install -m 0644 -o root -g wheel ${runnerPlist} ${runnerAgent}
      # While runner is logged out, the agent starts when it logs in
      if /bin/launchctl print gui/${toString uid} &>/dev/null; then
        /bin/launchctl bootout gui/${toString uid}/${runnerLabel} 2>/dev/null || true
        # bootout can return before launchd lets the label be bootstrapped again
        for attempt in 1 2 3 4 5; do
          if /bin/launchctl bootstrap gui/${toString uid} ${runnerAgent}; then
            break
          elif [[ $attempt == 5 ]]; then
            echo "warning: could not start the runner's launch agent" >&2
          else
            sleep 2
          fi
        done
      fi
    fi
  '';

  launchd.daemons = {
    linux-vm = {
      command = lib.getExe vm;
      serviceConfig = {
        WorkingDirectory = vmDir;
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
        StandardOutPath = "/var/log/linux-vm.log";
        StandardErrorPath = "/var/log/linux-vm.log";
      };
    };
  };
}
