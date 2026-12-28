# Runs Forgejo CI jobs on the desktop's second CCD while it isn't needed, each in a microVM
# (modules/nixos/ci-microvm).
#
# - The VMs run on CCD1 (CPUs 8-15 and their SMT siblings), so games keep CCD0's L3 cache to
#   themselves. They get high CPU priority there, so the desktop can't starve a running job:
#   whatever else wants CCD1 mostly gets pushed onto CCD0.
# - Each full worker runs one VM at a time, on 2 cores of its own like the build host's.
# - Slim workers run ubuntu-slim jobs in small VMs (1 vCPU, ~2 GB) that can use any of CCD1,
#   like the build host's, at a low CPU weight so the full slots' jobs come first.
# - Workers only start a job while the desktop leaves CCD1 mostly idle, not counting the
#   VMs' own use, and not once hypridle has started counting down to suspend (25 minutes)
#   with no idle or sleep inhibitor held, so jobs have time to finish.
# - The runners take the same labels as the build host's, so the desktop picks up whatever
#   the build host hasn't taken yet.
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
  slotMemoryGiB = 8;

  # CCD1, which the slim slots share, and which the workers' idle check samples
  ccd1 = "8-15,24-31";
  slimWorkers = 4;
  slimSlotMemoryMiB = 2560;

  # Workers run as root, so they can read hypridle's suspend-pending file in the user's
  # private runtime directory, which the hypridle home-manager module keeps there while it
  # counts down to suspend: it suspends 25 minutes after making the file. Without hypridle
  # nothing suspends. A blocking idle or sleep inhibitor, such as a working agent's, holds
  # off the suspend, so jobs keep coming while one is held. hypridle keeps the file when an
  # inhibitor is taken after it, so the inhibitors are checked here too. When logind can't
  # be asked, a suspend counts as coming, since it would cut a job off.
  suspendComing = pkgs.writeShellApplication {
    name = "desktop-ci-suspend-coming";
    runtimeInputs = with pkgs; [
      coreutils
      jq
      procps
      config.systemd.package
    ];
    text = ''
      pgrep -x -u trev hypridle >/dev/null || exit 1
      test -e "/run/user/$(id -u trev)/suspend-pending" || exit 1
      # logind lists each inhibitor as [what, who, why, mode, uid, pid]
      inhibitors=$(busctl call --json=short org.freedesktop.login1 /org/freedesktop/login1 \
        org.freedesktop.login1.Manager ListInhibitors) || exit 0
      held=0
      jq -e 'any(.data[0][]; .[3] == "block" and (.[0] | split(":") | any(. == "idle" or . == "sleep")))' \
        <<<"$inhibitors" >/dev/null || held=$?
      # jq -e exits 1 when none is held, 0 when one is, and higher when it fails
      ((held != 0))
    '';
  };
in
{
  age.secrets = {
    forgejo-runner.file = self + /secrets/forgejo-runner.age;
    forgejo-runner-api.file = self + /secrets/forgejo-runner-api.age;
    ci-host-cache.file = self + /secrets/ci-host-cache.age;
  };

  trev.ciMicrovm = {
    enable = true;
    registrationTokenFile = config.age.secrets.forgejo-runner.path;
    apiTokenFile = config.age.secrets.forgejo-runner-api.path;
    slots = slotCPUs;
    slotMemory = "${toString slotMemoryGiB}G";
    # ci-N.slice nests under ci.slice below
    slicePrefix = "ci-";
    # where the slots' data disks already are
    stateDirectory = "desktop-ci";
    # Checks with big closures barely fit in the default 48 GiB: TrevRPC's needs about 40
    # before compression, which not everything takes to equally well. The disks are sparse,
    # and the workers only start a job while the desktop has room for every running VM's disk
    # at its full size and hostMinFreeGiB on top: at most 4 x 64 GiB, the slim slots'
    # 4 x 12 GiB and 16 GiB. The images and caches kept between jobs get the rest of each full
    # slot's disk: ~12 GiB, compressed.
    dataDiskGiB = 64;
    minFreeGiB = 52;
    # whoever may log into the host may look into its VMs
    authorizedKeys = config.users.users.trev.openssh.authorizedKeys.keys;
    slim = {
      slots = lib.genList (_: ccd1) slimWorkers;
      slotMemory = "${toString slimSlotMemoryMiB}M";
    };
    # The slim VMs share the full slots' cores, so each worker checking only its own cores
    # would take the other workers' VMs for the desktop's use
    idleCores = {
      enable = true;
      cpus = ccd1;
    };
    waitWhile = lib.getExe suspendComing;
    hostCache = {
      enable = true;
      signKeyFile = config.age.secrets.ci-host-cache.path;
      publicKey = "ci-host-cache:0FXX5n6huov9QQGPgeGXLBsNiKyEFSsrQIB0UqiyojY=";
    };
  };

  # CPU weight only counts against sibling cgroups, so ci.slice sits at the top level, next
  # to user.slice (the desktop session) and system.slice, which both have the default 100.
  # 10x the default CPU weight, and a memory cap so jobs can't push the desktop into OOM.
  # There's no MemoryHigh here: throttling is shared by every slot under it, so one job
  # stuck over it stalled all of them. The slots' own caps add up to this one: 4 x 8 GB and
  # 4 x 2.5 GB of the desktop's 78 GiB.
  systemd.slices.ci.sliceConfig = {
    CPUWeight = 1000;
    MemoryMax = "${
      toString (lib.length slotCPUs * slotMemoryGiB * 1024 + slimWorkers * slimSlotMemoryMiB)
    }M";
  };
}
