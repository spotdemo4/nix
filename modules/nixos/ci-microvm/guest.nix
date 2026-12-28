# NixOS guest that runs one Forgejo CI job, started by a worker from ./default.nix (QEMU on
# NixOS hosts) or modules/darwin/ci-vz (Virtualization.framework on macOS hosts), which also
# set how the VM looks from outside: its hypervisor, CPUs, memory, disks and network device.
#
# Every job gets a fresh VM: it boots from a read-only store image onto a tmpfs root, so
# nothing a job does outlives it except what it leaves on its slot's data disk, which keeps
# podman's images and the actions caches between jobs. The VM has a kernel of its own, so
# its build users are its own too, and the host's nix-daemon can't kill its builds.
#
# The worker runs the VM from the slot's state directory, where its disks live:
# - data.img: a btrfs filesystem, mounted at /var/lib/ci. The guest grows it to fill the
#   image, which the worker grows when the slot's data disk size goes up.
# - input.img, read-only: a tar archive with the runner's one-job registration
#   (runner.json), the handle of the job to take, and with a static network, the VM's
#   address and gateway.
# - status.img: the guest writes `started` there once its runner may have used its
#   registration, then `exit N` with the exit status of `forgejo-runner one-job`. The worker
#   reads it while the VM runs too, and shuts down a VM that hasn't started its runner in
#   time.
#
# The worker passes the rest as specialArgs:
# - minFreeGiB: the free space on the data disk that each job starts with.
# - hostCache: whether the host serves its Nix store at its end of the VM's link, which the
#   jobs' nix then fetches from before any other cache.
# - labels: the runner labels, in the registration form.
# - disks: the devices of the data, input and status disks.
# - staticNetwork: whether the VM takes the address and gateway in its input, or DHCP.
# - runnerEnvs: variables the runner sets in every job.
# - ssh: the keys that may log in as root (none turns SSH off), and the ListenStream of the
#   SSH server, such as a TCP port or vsock::22.
{
  lib,
  pkgs,
  config,
  utils,
  minFreeGiB,
  hostCache,
  labels,
  disks,
  staticNetwork,
  runnerEnvs,
  ssh,
  ...
}:
let
  data = "/var/lib/ci";
  input = "/run/ci";
  socket = "/run/podman/podman.sock";

  # systemd's names for the input and status disks' devices
  inputDevice = "${utils.escapeSystemdPath disks.input}.device";
  statusDevice = "${utils.escapeSystemdPath disks.status}.device";
  # what the job waits for before it starts
  networkUnit = if staticNetwork then "ci-network.service" else "network-online.target";

  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    # one job per VM, so info level only logs that job, to the host's journal
    log.level = "info";
    runner = {
      file = "${input}/runner.json";
      capacity = 1;
      inherit labels;
    }
    // lib.optionalAttrs (runnerEnvs != { }) { envs = runnerEnvs; };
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
      btrfs-progs
      coreutils
      forgejo-runner
      jq
    ]);
    runtimeEnv = {
      CONFIG = runnerConfig;
      INPUT = input;
      DATA = data;
      STATUS_DISK = disks.status;
      MIN_FREE_GIB = minFreeGiB;
      # the host's binary cache, which is on its end of the VM's link
      HOST_CACHE_PORT = if hostCache.enable then toString hostCache.port else "";
      HOST_CACHE_KEY = if hostCache.enable then hostCache.publicKey else "";
    };
    text = builtins.readFile ./job.sh;
  };
in
{
  fileSystems.${data} = {
    device = disks.data;
    fsType = "btrfs";
    autoResize = true;
    options = [
      # The jobs' /nix stores and builds, which fill the disk, compress to about 40%. Without
      # -force it's 50%: btrfs's guess at what's worth compressing leaves a third of it raw.
      "compress-force=zstd:1"
      # Gives freed space back to the host's sparse image right away. btrfs's default, async,
      # is throttled, so most of it would still be waiting when the VM powers off.
      "discard=sync"
      "noatime"
    ];
  };

  boot.kernelParams = [
    "quiet"
    "systemd.show_status=error"
    # the console goes to the host's journal, so no terminal escape sequences on it
    "systemd.tty.term.console=dumb"
    # systemd-ssh-generator would serve SSH on vsock::22 too, with keys of its own; the SSH
    # server below listens where ssh.listen says
    "systemd.ssh_auto=no"
  ];

  # For a look at a job that seems stuck, from the host. sshd only starts per connection,
  # so it costs the job nothing otherwise. It stays off TCP port 22, which a job may want:
  # the jobs' containers share the VM's network. The host keys are new each boot, like
  # everything else on the tmpfs root.
  services.openssh = lib.mkIf (ssh.authorizedKeys != [ ]) {
    enable = true;
    startWhenNeeded = true;
    hostKeys = [
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
    ];
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };
  users.users.root.openssh.authorizedKeys.keys = ssh.authorizedKeys;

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
    useNetworkd = lib.mkIf (!staticNetwork) true;
    # the hosts that hand out addresses block IPv6
    enableIPv6 = lib.mkIf (!staticNetwork) false;
    usePredictableInterfaceNames = false;
    # nothing listens here but the runner's cache server, which only its jobs use, and the
    # SSH server, which only the host can reach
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

  systemd = {
    # The address from the host's DHCP server, but not its DNS server, which is the host
    network.networks."10-eth0" = lib.mkIf (!staticNetwork) {
      matchConfig.Name = "eth0";
      networkConfig.DHCP = "ipv4";
      dhcpV4Config.UseDNS = false;
    };

    # the SSH server above
    sockets.sshd = lib.mkIf (ssh.authorizedKeys != [ ]) {
      socketConfig.ListenStream = lib.mkForce [ ssh.listen ];
    };

    services = {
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
          tar -xf ${disks.input} -C ${input}
        '';
      };

      ci-network = lib.mkIf staticNetwork {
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
        ]
        ++ lib.optional staticNetwork networkUnit
        ++ [
          "podman.socket"
          statusDevice
        ];
        wants = lib.optional (!staticNetwork) networkUnit;
        after = [
          "ci-input.service"
          networkUnit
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
  };

  services.timesyncd.enable = false;
  nix.enable = false;
  documentation.enable = false;

  system.stateVersion = "26.05";
}
