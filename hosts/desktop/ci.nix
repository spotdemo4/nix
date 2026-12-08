# Runs Forgejo CI jobs on the desktop's second CCD while it isn't needed.
#
# - Job containers run on CCD1 (CPUs 8-15 and their SMT siblings), so games keep CCD0's
#   L3 cache to themselves. They get high CPU priority there, so the desktop can't starve a
#   running job: whatever else wants CCD1 mostly gets pushed onto CCD0.
# - Each worker runs at most one job at a time with `forgejo-runner one-job`, on 2 cores of
#   its own like the build host's runners, so concurrent jobs can't starve each other's tests.
# - Each slot also has a memory cap of its own, so a job that runs out of memory is killed
#   alone instead of throttling the other slots' jobs to a standstill.
# - Workers remove any containers left in their slot while no runner is running there, since
#   a runner that crashes mid-job leaves its containers running.
# - Workers only start a job while the desktop leaves their cores idle, and not once hypridle
#   has marked the user idle (it suspends 25 minutes later), so jobs have time to finish.
# - The runner registers with the same scopes and labels as the build host, so the desktop
#   picks up whatever the build host hasn't taken yet.
# - Stopping a worker (including on a deploy that changes it) cancels its running job.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  # one slot per worker, on CCD1: 2 physical cores and their SMT siblings each
  slotCPUs = [
    "8-9,24-25"
    "10-11,26-27"
    "12-13,28-29"
    "14-15,30-31"
  ];
  workers = lib.length slotCPUs;
  # each slot's memory cap, like the build host's runners, which also run 4 evaluation
  # workers per job
  slotMemoryGiB = 8;
  # seconds a worker waits after finding no job in any scope, or while its cores are busy
  pollInterval = 10;
  # a worker only asks for a job when the desktop used at most this percent of its cores
  # over the sample
  maxBusy = 25;
  sampleSeconds = 5;

  # Workers run as root: hypridle's idle file is in the user's private runtime directory,
  # and the rootful podman socket the jobs need is root access anyway.
  # The hypridle home-manager module keeps this file in its runtime directory while idle.
  idleUser = "trev";
  idleFile = "idle";
  stateDir = "/var/lib/desktop-ci";
  url = "https://trev.zip/";
  socket = "/run/podman/podman.sock";
  labels = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).forgejo;
  slice = slot: "ci-${toString slot}.slice";

  # scope -> registration token secret, matching the build host's runner
  connections = {
    global = "forgejo-runner";
  };

  slotConfig =
    slot: conn:
    (pkgs.formats.json { }).generate "desktop-ci-${toString slot}-${conn}.json" {
      # job output goes to Forgejo, and idle polling would flood the journal at info
      log.level = "warn";
      runner = {
        file = "${stateDir}/${conn}/.runner";
        capacity = 1;
        inherit labels;
        # Python counts every CPU of the desktop, not the 4 threads of the slot, so
        # nix-fast-build would start 32 evaluation workers per job
        envs.PYTHON_CPU_COUNT = "4";
      };
      # each worker gets its own cache, since the cache server keeps its database locked
      # while the job runs
      cache = {
        enabled = true;
        dir = "${stateDir}/cache/${toString slot}";
      };
      container = {
        network = "host";
        privileged = true;
        docker_host = "unix://${socket}";
        options = "--cgroup-parent=${slice slot}";
      };
    };

  register = pkgs.writeShellApplication {
    name = "desktop-ci-register";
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
      NAME = config.networking.hostName;
      VERSION = "v${pkgs.forgejo-runner.version}";
      LABELS = lib.concatStringsSep " " labels;
      CONNECTIONS = lib.concatStringsSep " " (
        lib.mapAttrsToList (conn: secret: "${conn}=${config.age.secrets.${secret}.path}") connections
      );
    };
    text = builtins.readFile (self + /lib/forgejo-runner/register.sh);
  };

  worker =
    slot: cpus:
    pkgs.writeShellApplication {
      name = "desktop-ci-worker-${toString slot}";
      runtimeInputs = [
        config.virtualisation.podman.package
      ]
      ++ (with pkgs; [
        coreutils
        forgejo-runner
        gnugrep
        procps
      ]);
      runtimeEnv = {
        CONFIGS = lib.concatStringsSep " " (map (slotConfig slot) (lib.attrNames connections));
        CONTAINER_HOST = "unix://${socket}";
        SLICE_DIR = "/sys/fs/cgroup/ci.slice/${slice slot}";
        CPUS = cpus;
        MAX_BUSY = maxBusy;
        SAMPLE = sampleSeconds;
        IDLE_USER = idleUser;
        IDLE_FILE = idleFile;
        INTERVAL = pollInterval;
        WORKERS = workers;
      };
      text = builtins.readFile ./ci-worker.sh;
    };
