# Runs Forgejo CI jobs on the Mac mini.
#
# - macOS jobs run directly on the host (forgejo-runner's `host` backend) as a hidden
#   `forgejo-runner` user. They aren't isolated from each other or from the host, like the
#   privileged job containers on the Linux runners. The user is a trusted Nix user, so jobs
#   are root-equivalent, as they are in those containers.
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
  user = "forgejo-runner";
  stateDir = "/var/lib/forgejo-runner";
  runnerLog = "${stateDir}/runner.log";

  # Bump with each macOS major upgrade; the files host's ci-bridge runs macos-26 on Blacksmith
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

  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    log.level = "info";
    runner = {
      file = "${stateDir}/global/.runner";
      capacity = 2;
      inherit labels;
    };
    cache = {
      enabled = true;
      dir = "${stateDir}/cache";
    };
    host.workdir_parent = "${stateDir}/work";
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

  # Whether no CI jobs are running, for updates to wait for
  idleCheck = pkgs.writeShellApplication {
    name = "ci-idle";
    runtimeInputs = [ pkgs.openssh ];
    text = ''
      # macOS jobs run as children of the runner daemon
      pid=$(/bin/launchctl print system/${config.launchd.labelPrefix}.forgejo-runner |
        /usr/bin/awk '$1 == "pid" { print $3; exit }')
      if [[ -n $pid ]] && /usr/bin/pgrep -P "$pid" >/dev/null; then
        exit 1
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
      specialArgs = { inherit self; };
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

  users = {
    knownUsers = [ user ];
    knownGroups = [ user ];
    groups.${user}.gid = 450;
    users.${user} = {
      uid = 450;
      gid = 450;
      home = stateDir;
      createHome = true;
      shell = "/bin/bash";
      isHidden = true;
      description = "Forgejo runner";
    };
  };

  # Lets jobs pass the flake's substituters and keys to the daemon, and niks3 push with a
  # post-build hook
  determinateNix.customSettings.trusted-users = [ user ];

  age.secrets = {
    forgejo-runner = {
      file = self + /secrets/forgejo-runner.age;
      owner = user;
      group = user;
    };
    # A copy outside /run/agenix, whose generation symlinks wouldn't resolve in the VM
    forgejo-runner-vm = {
      file = self + /secrets/forgejo-runner.age;
      path = "${vmDir}/secrets/forgejo-runner";
      symlink = false;
    };
  };

  # rotate the daemons' logs at 10 MB, keeping 3
  environment.etc."newsyslog.d/ci.conf".text = ''
    # logfilename        [owner:group]  mode count size when flags
    ${runnerLog}  ${user}:${user}  640  3     10240 *    NJ
    /var/log/linux-vm.log  root:wheel  640  3     10240 *    NJ
  '';

  system.activationScripts.preActivation.text = ''
    mkdir -p ${vmDir}
  '';

  launchd.daemons = {
    forgejo-runner = {
      script = ''
        ${lib.getExe register}
        exec ${lib.getExe pkgs.forgejo-runner} daemon --config ${runnerConfig}
      '';
      environment = {
        HOME = stateDir;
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
      serviceConfig = {
        UserName = user;
        GroupName = user;
        WorkingDirectory = stateDir;
        RunAtLoad = true;
        KeepAlive = true;
        # also covers waiting for agenix on first boot, before the runner is registered
        ThrottleInterval = 30;
        # leave the runner time to cancel its jobs
        ExitTimeOut = 120;
        # launchd opens it as the runner user, who can't write to /var/log
        StandardOutPath = runnerLog;
        StandardErrorPath = runnerLog;
      };
    };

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
