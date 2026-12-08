{
  config,
  lib,
  self,
  ...
}:
let
  inherit (lib)
    imap1
    listToAttrs
    nameValuePair
    recursiveUpdate
    ;
  labels = import (self + /lib/forgejo-runner/labels.nix) { inherit lib; };

  # Each Forgejo runner takes one job at a time on 2 physical cores (4 threads) of its own,
  # so concurrent jobs can't starve each other's tests.
  # These are host CPU IDs: proxmox pins this LXC to cores 4-11 and their SMT siblings
  # (lxc.cgroup2.cpuset.cpus: 4-11,16-23 in /etc/pve/lxc/108.conf); keep the two in sync.
  forgejoCPUs = [
    "4-5,16-17"
    "6-7,18-19"
    "8-9,20-21"
    "10-11,22-23"
  ];
  # Each Forgejo runner's share of the LXC's 48 GB, leaving the rest to nix-daemon and the
  # shared runners. A job that goes over it is killed alone instead of the LXC running out
  # of memory, and without swap, which would thrash under the IO caps in configuration.nix.
  forgejoMemory = "8G";

  # job containers run in slice, which sets the CPUs they get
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
    (self + /modules/container/forgejo-runner)
    (self + /modules/container/gitea-runner)
    (self + /modules/container/portainer-agent)
  ];

  trev.containers = {
    forgejo-runner = {
      enable = true;
      cacheServer.enable = true;
      # Registered instance-wide, so they take jobs from every user and organization
      instances = listToAttrs (
        imap1 (
          n: _:
          nameValuePair "global-${toString n}" (
            recursiveUpdate (runner "system-runner-forgejo-${toString n}.slice") {
              name = "builder-${toString n}";
              url = "https://trev.zip/";
              tokenFile = config.age.secrets."forgejo-runner".path;
              capacity = 1;
              labels = labels.forgejo;
              # Python counts every CPU the LXC sees, not the 4 threads of the job's slice,
              # so nix-fast-build would start 24 evaluation workers per job
              settings.runner.envs.PYTHON_CPU_COUNT = "4";
            }
          )
        ) forgejoCPUs
      );
    };

    gitea-runner = {
      enable = true;
      instances.quanta = runner "system-runner-shared.slice" // {
        url = "https://git.quantadev.cc/";
        tokenFile = config.age.secrets."quanta-runner".path;
      };
    };

    portainer-agent.enable = true;
  };

  # The "system-" prefix nests the slices under system.slice, so its IO caps still apply
  systemd.slices = listToAttrs (
    imap1 (
      n: cpus:
      nameValuePair "system-runner-forgejo-${toString n}" {
        sliceConfig = {
          AllowedCPUs = cpus;
          MemoryMax = forgejoMemory;
          MemorySwapMax = 0;
        };
      }
    ) forgejoCPUs
  );
}
