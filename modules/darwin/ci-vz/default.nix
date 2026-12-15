# nix-darwin counterpart of modules/nixos/ci-microvm: runs Forgejo's Linux CI jobs on a Mac,
# each in a fresh VM on Apple's Virtualization.framework, started with vzvm.
#
# - The VMs run the same guest as the NixOS hosts' (modules/nixos/ci-microvm/guest.nix), and
#   their workers the same worker.sh: they ask Forgejo for waiting jobs they can take, and only
#   start a VM for one, with a runner registration that Forgejo deletes after its one job.
# - Each VM boots from an erofs image of its closure onto a tmpfs root, so nothing a job does
#   outlives it except what it leaves on its slot's data disk, which keeps podman's images
#   and the actions caches between jobs. Nothing of the host's, its Nix store included, is
#   shared with the VMs.
# - The VM's memory goes back to macOS once its job is done and the VM exits: a VM that
#   stays up keeps all the memory it ever touched, since Virtualization.framework's balloon
#   gives none of it back.
# - The VMs get their address from Virtualization.framework's NAT, which would let them
#   reach the host, the LAN and other private networks (a tailnet) too. pf rules stop that;
#   the workers load them before each VM, and start none without them. They don't stop VMs
#   on the same NAT network from reaching each other at layer 2, so one worker at a time is
#   the safe setup for now.
# - macOS cores can't be reserved like Linux cpusets, so the workers don't check whether
#   the host leaves them idle.
# - Stopping a worker (including on a switch that changes it) shuts its VM down, which
#   cancels its job.
{
  config,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (lib) mkEnableOption mkOption types;
  cfg = config.trev.ciVz;

  stateDirectory = "/var/lib/ci-vz";
  claims = "/var/run/ci-vz";
  label = slot: "${config.launchd.labelPrefix}.ci-vz-${toString slot}";
  log = slot: "/var/log/ci-vz-${toString slot}.log";
  slots = lib.range 1 cfg.workers;

  # The pf anchor the rules go in: the main ruleset macOS loads at boot evaluates every
  # anchor under com.apple, in the order of their names, and quick rules end the evaluation
  anchor = "com.apple/100.ci-vz";
  # Virtualization.framework's NAT network, on the bridge vmnet creates for it
  bridge = "bridge100";
  subnet = "192.168.64.0/24";
  hostAddress = "192.168.64.1";
  privateRanges = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/4"
  ];

  # The VMs may ask the host for an address, but reach nothing else of it, nor private
  # networks, nor anything over IPv6, which the guests don't use
  pfRules = pkgs.writeText "ci-vz.pf.conf" ''
    pass in quick on ${bridge} inet proto udp from any port 68 to { ${hostAddress}, 255.255.255.255 } port 67
    block drop in quick inet from ${subnet} to { ${lib.concatStringsSep ", " privateRanges} }
    block drop in quick on ${bridge} inet6 all
  '';

  firewall = pkgs.writeShellApplication {
    name = "ci-vz-firewall";
    runtimeInputs = [ pkgs.gnugrep ];
    text = ''
      # Without the main ruleset's anchor point, the anchor's rules would never be evaluated
      if ! /sbin/pfctl -s rules 2>/dev/null | grep -qF 'anchor "com.apple/*"'; then
        echo "error: pf's main ruleset has no com.apple anchor point, so the VMs can't be firewalled" >&2
        exit 1
      fi
      # pfctl warns about -f flushing the main ruleset every time, even into an anchor
      if ! output=$(/sbin/pfctl -a ${anchor} -f ${pfRules} 2>&1); then
        echo "$output" >&2
        exit 1
      fi
      if ! /sbin/pfctl -a ${anchor} -s rules 2>/dev/null | grep -q '^block'; then
        echo "error: the VMs' pf rules didn't load" >&2
        exit 1
      fi
      # Each user of pf enables it with a reference of its own, which this keeps
      if ! /sbin/pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'; then
        /sbin/pfctl -q -E
      fi
    '';
  };

  guest =
    (inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {
        inherit inputs self;
        inherit (cfg) minFreeGiB labels runnerEnvs;
        hostCache.enable = false;
        # in the order of the VM's disks (see run below), after the store image's /dev/vda
        disks = {
          data = "/dev/vdb";
          input = "/dev/vdc";
          status = "/dev/vdd";
        };
        staticNetwork = false;
      };
      modules = [
        "${inputs.nixpkgs}/nixos/modules/virtualisation/vz-vm.nix"
        ../../nixos/ci-microvm/guest.nix
        {
          nixpkgs.hostPlatform = "aarch64-linux";
          virtualisation = {
            host.pkgs = pkgs;
            cores = cfg.vcpus;
            memorySize = cfg.memoryMiB;
            # the guest doesn't run Nix itself, and jobs build in their containers
            writableStore = false;
            vz = {
              diskImage = null;
              rosetta.enable = false;
            };
          };
          # the data disk starts out empty, and the guest formats it the first time
          fileSystems."/var/lib/ci".autoFormat = true;
          # the console is the worker's log, with no one to log in on it
          systemd.services."serial-getty@hvc0".enable = false;
        }
      ];
    }).config;

  toplevel = guest.system.build.toplevel;

  # The guest's closure as an erofs image, which the VMs boot from read-only. Built on the
  # host, from the closure the Linux builder built.
  storeImage = pkgs.runCommand "ci-vz-store.img" { } (
    import "${inputs.nixpkgs}/nixos/lib/erofs-store-image.nix" {
      hostPkgs = pkgs;
      storePaths = "${pkgs.closureInfo { rootPaths = [ toplevel ]; }}/store-paths";
      label = "nix-store";
      destination = "$out";
    }
  );

  vmConfig = (pkgs.formats.json { }).generate "ci-vz.json" {
    cpuCount = cfg.vcpus;
    memorySizeMiB = cfg.memoryMiB;
    kernel = "${toplevel}/kernel";
    initrd = "${toplevel}/initrd";
    cmdline = toString (
      [
        "console=hvc0"
        "init=${toplevel}/init"
      ]
      ++ guest.boot.kernelParams
    );
    # the console goes to the worker's log, like the NixOS hosts' VMs' to their journal
    console = {
      mode = "file";
      path = "/dev/stdout";
    };
  };

  # Runs the VM from the slot's state directory, which the worker runs it from, with the
  # interface worker.sh expects of microvm.nix's runners. Without a shutdown command, the
  # worker shuts the VM down with SIGTERM, which vzvm passes on to the guest.
  run = pkgs.writeShellApplication {
    name = "microvm-run";
    runtimeInputs = with pkgs; [
      coreutils
      jq
    ];
    runtimeEnv = {
      DATA_DISK_MIB = cfg.dataDiskGiB * 1024;
    };
    text = ''
      config=$PWD/vzvm.json

      # A VM whose worker was killed before it could shut it down still has the data disk
      # open. vzvm forces its guest off 30 seconds after a SIGTERM.
      for attempt in {1..6}; do
        pids=$(/usr/bin/pgrep -f -- "bin/vzvm $config\$" || true)
        [[ -n $pids ]] || break
        signal=TERM
        ((attempt < 5)) || signal=KILL
        echo "Stopping the slot's previous VM ($pids) with SIG$signal" >&2
        # shellcheck disable=SC2086
        kill -s "$signal" $pids 2>/dev/null || true
        sleep 10
      done

      # sparse; the guest formats it on its first boot, and grows its filesystem to fill it
      [[ -e data.img ]] || truncate -s "''${DATA_DISK_MIB}M" data.img

      jq --arg store ${storeImage} --arg dir "$PWD" '.disks = [
        {path: $store, readOnly: true},
        {path: "\($dir)/data.img"},
        {path: "\($dir)/input.img", readOnly: true},
        {path: "\($dir)/status.img"}
      ]' ${vmConfig} >"$config"

      exec ${lib.getExe pkgs.vzvm} "$config"
    '';
  };

  runner = pkgs.runCommand "ci-vz-runner" { } ''
    mkdir -p $out/bin
    ln -s ${lib.getExe run} $out/bin/microvm-run
  '';

  worker =
    slot:
    pkgs.writeShellApplication {
      name = "ci-vz-worker-${toString slot}";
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
        RUNNER_NAME = "${cfg.name}-${toString slot}";
        LABELS = lib.concatStringsSep "," cfg.labels;
        REGISTRATION_TOKEN = cfg.registrationTokenFile;
        API_TOKEN = cfg.apiTokenFile;
        STATE = "${stateDirectory}/${toString slot}";
        DATA_DISK_MIB = cfg.dataDiskGiB * 1024;
        CLAIMS = claims;
        RUNNER = runner;
        TAP = "";
        HOST_ADDRESS = "";
        GUEST_ADDRESS = "";
        GATEWAY = "";
        JOB_TIMEOUT = cfg.jobTimeout;
        CPUS = "";
        CHECK_IDLE = "false";
        MAX_BUSY = 0;
        SAMPLE = 0;
        WAIT_WHILE = "";
        INTERVAL = cfg.pollInterval;
        WORKERS = cfg.workers;
        LAUNCHER = "";
        PREPARE = lib.getExe firewall;
      };
      text = builtins.readFile ../../nixos/ci-microvm/worker.sh;
    };
