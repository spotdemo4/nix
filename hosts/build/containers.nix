{
  config,
  lib,
  self,
  ...
}:
let
  labels = import (self + /lib/forgejo-runner/labels.nix) { inherit lib; };

  # Each Forgejo job runs in a microVM (modules/nixos/ci-microvm), one at a time per slot of
  # 2 physical cores (4 threads), so concurrent jobs can't starve each other's tests.
  # These are host CPU IDs: proxmox pins this LXC to cores 4-11 and their SMT siblings
  # (lxc.cgroup2.cpuset.cpus: 4-11,16-23 in /etc/pve/lxc/108.conf); keep the two in sync.
  forgejoCPUs = [
    "4-5,16-17"
    "6-7,18-19"
    "8-9,20-21"
    "10-11,22-23"
  ];
  # Each Forgejo slot's share of the LXC's 48 GB, leaving the rest to nix-daemon and the
  # shared runners. A VM that goes over it is killed alone instead of the LXC running out
  # of memory, and without swap, which would thrash under the IO caps in configuration.nix.
  forgejoMemory = "8G";

  # ubuntu-slim jobs run in small VMs of their own (1 vCPU, ~2 GB), so small jobs don't wait
  # for the full slots. They have no cores of their own: they run on any of the LXC's, at a
  # low CPU weight, so the full slots' jobs come first. Their 4 x 2.5 GB caps come on top of
  # the full slots' 4 x 8 GB, which leaves the LXC's last 6 GB to nix-daemon and the shared
  # runners.
  slimWorkers = 4;

  # the Gitea runner's job containers run in slice, which sets the CPUs they get
  runner = slice: {
    enable = true;
    name = "builder";
    # ubuntu-slim is for the Forgejo microVMs, not these privileged host containers
    labels = lib.filter (label: !labels.isSlim label) labels.gitea;
    capacity = 2;
    networks = [ "host" ];
    settings.container = {
      network = "host";
      privileged = true;
      options = "--cgroup-parent=${slice}";
    };
  };
in
{
  imports = [
    (self + /modules/container/gitea-runner)
    (self + /modules/container/portainer-agent)
  ];

  trev.containers = {
    gitea-runner = {
      enable = true;
      instances.quanta = runner "system-runner-shared.slice" // {
        url = "https://git.quantadev.cc/";
        tokenFile = config.age.secrets."quanta-runner".path;
      };
    };

    portainer-agent.enable = true;
  };

  age.secrets.forgejo-runner-api.file = self + /secrets/forgejo-runner-api.age;

  trev.ciMicrovm = {
    # The VMs need /dev/kvm, /dev/net/tun and /dev/vhost-net, which proxmox passes into
    # this LXC (dev0, dev1 and dev3 in /etc/pve/lxc/108.conf)
    enable = true;
    # registered instance-wide, so they take jobs from every user and organization
    name = "builder";
    registrationTokenFile = config.age.secrets."forgejo-runner".path;
    apiTokenFile = config.age.secrets.forgejo-runner-api.path;
    slots = forgejoCPUs;
    slotMemory = forgejoMemory;
    # The "system-" prefix nests the slices under system.slice, so its IO caps still apply
    slicePrefix = "system-runner-forgejo-";
    # The slots' disks are on a volume of their own, so CI can't fill the LXC's root, which
    # /chromium and the other runners share: 340G on proxmox's nvme2 pool, mounted at
    # /var/lib/ci-microvm (mp0 in /etc/pve/lxc/108.conf). It has room for every slot's sparse
    # disk at its full size, 4 x 64 GiB and the slim slots' 4 x 12 GiB, which jobs can fill
    # all at once; keep the two in sync.
    dataDiskGiB = 64;
    # Checks with big closures fill most of the disk: TrevRPC's /nix alone passes 37 GiB
    # before compression. That leaves ~12 GiB, compressed, for the images and caches kept
    # between jobs.
    minFreeGiB = 52;
    # nothing else is on the volume, and it has ~11 GiB more than all the disks
    hostMinFreeGiB = 4;
    slim.slots = lib.genList (_: null) slimWorkers;
    # whoever may log into the host may look into its VMs
    authorizedKeys = config.users.users.trev.openssh.authorizedKeys.keys;
  };
}
