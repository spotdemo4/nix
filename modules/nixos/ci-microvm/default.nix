# Runs Forgejo CI jobs on a host, each in a fresh microVM (./guest.nix).
#
# - Each job's VM has a kernel of its own. Jobs used to run in privileged containers on the
#   host's kernel, which gave them root on the host, and gave their nix builds the host's
#   build user UIDs: the host's nix-daemon kills every process of a build user before it
#   builds with it, so the host's builds killed CI's.
# - Each worker has a slot: cores of its own, so concurrent jobs can't starve each other's
#   tests, and a memory cap of its own. It runs one VM at a time.
# - Workers ask Forgejo for waiting jobs they can take, and only start a VM for one, which
#   runs `forgejo-runner one-job --handle` for exactly that job. Each VM gets a runner
#   registration that Forgejo deletes after its one job, so a job that reads it can't use
#   it to take other jobs, and their secrets.
# - Forgejo deletes a VM's runner as soon as its job is cancelled, and turns the runner away
#   from then on, so it never learns of the cancel and would run the job to its end. Its
#   worker shuts the VM down once the runner is gone, and stops it from the host if the guest
#   doesn't power off, such as when it has frozen.
# - A worker also shuts its VM down when the guest hasn't taken its job within startTimeout,
#   such as when it couldn't read its disks, which would otherwise hold the worker until
#   jobTimeout.
# - The VMs reach the internet through NAT, but not the host, private networks (the LAN, a
#   WireGuard network, a tailnet) or each other.
# - With hostCache, the host serves its Nix store as a binary cache to the VMs (and only to
#   them), which jobs try before any other cache, so paths the host has don't come from the
#   internet. Jobs may read every path in the host's store.
# - Stopping a worker (including on a deploy that changes it) shuts its VM down, which
#   cancels its job. Updates can wait for no VM to be running with idleCheck.
{
  config,
  inputs,
  lib,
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
  slots = lib.imap1 (slot: cpus: { inherit slot cpus; }) cfg.slots;
  unit = slot: "ci-microvm-${toString slot}";
  slice = slot: "${cfg.slicePrefix}${toString slot}";

  # Each slot's VM is alone on a tap device, with a /30 of this /16
  subnet = "10.233.0.0/16";
  hostAddress = slot: "10.233.${toString slot}.1";
  guestAddress = slot: "10.233.${toString slot}.2";
  tap = slot: "ci-tap${toString slot}";
  dataDiskMiB = cfg.dataDiskGiB * 1024;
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
    (inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {
        inherit inputs self;
        inherit (cfg) minFreeGiB labels;
        hostCache = { inherit (cfg.hostCache) enable port publicKey; };
        # microvm.nix formats the data disk with its label, and gives the others serials
        disks = {
          data = "/dev/disk/by-label/ci-data";
          input = "/dev/disk/by-id/virtio-ci-input";
          status = "/dev/disk/by-id/virtio-ci-status";
        };
        staticNetwork = true;
        runnerEnvs = { };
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
            vcpu = cfg.vcpus;
            mem = cfg.memoryMiB;
            # QEMU drops root once it has opened the tap device, KVM and the disks
            inherit user;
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
                # the guest mounts it itself, with discard so freed space goes back to the
                # sparse image
                mountPoint = null;
                size = dataDiskMiB;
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
    { slot, cpus }:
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
      ];
      runtimeEnv = {
        URL = cfg.url;
        RUNNER_NAME = "${cfg.name}-${toString slot}";
        LABELS = lib.concatStringsSep "," cfg.labels;
        REGISTRATION_TOKEN = cfg.registrationTokenFile;
        API_TOKEN = cfg.apiTokenFile;
        STATE = "/var/lib/${cfg.stateDirectory}/${toString slot}";
        DATA_DISK_MIB = dataDiskMiB;
        CLAIMS = claims;
        RUNNER = vm;
        TAP = tap slot;
        HOST_ADDRESS = "${hostAddress slot}/30";
        GUEST_ADDRESS = "${guestAddress slot}/30";
        GATEWAY = hostAddress slot;
        JOB_TIMEOUT = cfg.jobTimeout;
        START_TIMEOUT = cfg.startTimeout;
        CPUS = if cpus == null then "" else cpus;
        CHECK_IDLE = lib.boolToString cfg.idleCores.enable;
        MAX_BUSY = cfg.idleCores.maxBusy;
        SAMPLE = cfg.idleCores.sampleSeconds;
        WAIT_WHILE = if cfg.waitWhile == null then "" else cfg.waitWhile;
        INTERVAL = cfg.pollInterval;
        WORKERS = lib.length cfg.slots;
        LAUNCHER = if cfg.launcher == null then "" else cfg.launcher;
        PREPARE = "";
      };
      text = builtins.readFile ./worker.sh;
    };

  # lets the VMs reach the host's binary cache, and nothing else of the host
  cacheRule = "-i ci-tap+ -s ${subnet} -p tcp --dport ${toString cfg.hostCache.port} -j ACCEPT";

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
  '';
  firewallStop = ''
    for cmd in iptables ip6tables; do
      $cmd -w -D INPUT -i ci-tap+ -j DROP 2>/dev/null || true
      $cmd -w -D FORWARD -j ci-microvm-fwd 2>/dev/null || true
      $cmd -w -F ci-microvm-fwd 2>/dev/null || true
      $cmd -w -X ci-microvm-fwd 2>/dev/null || true
    done
    ${lib.optionalString cfg.hostCache.enable ''
      iptables -w -D INPUT ${cacheRule} 2>/dev/null || true
    ''}
    iptables -w -t nat -D POSTROUTING -j ci-microvm-nat 2>/dev/null || true
    iptables -w -t nat -F ci-microvm-nat 2>/dev/null || true
    iptables -w -t nat -X ci-microvm-nat 2>/dev/null || true
  '';
  firewallService = !config.networking.firewall.enable;
in
{
  options.trev.ciMicrovm = {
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

    labels = mkOption {
      type = types.listOf types.str;
      default = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).forgejo;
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

    slots = mkOption {
      type = types.listOf (types.nullOr types.str);
      description = ''
        One cpuset list per worker, which runs one VM at a time on those CPUs, or null for a
        worker without cores of its own, whose {option}`launcher` picks them per VM.
      '';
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

    slicePrefix = mkOption {
      type = types.str;
      default = "ci-";
      description = "Prefix of the slot slices, followed by their number.";
    };

    slotMemory = mkOption {
      type = types.str;
      default = "8G";
      description = "Memory cap of each slot, which its VM's memory and QEMU have to fit in.";
    };

    vcpus = mkOption {
      type = types.ints.positive;
      default = 4;
      description = "Virtual CPUs of each VM; the CPUs in its slot.";
    };

    memoryMiB = mkOption {
      type = types.ints.positive;
      default = 7 * 1024;
      description = "Memory of each VM, leaving room for QEMU in the slot's cap.";
    };

    dataDiskGiB = mkOption {
      type = types.ints.positive;
      default = 48;
      description = ''
        Size of each slot's sparse data disk, which holds each job's container (and with it
        the job's /nix store), and keeps podman's images and the actions caches between
        jobs. Raising it grows the slots' existing disks; lowering it doesn't shrink them.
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

    startTimeout = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds a VM gets to take its job, after which it's shut down, such as when its guest can't read its disks.";
    };

    idleCores = {
      enable = mkEnableOption "only starting jobs while the host leaves a slot's cores idle";

      maxBusy = mkOption {
        type = types.ints.between 0 100;
        default = 25;
        description = "Percent of the slot's cores the host may use for a worker to start a job.";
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
      description = "Command that succeeds while no worker runs a VM, for updates to wait for.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.idleCores.enable -> !lib.elem null cfg.slots;
        message = "trev.ciMicrovm.idleCores needs every slot to have cores of its own";
      }
      {
        assertion = cfg.minFreeGiB < cfg.dataDiskGiB;
        message = "trev.ciMicrovm.minFreeGiB needs to be less than dataDiskGiB";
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
          { slot, cpus }:
          lib.nameValuePair (slice slot) {
            sliceConfig = {
              MemoryMax = cfg.slotMemory;
              MemorySwapMax = 0;
            }
            // lib.optionalAttrs (cpus != null) { AllowedCPUs = cpus; };
          }
        ) slots
      );

      # the workers claim jobs here, so two of them don't start a VM for the same one
      tmpfiles.rules = [ "d ${claims} 0700 root root 1d" ];

      services =
        lib.listToAttrs (
          map (
            { slot, cpus }:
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
              serviceConfig = {
                Slice = "${slice slot}.slice";
                ExecStart = lib.getExe (worker {
                  inherit slot cpus;
                });
                StateDirectory = "${cfg.stateDirectory}/${toString slot}";
                StateDirectoryMode = "0700";
                Restart = "always";
                RestartSec = 10;
                # Only the worker gets SIGTERM, and shuts its VM down so the guest's runner can
                # cancel its job; systemd kills what's left once TimeoutStopSec is up
                KillMode = "mixed";
                TimeoutStopSec = 150;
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
  };
}
