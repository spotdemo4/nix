# NixOS guest that runs one Forgejo CI job on the desktop, started by a worker in ./ci.nix.
#
# Every job gets a fresh VM: it boots from a read-only store image onto a tmpfs root, so
# nothing a job does outlives it except what it leaves on its slot's data disk, which keeps
# podman's images and the actions caches between jobs. The VM has a kernel of its own, so
# its build users are its own too, and the desktop's nix-daemon can't kill its builds.
#
# The worker runs the VM from the slot's state directory, where the volumes below live:
# - input.img, read-only: a tar archive with the runner's one-job registration
#   (runner.json), the handle of the job to take, and the VM's address and gateway.
# - status.img: the guest writes `started` there once its runner may have used its
#   registration, then `exit N` with the exit status of `forgejo-runner one-job`.
{
  lib,
  pkgs,
  config,
  self,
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
    # one job per VM, so info level only logs that job, to the desktop's journal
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

  # The worker sets TAP to its slot's tap device, which it creates before starting the VM
  networkArgs = pkgs.writeShellScript "desktop-ci-network-args" ''
    echo "-netdev tap,id=net0,ifname=$TAP,script=no,downscript=no,vhost=on -device virtio-net-device,netdev=net0,mac=02:00:00:00:00:01"
  '';

  job = pkgs.writeShellApplication {
    name = "ci-job";
    runtimeInputs = [
      config.virtualisation.podman.package
    ]
    ++ (with pkgs; [
      coreutils
      forgejo-runner
    ]);
    runtimeEnv = {
      CONFIG = runnerConfig;
      INPUT = input;
      DATA = data;
      STATUS_DISK = "/dev/disk/by-id/virtio-ci-status";
    };
    text = builtins.readFile ./ci-job.sh;
  };
in
{
  microvm = {
    hypervisor = "qemu";
    # the slot's 2 cores and their SMT siblings
    vcpu = 4;
    # within the slot's 8 GB cap, leaving room for QEMU itself
    mem = 7 * 1024;
    # QEMU drops root once it has opened the tap device, KVM and the disks
    user = "desktop-ci";
    extraArgsScript = "${networkArgs}";
    volumes = [
      {
        image = "data.img";
        label = "ci-data";
        # mounted below, with discard so freed space goes back to the sparse image
        mountPoint = null;
        size = 48 * 1024;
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

  fileSystems.${data} = {
    device = "/dev/disk/by-label/ci-data";
    fsType = "ext4";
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
    # the console goes to the desktop's journal, so no terminal escape sequences on it
    "systemd.tty.term.console=dumb"
  ];

  networking = {
    hostName = "desktop-ci";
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
      description = "Unpack the job the desktop passed in";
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
      description = "Configure the address the desktop passed in";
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
      description = "Run the Forgejo job the desktop passed in";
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
        # the desktop's journal gets the VM's console
        StandardOutput = "journal+console";
        StandardError = "journal+console";
        # leave the runner time to cancel its job when the desktop shuts the VM down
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
