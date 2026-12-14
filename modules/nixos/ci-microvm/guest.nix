# NixOS guest that runs one Forgejo CI job, started by a worker from ./default.nix, which
# also sets how the VM looks from outside: its CPUs, memory, disks and network device.
#
# Every job gets a fresh VM: it boots from a read-only store image onto a tmpfs root, so
# nothing a job does outlives it except what it leaves on its slot's data disk, which keeps
# podman's images and the actions caches between jobs. The VM has a kernel of its own, so
# its build users are its own too, and the host's nix-daemon can't kill its builds.
#
# The worker runs the VM from the slot's state directory, where its disks live:
# - data.img: mounted at /var/lib/ci. The guest grows its filesystem to fill the image, which
#   the worker grows when the slot's data disk size goes up.
# - input.img, read-only: a tar archive with the runner's one-job registration
#   (runner.json), the handle of the job to take, and the VM's address and gateway.
# - status.img: the guest writes `started` there once its runner may have used its
#   registration, then `exit N` with the exit status of `forgejo-runner one-job`.
#
# The worker's options also set minFreeGiB, the free space on the data disk that each job
# starts with, and hostCache: whether the host serves its Nix store at its end of the VM's
# link, which the jobs' nix then fetches from before any other cache.
{
  lib,
  pkgs,
  config,
  self,
  utils,
  minFreeGiB,
  hostCache,
  ...
}:
let
  labels = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).forgejo;
  data = "/var/lib/ci";
  input = "/run/ci";
  socket = "/run/podman/podman.sock";

  # systemd's names for the input and status disks' /dev/disk/by-id links
  inputDevice = "dev-disk-by\\x2did-virtio\\x2dci\\x2dinput.device";
  statusDevice = "dev-disk-by\\x2did-virtio\\x2dci\\x2dstatus.device";

  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    # one job per VM, so info level only logs that job, to the host's journal
    log.level = "info";
    runner = {
      file = "${input}/runner.json";
      capacity = 1;
      inherit labels;
    };
    cache = {
      enabled = true;
      dir = "${data}/cache";
    };
    container = {
      network = "host";
      privileged = true;
      docker_host = "unix://${socket}";
    };
  };

  job = pkgs.writeShellApplication {
    name = "ci-job";
    runtimeInputs = [
      config.virtualisation.podman.package
    ]
    ++ (with pkgs; [
      coreutils
      forgejo-runner
      jq
    ]);
    runtimeEnv = {
      CONFIG = runnerConfig;
      INPUT = input;
      DATA = data;
      STATUS_DISK = "/dev/disk/by-id/virtio-ci-status";
      MIN_FREE_GIB = minFreeGiB;
      # the host's binary cache, which is on its end of the VM's link
      HOST_CACHE_PORT = if hostCache.enable then toString hostCache.port else "";
      HOST_CACHE_KEY = if hostCache.enable then hostCache.publicKey else "";
    };
    text = builtins.readFile ./job.sh;
  };
in
{
  microvm.hypervisor = "qemu";

  fileSystems.${data} = {
    device = "/dev/disk/by-label/ci-data";
    fsType = "ext4";
    autoResize = true;
    options = [
      "discard"
      "noatime"
    ];
  };

  # jobs that run VMs (NixOS tests) get nested virtualization
  boot.kernelModules = [ "kvm-amd" ];
  boot.kernelParams = [
    "quiet"
    "systemd.show_status=error"
    # the console goes to the host's journal, so no terminal escape sequences on it
    "systemd.tty.term.console=dumb"
  ];

  # Compressed swap in the VM's own memory, so a job whose builds peak briefly over the VM's
  # memory slows down instead of being killed: a check that builds three Rust crates at once
  # peaked at about 8.5 GiB in a 7 GiB VM. It needs no disk, so swapping can't eat into the
  # IO the hosts cap their slots at, and the VM's memory, and with it QEMU's slot cap, stays
  # the same. memoryPercent is the swap's uncompressed size: compiler memory compresses about
  # 3:1, so filling it takes about a third of that.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
  };
  boot.kernel.sysctl = {
    # swap to zram before dropping the page cache, which would have to be read back from
    # the data disk under the host's IO caps
    "vm.swappiness" = 180;
    # zram has no seek cost, so reading ahead of the page that faulted only wastes time
    "vm.page-cluster" = 0;
  };

  networking = {
    hostName = "ci";
    useDHCP = false;
    usePredictableInterfaceNames = false;
    # nothing listens here but the runner's cache server, which only its jobs use
    firewall.enable = false;
    nameservers = [
      "1.1.1.1"
      "9.9.9.9"
    ];
  };

  virtualisation = {
    podman.enable = true;
    containers = {
      # resolve short image names like gitea/runner-images without asking which registry
      registries.settings.unqualified-search-registries = [ "docker.io" ];
      # images on the data disk, so each job doesn't pull them again
      storage.rootful.settings.storage = {
        driver = "overlay";
        graphroot = "${data}/containers";
        runroot = "/run/containers/storage";
      };
    };
  };

  systemd.services = {
    podman.unitConfig.RequiresMountsFor = [ data ];

    ci-input = {
      description = "Unpack the job the host passed in";
      requires = [ inputDevice ];
      after = [ inputDevice ];
      path = with pkgs; [
        coreutils
        gnutar
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        mkdir -p -m 0700 ${input}
        tar -xf /dev/disk/by-id/virtio-ci-input -C ${input}
      '';
    };

    ci-network = {
      description = "Configure the address the host passed in";
      requires = [
        "ci-input.service"
        "sys-subsystem-net-devices-eth0.device"
      ];
      after = [
        "ci-input.service"
        "sys-subsystem-net-devices-eth0.device"
      ];
      path = [ pkgs.iproute2 ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ip address add "$(<${input}/address)" dev eth0
        ip link set eth0 up
        ip route add default via "$(<${input}/gateway)"
      '';
    };

    ci-job = {
      description = "Run the Forgejo job the host passed in";
      wantedBy = [ "multi-user.target" ];
      requires = [
        "ci-input.service"
        "ci-network.service"
        "podman.socket"
        statusDevice
      ];
      after = [
        "ci-input.service"
        "ci-network.service"
        "podman.socket"
        statusDevice
        # so the job sees the data disk's full size
        "systemd-growfs@${utils.escapeSystemdPath data}.service"
      ];
      unitConfig = {
        RequiresMountsFor = [ data ];
        # the VM is done once its job is, whether or not the runner could run it
        SuccessAction = "poweroff";
        FailureAction = "poweroff";
      };
      # the runner caches the actions it clones in ~/.cache/act
      environment.HOME = "${data}/home";
      serviceConfig = {
        ExecStart = lib.getExe job;
        # the host's journal gets the VM's console
        StandardOutput = "journal+console";
        StandardError = "journal+console";
        # leave the runner time to cancel its job when the host shuts the VM down
        TimeoutStopSec = 90;
      };
    };

    # the console is the worker's output, with no one to log in on it
    "serial-getty@ttyS0".enable = false;
    "autovt@".enable = false;
  };

  services.timesyncd.enable = false;
  nix.enable = false;
  documentation.enable = false;

  system.stateVersion = "26.05";
}
