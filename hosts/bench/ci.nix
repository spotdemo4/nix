# Runs Forgejo CI jobs on the benchmark cores while no benchmark needs them, each in a
# microVM (modules/nixos/ci-microvm).
#
# - Each worker starts its VM through `bench-run --ci`, which reserves free benchmark cores
#   for the VM's lifetime and pins it to them. Cores are released between jobs, so a
#   benchmark never waits on an idle runner.
# - bench-run keeps CI and benchmarks apart: once a benchmark is waiting, workers start no
#   new jobs, and the benchmark starts when the running jobs finish.
# - The runners take the same labels as the build host's, so the bench host picks up
#   whatever the build host hasn't taken yet.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  workers = 3;
  coresPerJob = 2;

  # Workers take no new job while a benchmark is waiting or running; bench-run would refuse
  # to start its VM anyway
  benchmarkWaiting = pkgs.writeShellApplication {
    name = "bench-ci-benchmark-waiting";
    runtimeInputs = [ config.bench.run ];
    text = "! bench-run --idle";
  };
in
{
  assertions = [
    {
      assertion = workers * coresPerJob <= lib.length config.bench.cores;
      message = "bench CI workers need more cores than the host reserves for benchmarks";
    }
  ];

  age.secrets = {
    forgejo-runner.file = self + /secrets/forgejo-runner.age;
    forgejo-runner-api.file = self + /secrets/forgejo-runner-api.age;
    ci-host-cache.file = self + /secrets/ci-host-cache.age;
  };

  trev.ciMicrovm = {
    enable = true;
    registrationTokenFile = config.age.secrets.forgejo-runner.path;
    apiTokenFile = config.age.secrets.forgejo-runner-api.path;
    # No cores of their own: everything systemd starts stays on the housekeeping core
    # (partition.nix), and bench-run moves each VM onto the cores it reserves
    slots = lib.genList (_: null) workers;
    launcher = "${lib.getExe config.bench.run} --ci --cores ${toString coresPerJob} --";
    vcpus = coresPerJob * 2;
    # whoever may log into the host may look into its VMs
    authorizedKeys = config.users.users.trev.openssh.authorizedKeys.keys;
    # The VMs' 3 x 8 GB leave the rest of the host's 28 GB to everything else
    waitWhile = lib.getExe benchmarkWaiting;
    # Sparse, and each keeps at most dataDiskGiB - minFreeGiB between jobs (3 x 16 GiB). Jobs
    # can fill all three at once, and the workers only start one while the host has room for
    # every running VM's disk at its full size and hostMinFreeGiB on top: 3 x 80 + 16 GiB of
    # the host's ~259 GiB free
    dataDiskGiB = 80;
    minFreeGiB = 64;
    # Harmonia runs on the housekeeping core like everything else systemd starts here, so it
    # doesn't disturb benchmarks
    hostCache = {
      enable = true;
      signKeyFile = config.age.secrets.ci-host-cache.path;
      publicKey = "ci-host-cache:0FXX5n6huov9QQGPgeGXLBsNiKyEFSsrQIB0UqiyojY=";
    };
  };
}
