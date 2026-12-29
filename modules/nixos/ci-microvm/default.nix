# Runs Forgejo CI jobs on a host, each in a fresh microVM (./guest.nix).
#
# - Each job's VM has a kernel of its own. Jobs used to run in privileged containers on the
#   host's kernel, which gave them root on the host, and gave their nix builds the host's
#   build user UIDs: the host's nix-daemon kills every process of a build user before it
#   builds with it, so the host's builds killed CI's.
# - Each worker has a slot: cores of its own, so concurrent jobs can't starve each other's
#   tests, and a memory cap of its own. It runs one VM at a time.
# - Slim workers (`slim`) only take ubuntu-slim jobs, in small VMs of their own, so many
#   small jobs can run at once without taking up the full workers, which don't take them.
# - Workers ask Forgejo for waiting jobs they can take, and only start a VM for one, which
#   runs `forgejo-runner one-job --handle` for exactly that job. Each VM gets a runner
#   registration that Forgejo deletes after its one job, so a job that reads it can't use
#   it to take other jobs, and their secrets.
# - Forgejo deletes a VM's runner as soon as its job is cancelled, and turns the runner away
#   from then on, so it never learns of the cancel and would run the job to its end. Its
#   worker shuts the VM down once the runner is gone, and stops it from the host if the guest
#   doesn't power off, such as when it has frozen.
# - With authorizedKeys, the VMs run an SSH server on their address, for a look at a job
#   that seems stuck: `ci-ssh-proxy <slot>` on the host connects to it, for ssh's
#   ProxyCommand (see modules/home-manager/ssh).
# - A worker also shuts its VM down when the guest hasn't started its runner within
#   startTimeout, such as when it missed one of its devices, or when the runner hasn't taken
#   the job by then, which would otherwise hold the worker until jobTimeout. Workers only
#   coordinate with the others on their host, so another host's VM may take the job. Once
#   it has, a VM whose runner never reached Forgejo is shut down too.
# - The VMs' data disks are sparse, so together they may be bigger than the host's free
#   space. A worker only starts a VM when the host's disk has room for every running VM's
#   data disk to grow to its full size, and hostMinFreeGiB on top.
# - The VMs reach the internet through NAT, but not the host, private networks (the LAN, a
#   WireGuard network, a tailnet) or each other.
# - With hostCache, the host serves its Nix store as a binary cache to the VMs (and only to
#   them), which jobs try before any other cache, so paths the host has don't come from the
#   internet. Jobs may read every path in the host's store.
# - Stopping a worker shuts its VM down, which cancels its job. So a switch that changes a
#   worker leaves it running: it exits once it's between two jobs, and systemd starts the new
#   one. Only a switch that removes a worker stops it.
{
  config,
  inputs,
  lib,
  options,
  pkgs,
  self,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
  cfg = config.trev.ciMicrovm;

  user = "ci-microvm";
  claims = "/run/ci-microvm";
  labelSets = import (self + /lib/forgejo-runner/labels.nix) { inherit lib; };

  # The full workers' settings are the module's own, and the slim workers' are under slim.
  # Each pool's VM is evaluated once, and shared by its slots.
  pools = map (pool: pool // { runner = vm pool; }) [
    cfg
    cfg.slim
  ];
  # The full slots come first, so they keep their numbers (and with them their state
  # directories) when slim slots are added
  slots = lib.imap1 (slot: { cpus, pool }: { inherit slot cpus pool; }) (
    lib.concatMap (pool: map (cpus: { inherit cpus pool; }) pool.slots) pools
  );
  unit = slot: "ci-microvm-${toString slot}";
  slice = slot: "${cfg.slicePrefix}${toString slot}";
  # under /etc, a slot's worker in the current configuration, for a running one to compare with
  currentWorker = slot: "ci-microvm/worker-${toString slot}";

  # A slot's service, except for its worker
  serviceConfig = slot: {
    Slice = "${slice slot}.slice";
    StateDirectory = "${cfg.stateDirectory}/${toString slot}";
    StateDirectoryMode = "0700";
    Restart = "always";
    RestartSec = 10;
    # Only the worker gets SIGTERM, and shuts its VM down so the guest's runner can
    # cancel its job; systemd kills what's left once TimeoutStopSec is up
    KillMode = "mixed";
    TimeoutStopSec = 150;
  };

  # the CPU numbers in a cpuset list like 8-9,24-25
  expandCpus =
    cpus:
    lib.concatMap (
      range:
      let
        ends = map lib.toInt (lib.splitString "-" range);
      in
      lib.range (lib.head ends) (lib.last ends)
    ) (lib.splitString "," cpus);
  # A slice's cgroup, which nests in the slices its name's dash-separated prefixes name:
  # system-runner.slice is in system.slice
  sliceCgroup =
    name:
    let
      parts = lib.splitString "-" name;
    in
    "/sys/fs/cgroup/"
    + lib.concatStringsSep "/" (
      lib.genList (i: "${lib.concatStringsSep "-" (lib.take (i + 1) parts)}.slice") (lib.length parts)
    );
  # the slice all the slots nest under, whose CPU time is all CI's
  slotsCgroup = sliceCgroup (lib.removeSuffix "-" cfg.slicePrefix);

  # Each slot's VM is alone on a tap device, with a /30 of this /16
  subnet = "10.233.0.0/16";
  hostAddress = slot: "10.233.${toString slot}.1";
  guestAddress = slot: "10.233.${toString slot}.2";
  tap = slot: "ci-tap${toString slot}";
  # the VMs' SSH server, off port 22, which jobs may want
  sshPort = 22022;
  ssh = cfg.authorizedKeys != [ ];
  dataDiskMiB = pool: pool.dataDiskGiB * 1024;
  # what the VMs may not reach through the host: private networks (the LAN, WireGuard
  # networks, tailnets), link-local addresses, multicast, and the other VMs
  privateRanges = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/4"
  ];

  vm =
    pool:
    (inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {
        inherit inputs self;
        inherit (pool) minFreeGiB labels;
        hostCache = { inherit (cfg.hostCache) enable port publicKey; };
        # microvm.nix formats the data disk with its label, and gives the others serials
        disks = {
          data = "/dev/disk/by-label/ci-data";
          input = "/dev/disk/by-id/virtio-ci-input";
          status = "/dev/disk/by-id/virtio-ci-status";
        };
        staticNetwork = true;
        runnerEnvs = { };
        ssh = {
          inherit (cfg) authorizedKeys;
          listen = toString sshPort;
        };
      };
      modules = [
        inputs.microvm.nixosModules.microvm
        ./guest.nix
        {
          nixpkgs.hostPlatform = pkgs.stdenv.hostPlatform.system;
          # jobs that run VMs (NixOS tests) get nested virtualization
          boot.kernelModules = [ "kvm-amd" ];
          microvm = {
            hypervisor = "qemu";
            vcpu = pool.vcpus;
            mem = pool.memoryMiB;
            # QEMU drops root once it has opened the tap device, KVM and the disks
            inherit user;
            # QEMU pauses a VM whose disk write fails for lack of space on the host by default,
            # which freezes its job without a word until Forgejo gives up on it. The guest gets
            # the error instead, so the job fails with it.
            qemu.extraArgs = [
              "-global"
              "virtio-blk-device.werror=report"
            ];
            # The worker sets TAP to its slot's tap device, which it creates first
            extraArgsScript = "${pkgs.writeShellScript "ci-microvm-network-args" ''
              echo "-netdev tap,id=net0,ifname=$TAP,script=no,downscript=no,vhost=${
                if cfg.vhostNet then "on" else "off"
              } -device virtio-net-device,netdev=net0,mac=02:00:00:00:00:01"
            ''}";
            # relative to the slot's state directory, which the worker runs the VM from
            volumes = [
              {
                image = "data.img";
                label = "ci-data";
                fsType = "btrfs";
                # One copy of the metadata, since the disk only holds what can be made again.
                # The Mac's guest (modules/darwin/ci-vz) formats its own disk, with systemd,
                # which takes no options, so that one keeps btrfs's default of two.
                mkfsExtraArgs = [
                  "--metadata"
                  "single"
                ];
                # the guest mounts it itself, with discard so freed space goes back to the
                # sparse image
                mountPoint = null;
                size = dataDiskMiB pool;
                # O_DIRECT (cache=none): the guest caches the disk itself, and the host's
                # copy of what a job writes counts against the slot's memory cap, where
                # pages being written back can't be reclaimed. A job writing GBs to the
                # disk filled the cap's last GB that way, and the slot's OOM killer took
                # the VM.
                direct = true;
              }
              {
                image = "input.img";
                serial = "ci-input";
                readOnly = true;
                autoCreate = false;
                mountPoint = null;
                size = 1;
              }
              {
                image = "status.img";
                serial = "ci-status";
                autoCreate = false;
                mountPoint = null;
                size = 1;
              }
            ];
          };
        }
      ];
    }).config.microvm.declaredRunner;

  worker =
    {
      slot,
      cpus,
      pool,
    }:
    pkgs.writeShellApplication {
      name = "ci-microvm-worker-${toString slot}";
      runtimeInputs = with pkgs; [
        coreutils
        curl
        forgejo-runner
        gnused
        gnutar
        iproute2
        jq
        util-linux
      ];
      runtimeEnv = {
        URL = cfg.url;
        RUNNER_NAME = "${cfg.name}-${toString slot}";
        LABELS = lib.concatStringsSep "," pool.labels;
        REGISTRATION_TOKEN = cfg.registrationTokenFile;
        API_TOKEN = cfg.apiTokenFile;
        STATE = "/var/lib/${cfg.stateDirectory}/${toString slot}";
        DATA_DISK_MIB = dataDiskMiB pool;
        CLAIMS = claims;
        RUNNER = pool.runner;
        TAP = tap slot;
        HOST_ADDRESS = "${hostAddress slot}/30";
        GUEST_ADDRESS = "${guestAddress slot}/30";
        GATEWAY = hostAddress slot;
        JOB_TIMEOUT = cfg.jobTimeout;
        START_TIMEOUT = cfg.startTimeout;
        CPUS = if cpus == null then "" else cpus;
        CHECK_IDLE = lib.boolToString cfg.idleCores.enable;
        IDLE_CPUS = if cfg.idleCores.cpus == null then "" else cfg.idleCores.cpus;
        CI_CGROUP = if cfg.idleCores.cpus == null then "" else slotsCgroup;
        MAX_BUSY = cfg.idleCores.maxBusy;
        SAMPLE = cfg.idleCores.sampleSeconds;
        WAIT_WHILE = if cfg.waitWhile == null then "" else cfg.waitWhile;
        AVAILABLE_LABELS = "";
        INTERVAL = cfg.pollInterval;
        WORKERS = lib.length slots;
        LAUNCHER = if pool.launcher == null then "" else pool.launcher;
        PREPARE = "";
        HOST_MIN_FREE_MIB = cfg.hostMinFreeGiB * 1024;
        CURRENT_WORKER = "/etc/${currentWorker slot}";
        # not used by the worker, but makes it a different one when its service changes, so it
        # restarts for that too
        SERVICE = builtins.hashString "sha256" (builtins.toJSON (serviceConfig slot));
      };
      text = builtins.readFile ./worker.sh;
    };

  # lets the VMs reach the host's binary cache, and nothing else of the host
  cacheRule = "-i ci-tap+ -s ${subnet} -p tcp --dport ${toString cfg.hostCache.port} -j ACCEPT";
  # lets the VMs' SSH servers answer the host's connections, which they can't start themselves
  sshRule = "-i ci-tap+ -s ${subnet} -p tcp --sport ${toString sshPort} -m conntrack --ctstate ESTABLISHED -j ACCEPT";

  # Connects stdin and stdout to a slot's VM's SSH server, for ssh's ProxyCommand. It takes
  # the slot's number, or the name of its runner, which ends in it.
  sshProxy = pkgs.writeShellApplication {
    name = "ci-ssh-proxy";
    runtimeInputs = [ pkgs.socat ];
    text = ''
      slot=''${1:-}
      slot=''${slot##*-}
      if [[ ! $slot =~ ^[1-9][0-9]*$ ]] || ((slot > ${toString (lib.length slots)})); then
        echo "usage: ci-ssh-proxy <slot or runner name>, for slots 1 to ${toString (lib.length slots)}" >&2
        exit 2
      fi
      exec socat STDIO "TCP:10.233.$slot.2:${toString sshPort}"
    '';
  };

  # Keeps the VMs from forwarding anything while the rules that limit it are replaced, which
  # happens while jobs run
  firewallGuard = ''
    for cmd in iptables ip6tables; do
      $cmd -w -C FORWARD -i ci-tap+ -j DROP 2>/dev/null || $cmd -w -I FORWARD -i ci-tap+ -j DROP
    done
  '';
  # Run by the NixOS firewall when the host has it, or by a service of their own otherwise
  firewallStart = ''
    for cmd in iptables ip6tables; do
      # The VMs may not reach the host itself
      $cmd -w -C INPUT -i ci-tap+ -j DROP 2>/dev/null || $cmd -w -I INPUT -i ci-tap+ -j DROP
      $cmd -w -N ci-microvm-fwd 2>/dev/null || $cmd -w -F ci-microvm-fwd
      $cmd -w -C FORWARD -j ci-microvm-fwd 2>/dev/null || $cmd -w -I FORWARD -j ci-microvm-fwd
    done
    ${lib.optionalString cfg.hostCache.enable ''

      # ...but for the host's binary cache, ahead of the rule above
      iptables -w -C INPUT ${cacheRule} 2>/dev/null || iptables -w -I INPUT ${cacheRule}
    ''}
    ${lib.optionalString ssh ''

      # ...and for their SSH servers' replies to the host
      iptables -w -C INPUT ${sshRule} 2>/dev/null || iptables -w -I INPUT ${sshRule}
    ''}

    # They may reach the internet, but no private addresses
    iptables -w -A ci-microvm-fwd -o ci-tap+ -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    iptables -w -A ci-microvm-fwd -o ci-tap+ -j DROP
    ${lib.concatMapStrings (range: ''
      iptables -w -A ci-microvm-fwd -i ci-tap+ -d ${range} -j DROP
    '') privateRanges}
    iptables -w -A ci-microvm-fwd -i ci-tap+ -j ACCEPT

    # They have no IPv6 to forward
    ip6tables -w -A ci-microvm-fwd -i ci-tap+ -j DROP
    ip6tables -w -A ci-microvm-fwd -o ci-tap+ -j DROP

    iptables -w -t nat -N ci-microvm-nat 2>/dev/null || iptables -w -t nat -F ci-microvm-nat
    iptables -w -t nat -C POSTROUTING -j ci-microvm-nat 2>/dev/null || iptables -w -t nat -A POSTROUTING -j ci-microvm-nat
    iptables -w -t nat -A ci-microvm-nat -s ${subnet} ! -d ${subnet} -j MASQUERADE

    # the rules are complete, so what firewallGuard or firewallStop put in front of them can go
    for cmd in iptables ip6tables; do
      $cmd -w -D FORWARD -i ci-tap+ -j DROP 2>/dev/null || true
    done
  '';
  # Leaves firewallGuard's rule, so VMs that still run have no network: a reload of the NixOS
  # firewall stops and starts it
  firewallStop = ''
    ${firewallGuard}
    for cmd in iptables ip6tables; do
      $cmd -w -D INPUT -i ci-tap+ -j DROP 2>/dev/null || true
      $cmd -w -D FORWARD -j ci-microvm-fwd 2>/dev/null || true
      $cmd -w -F ci-microvm-fwd 2>/dev/null || true
      $cmd -w -X ci-microvm-fwd 2>/dev/null || true
    done
    ${lib.optionalString cfg.hostCache.enable ''
      iptables -w -D INPUT ${cacheRule} 2>/dev/null || true
    ''}
    iptables -w -D INPUT ${sshRule} 2>/dev/null || true
    iptables -w -t nat -D POSTROUTING -j ci-microvm-nat 2>/dev/null || true
    iptables -w -t nat -F ci-microvm-nat 2>/dev/null || true
    iptables -w -t nat -X ci-microvm-nat 2>/dev/null || true
  '';
  firewallService = !config.networking.firewall.enable;

  # Options of a pool of workers that take the same jobs in VMs of the same size
  poolOptions = defaults: {
    slots = mkOption (
      {
        type = types.listOf (types.nullOr types.str);
        description = ''
          One cpuset list per worker, which runs one VM at a time on those CPUs, or null for a
          worker without cores of its own, whose VMs run on any of the host's CPUs, or on the
          ones its {option}`launcher` picks.
        '';
      }
      // lib.optionalAttrs (defaults ? slots) { default = defaults.slots; }
    );

    labels = mkOption {
      type = types.listOf types.str;
      default = defaults.labels;
      description = "Runner labels, in the registration form `name:docker://image`.";
    };

    launcher = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "bench-run --ci --cores 2 --";
      description = ''
        Command the workers start each VM through, followed by the VM's command, such as one
        that reserves cores for it. Exit status 75 means it couldn't start the VM right now:
        the worker gives the job back and tries again later.
      '';
    };

    slotMemory = mkOption {
      type = types.str;
      default = defaults.slotMemory;
      description = "Memory cap of each slot, which its VM's memory and QEMU have to fit in.";
    };

    cpuWeight = mkOption {
      type = types.nullOr (types.ints.between 1 10000);
      default = defaults.cpuWeight or null;
      description = ''
        CPU weight of each slot's slice, or null for systemd's default of 100. It only matters
        against the other slots under the same parent slice, on CPUs they share.
      '';
    };

    vcpus = mkOption {
      type = types.ints.positive;
      default = defaults.vcpus;
      description = "Virtual CPUs of each VM; the CPUs in its slot.";
    };

    memoryMiB = mkOption {
      type = types.ints.positive;
      default = defaults.memoryMiB;
      description = "Memory of each VM, leaving room for QEMU in the slot's cap.";
    };

    dataDiskGiB = mkOption {
      type = types.ints.positive;
      default = defaults.dataDiskGiB;
      description = ''
        Size of each slot's sparse data disk, which holds each job's container (and with it
        the job's /nix store), and keeps podman's images and the actions caches between
        jobs. Raising it grows the slots' existing disks; lowering it replaces bigger ones,
        and the caches on them, with new disks before their slots' next jobs.
      '';
    };

    minFreeGiB = mkOption {
      type = types.ints.positive;
      default = defaults.minFreeGiB;
      description = ''
        Free space on the data disk that each job starts with. Before a job, the guest
        removes all images when the disk has less, and then the actions caches if that
        wasn't enough.
      '';
    };
  };
in
{
  # the full workers' settings are the module's own
  options.trev.ciMicrovm =
    poolOptions {
      labels = labelSets.forgejo;
      slotMemory = "8G";
      vcpus = 4;
      memoryMiB = 7 * 1024;
      dataDiskGiB = 48;
      minFreeGiB = 40;
    }
    // {
      enable = mkEnableOption "Forgejo CI jobs in per-job microVMs";

      name = mkOption {
        type = types.str;
        default = config.networking.hostName;
        description = "Name of the runners the VMs register, followed by their slot's number.";
      };

      url = mkOption {
        type = types.str;
        default = "https://trev.zip/";
        description = "Forgejo instance the runners take jobs from.";
      };

      registrationTokenFile = mkOption {
        type = types.str;
        description = "File with a `TOKEN=` line holding an instance-wide runner registration token.";
      };

      apiTokenFile = mkOption {
        type = types.str;
        description = "File with a `TOKEN=` line holding a `read:admin` token, to list waiting jobs.";
      };

      slicePrefix = mkOption {
        type = types.str;
        default = "ci-";
        description = "Prefix of the slot slices, followed by their number.";
      };

      # Workers that only take ubuntu-slim jobs, in small VMs of their own. Their slots are
      # numbered after the full slots'.
      slim = poolOptions {
        slots = [ ];
        labels = labelSets.slim;
        slotMemory = "2560M";
        # they can share the full slots' CPUs, where the full slots' jobs come first
        cpuWeight = 10;
        vcpus = 1;
        # QEMU's microvm machine hangs with exactly 2 GiB:
        # https://github.com/microvm-nix/microvm.nix/issues/171
        memoryMiB = 2000;
        dataDiskGiB = 12;
        minFreeGiB = 8;
      };

      authorizedKeys = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = ''
          SSH keys that may log into the VMs as root, through the host with
          `ci-ssh-proxy <slot>` as ssh's ProxyCommand. None leaves the VMs without SSH.
        '';
      };

      vhostNet = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the VMs' network goes through /dev/vhost-net, which needs it on the host.";
      };

      hostCache = {
        enable = mkEnableOption "serving the host's Nix store to the VMs as a binary cache";

        signKeyFile = mkOption {
          type = types.str;
          description = "File with the secret key that signs the host's store paths for the VMs.";
        };

        publicKey = mkOption {
          type = types.str;
          description = "Public key of {option}`signKeyFile`, which the VMs' jobs trust.";
        };

        port = mkOption {
          type = types.port;
          default = 5000;
          description = "Port the cache listens on, open to the VMs only.";
        };
      };

      stateDirectory = mkOption {
        type = types.str;
        default = "ci-microvm";
        description = "Directory under /var/lib with each slot's disks and unused registration.";
      };

      hostMinFreeGiB = mkOption {
        type = types.ints.unsigned;
        default = 16;
        description = ''
          Free space the workers leave on the disk that holds {option}`stateDirectory`, on top
          of the room every running VM's sparse data disk needs to grow to its full size. A
          worker only starts a VM when there's that much room, and otherwise leaves its job to
          other slots and hosts until there is.
        '';
      };

      pollInterval = mkOption {
        type = types.ints.between 1 30;
        default = 10;
        description = "Seconds a worker waits after finding no job it can take. A worker also checks its VM's runner this often, which has to leave time for its requests within the minute Forgejo keeps a runner online after its last request, so a runner that took its job is seen online.";
      };

      jobTimeout = mkOption {
        type = types.str;
        default = "4h";
        description = "How long a VM may run, longer than the runner's own 3 hour job timeout.";
      };

      startTimeout = mkOption {
        type = types.ints.positive;
        default = 300;
        description = "Seconds a VM gets to start its runner and take its job, after which it's shut down, such as when its guest missed one of its devices.";
      };

      idleCores = {
        enable = mkEnableOption "only starting jobs while the host leaves a slot's cores idle";

        cpus = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "8-15,24-31";
          description = ''
            CPUs the workers sample, as a cpuset list, instead of each one its own slot's: for
            slots that share CPUs, such as slim ones. Every slot's CPUs need to be among them.
            The CPU time of the slice the slots nest under doesn't count as the host's use, so
            nothing but the slots may run in it.
          '';
        };

        maxBusy = mkOption {
          type = types.ints.between 0 100;
          default = 25;
          description = "Percent of the sampled cores the host may use for a worker to start a job.";
        };

        sampleSeconds = mkOption {
          type = types.ints.positive;
          default = 5;
          description = "How long a worker samples its cores' use before starting a job.";
        };
      };

      waitWhile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Command that workers run before taking a job, starting none while it succeeds.";
      };

      idleCheck = mkOption {
        type = types.package;
        readOnly = true;
        description = "Command that succeeds while no worker runs a VM, which the host's garbage collection waits for.";
      };
    };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.idleCores.enable -> lib.all ({ cpus, ... }: cpus != null) slots;
          message = "trev.ciMicrovm.idleCores needs every slot, slim ones too, to have a cpuset";
        }
        {
          assertion =
            cfg.idleCores.cpus != null
            -> lib.all (
              { cpus, ... }:
              cpus != null && lib.all (cpu: lib.elem cpu (expandCpus cfg.idleCores.cpus)) (expandCpus cpus)
            ) slots;
          message = "trev.ciMicrovm.idleCores.cpus needs to include every slot's CPUs";
        }
        {
          assertion = cfg.idleCores.cpus != null -> lib.hasSuffix "-" cfg.slicePrefix;
          message = "trev.ciMicrovm.idleCores.cpus needs a slicePrefix ending in a dash, so the slots nest in one slice";
        }
        {
          assertion = cfg.minFreeGiB < cfg.dataDiskGiB;
          message = "trev.ciMicrovm.minFreeGiB needs to be less than dataDiskGiB";
        }
        {
          assertion = cfg.slim.minFreeGiB < cfg.slim.dataDiskGiB;
          message = "trev.ciMicrovm.slim.minFreeGiB needs to be less than slim.dataDiskGiB";
        }
        {
          # it listens on every address, and only the firewall keeps the network out
          assertion = cfg.hostCache.enable -> config.networking.firewall.enable;
          message = "trev.ciMicrovm.hostCache needs the host's firewall";
        }
      ];

      # QEMU runs as the VMs' user (after opening its devices as root), and nothing else does
      trev.ciMicrovm.idleCheck = pkgs.writeShellApplication {
        name = "ci-microvm-idle";
        runtimeInputs = [ pkgs.procps ];
        text = "! pgrep -u ${user} >/dev/null";
      };

      environment = {
        systemPackages = lib.optional ssh sshProxy;
        etc = lib.listToAttrs (
          map (
            { slot, ... }@slotConfig:
            lib.nameValuePair (currentWorker slot) { source = lib.getExe (worker slotConfig); }
          ) slots
        );
      };

      services.harmonia.cache = mkIf cfg.hostCache.enable {
        enable = true;
        signKeyPaths = [ cfg.hostCache.signKeyFile ];
        settings = {
          # The VMs' tap devices don't exist until their workers create them, so it listens on
          # every address, which the firewall limits to the VMs
          bind = "0.0.0.0:${toString cfg.hostCache.port}";
          # Jobs try it before other caches: nix.trev.zip's is 30 and cache.nixos.org's 40, and
          # Nix tries caches of the same priority in no set order
          priority = 20;
        };
      };

      users = {
        users.${user} = {
          isSystemUser = true;
          group = user;
        };
        groups.${user} = { };
      };

      systemd = {
        # Slots nest under a parent slice when their prefix names one, such as ci- in ci.slice
        slices = lib.listToAttrs (
          map (
            {
              slot,
              cpus,
              pool,
            }:
            lib.nameValuePair (slice slot) {
              sliceConfig = {
                MemoryMax = pool.slotMemory;
                MemorySwapMax = 0;
              }
              // lib.optionalAttrs (cpus != null) { AllowedCPUs = cpus; }
              // lib.optionalAttrs (pool.cpuWeight != null) { CPUWeight = pool.cpuWeight; };
            }
          ) slots
        );

        # the workers claim jobs here, so two of them don't start a VM for the same one
        tmpfiles.rules = [ "d ${claims} 0700 root root 1d" ];

        services =
          lib.listToAttrs (
            map (
              { slot, ... }@slotConfig:
              lib.nameValuePair (unit slot) {
                description = "CI microVM worker ${toString slot}";
                wantedBy = [ "multi-user.target" ];
                wants = [ "network-online.target" ];
                requires = lib.optional firewallService "ci-microvm-firewall.service";
                after = [
                  "network-online.target"
                  (if firewallService then "ci-microvm-firewall.service" else "firewall.service")
                ];
                environment.SLOT = toString slot;
                # the worker restarts itself, between two jobs
                restartIfChanged = false;
                serviceConfig = serviceConfig slot // {
                  ExecStart = lib.getExe (worker slotConfig);
                };
              }
            ) slots
          )
          // lib.optionalAttrs firewallService {
            ci-microvm-firewall = {
              description = "Firewall rules for the CI microVMs";
              wantedBy = [ "multi-user.target" ];
              path = [ config.networking.firewall.package ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = firewallStart;
              preStop = firewallStop;
              # The workers require it, so stopping it would stop them, and cancel their jobs
              reloadIfChanged = true;
              reload = ''
                ${firewallGuard}
                iptables -w -D INPUT ${sshRule} 2>/dev/null || true
                ${firewallStart}
              '';
            };
          };
      };

      networking = {
        networkmanager.unmanaged = mkIf config.networking.networkmanager.enable [
          "interface-name:ci-tap*"
        ];
        firewall = mkIf (!firewallService) {
          extraCommands = firewallStart;
          extraStopCommands = firewallStop;
        };
      };
      boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = true;
    })

    # Garbage collection waits until no job is running
    (lib.optionalAttrs (options ? trev.update) {
      trev.update.gc.idle.checks = mkIf cfg.enable [ [ (lib.getExe cfg.idleCheck) ] ];
    })
  ];
}