in
{
  options.trev.ciVz = {
    enable = mkEnableOption "Forgejo's Linux CI jobs in per-job VMs on Virtualization.framework";

    name = mkOption {
      type = types.str;
      default = "${config.networking.hostName}-linux";
      description = "Name of the runners the VMs register, followed by their worker's number.";
    };

    url = mkOption {
      type = types.str;
      default = "https://trev.zip/";
      description = "Forgejo instance the runners take jobs from.";
    };

    labels = mkOption {
      type = types.listOf types.str;
      default = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).arm;
      description = "Runner labels, in the registration form `name:docker://image`.";
    };

    registrationTokenFile = mkOption {
      type = types.str;
      description = "File with a `TOKEN=` line holding an instance-wide runner registration token.";
    };

    apiTokenFile = mkOption {
      type = types.str;
      description = "File with a `TOKEN=` line holding a `read:admin` token, to list waiting jobs.";
    };

    workers = mkOption {
      type = types.ints.positive;
      default = 1;
      description = "Workers, each of which runs one VM at a time.";
    };

    vcpus = mkOption {
      type = types.ints.positive;
      default = 4;
      description = "Virtual CPUs of each VM.";
    };

    memoryMiB = mkOption {
      type = types.ints.positive;
      default = 7 * 1024;
      description = "Memory of each VM, which macOS gets back once the VM's job is done.";
    };

    dataDiskGiB = mkOption {
      type = types.ints.positive;
      default = 48;
      description = ''
        Size of each worker's sparse data disk, which holds each job's container (and with it
        the job's /nix store), and keeps podman's images and the actions caches between
        jobs. Raising it grows the existing disks; lowering it doesn't shrink them.
      '';
    };

    minFreeGiB = mkOption {
      type = types.ints.positive;
      default = 32;
      description = ''
        Free space on the data disk that each job starts with. Before a job, the guest
        removes all images when the disk has less, and then the actions caches if that
        wasn't enough.
      '';
    };

    runnerEnvs = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Variables the runner sets in every job.";
    };

    pollInterval = mkOption {
      type = types.ints.positive;
      default = 10;
      description = "Seconds a worker waits after finding no job it can take.";
    };

    jobTimeout = mkOption {
      type = types.str;
      default = "4h";
      description = "How long a VM may run, longer than the runner's own 3 hour job timeout.";
    };

    idleCheck = mkOption {
      type = types.package;
      readOnly = true;
      description = "Command that succeeds while no worker runs a VM, for updates to wait for.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.minFreeGiB < cfg.dataDiskGiB;
        message = "trev.ciVz.minFreeGiB needs to be less than dataDiskGiB";
      }
    ];

    trev.ciVz.idleCheck = pkgs.writeShellScriptBin "ci-vz-idle" ''
      ! /usr/bin/pgrep -x vzvm >/dev/null
    '';

    launchd.daemons = lib.listToAttrs (
      map (
        slot:
        lib.nameValuePair "ci-vz-${toString slot}" {
          serviceConfig = {
            Label = label slot;
            # /nix is its own volume, which may not be mounted yet at boot. /var/run is
            # emptied at boot, which also drops claims that a killed worker left.
            ProgramArguments = [
              "/bin/sh"
              "-c"
              ''
                /bin/wait4path /nix/store &&
                  /bin/mkdir -p -m 0700 ${claims} ${stateDirectory}/${toString slot} &&
                  exec ${lib.getExe (worker slot)}
              ''
            ];
            EnvironmentVariables.SLOT = toString slot;
            RunAtLoad = true;
            KeepAlive = true;
            ThrottleInterval = 10;
            # leave the worker time to shut its VM down, which cancels its job
            ExitTimeOut = 150;
            StandardOutPath = log slot;
            StandardErrorPath = log slot;
          };
        }
      ) slots
    );

    # rotate the workers' logs, which have their VMs' consoles too, at 10 MB, keeping 3
    environment.etc."newsyslog.d/ci-vz.conf".text = ''
      # logfilename        [owner:group]  mode count size when flags
    ''
    + lib.concatMapStrings (slot: ''
      ${log slot}  root:wheel  640  3     10240 *    NJ
    '') slots;
  };
}
