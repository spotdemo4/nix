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

  # the Gitea runner's job containers run in slice, which sets the CPUs they get
  runner = slice: {
    enable = true;
    name = "builder";
    labels = labels.gitea;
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
    # Sparse, and each keeps at most dataDiskGiB - minFreeGiB between jobs: 4 x 32 GiB of
    # the LXC's ~190 GB free
    dataDiskGiB = 64;
  };
}