in
{
  # CI gets its own rootful podman, so pruning it never touches the user's docker images
  virtualisation.podman = {
    enable = true;
    autoPrune = {
      enable = true;
      flags = [ "--all" ];
    };
  };
  # resolve short image names like gitea/runner-images without asking which registry
  virtualisation.containers.registries.settings.unqualified-search-registries = [ "docker.io" ];

  age.secrets = lib.mapAttrs' (
    _: secret: lib.nameValuePair secret { file = self + /secrets/${secret}.age; }
  ) connections;

  # CPU weight only counts against sibling cgroups, so ci.slice sits at the top level, next
  # to user.slice (the desktop session) and system.slice, which both have the default 100.
  # The ci-N slots nest under it.
  systemd.slices = {
    # 10x the default CPU weight, and a memory cap so jobs can't push the desktop into OOM.
    # There's no MemoryHigh here: throttling is shared by every slot under it, so one job
    # stuck over it stalled all of them. The slots' own caps add up to this one.
    ci.sliceConfig = {
      CPUWeight = 1000;
      MemoryMax = "${toString (workers * slotMemoryGiB)}G";
    };
  }
  // lib.listToAttrs (
    lib.imap1 (
      slot: cpus:
      lib.nameValuePair "ci-${toString slot}" {
        sliceConfig = {
          AllowedCPUs = cpus;
          MemoryMax = "${toString slotMemoryGiB}G";
        };
      }
    ) slotCPUs
  );

  systemd.services = {
    desktop-ci-register = {
      description = "Register the desktop's Forgejo runners";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "desktop-ci";
        StateDirectoryMode = "0700";
        ExecStart = lib.getExe register;
        Restart = "on-failure";
        RestartSec = 30;
      };
    };
  }
  // lib.listToAttrs (
    map (
      slot:
      lib.nameValuePair "desktop-ci-${toString slot}" {
        description = "Desktop CI worker ${toString slot}";
        wantedBy = [ "multi-user.target" ];
        requires = [
          "desktop-ci-register.service"
          "podman.socket"
        ];
        after = [
          "desktop-ci-register.service"
          "podman.socket"
        ];
        environment = {
          SLOT = toString slot;
          # the runner caches actions in ~/.cache/act; one home per worker keeps them from
          # cloning into the same place
          HOME = "${stateDir}/home-${toString slot}";
        };
        serviceConfig = {
          Slice = slice slot;
          WorkingDirectory = "${stateDir}/home-${toString slot}";
          StateDirectory = [
            "desktop-ci"
            "desktop-ci/home-${toString slot}"
          ];
          StateDirectoryMode = "0700";
          ExecStart = lib.getExe (worker slot (lib.elemAt slotCPUs (slot - 1)));
          Restart = "always";
          RestartSec = 10;
          # leave the runner time to cancel its job and remove the containers
          TimeoutStopSec = 120;
          # The runner shares the slot's memory cap with its job's containers (whose
          # processes come from podman, not this unit); when the job goes over it, the
          # kernel should kill the job, so the runner can report the failure and clean up
          OOMScoreAdjust = -1000;
        };
      }
    ) (lib.range 1 workers)
  );
}
