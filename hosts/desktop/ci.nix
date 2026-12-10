# Runs Forgejo CI jobs on the desktop's second CCD while it isn't needed, each in a microVM
# (modules/nixos/ci-microvm).
#
# - The VMs run on CCD1 (CPUs 8-15 and their SMT siblings), so games keep CCD0's L3 cache to
#   themselves. They get high CPU priority there, so the desktop can't starve a running job:
#   whatever else wants CCD1 mostly gets pushed onto CCD0.
# - Each worker runs one VM at a time, on 2 cores of its own like the build host's.
# - Workers only start a job while the desktop leaves their cores idle, and not once hypridle
#   has marked the user idle (it suspends 25 minutes later), so jobs have time to finish.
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

  # Workers run as root, so they can read hypridle's idle file in the user's private
  # runtime directory, which the hypridle home-manager module keeps there while idle.
  # hypridle suspends 25 minutes after it marks the user idle; without it nothing suspends.
  suspendComing = pkgs.writeShellApplication {
    name = "desktop-ci-suspend-coming";
    runtimeInputs = with pkgs; [
      coreutils
      procps
    ];
    text = ''
      pgrep -x -u trev hypridle >/dev/null && test -e "/run/user/$(id -u trev)/idle"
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
    idleCores.enable = true;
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
  # stuck over it stalled all of them. The slots' own caps add up to this one.
  systemd.slices.ci.sliceConfig = {
    CPUWeight = 1000;
    MemoryMax = "${toString (lib.length slotCPUs * slotMemoryGiB)}G";
  };
}
