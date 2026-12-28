# Runs Forgejo CI jobs on the Mac mini, each in a fresh VM of its own, so that no job runs on
# the host, uses its Nix store, or sees what an earlier job left.
#
# - macOS jobs run in clones of a macOS image (modules/darwin/ci-macos): macOS 27's, which
#   `sudo ci-macos-image` builds, and has to rebuild after each macOS or Xcode update, or macOS
#   26's, which `sudo ci-macos-26-image` does. The first copies the host's newest Xcode, which
#   is installed by hand in /Applications (`xcodes install` does it from the command line).
# - The macOS images are on an external SSD, since the internal one hasn't the room for two.
# - arm64 Linux jobs run in podman containers, in NixOS VMs (modules/darwin/ci-vz).
# - Both register instance-wide with the same token as the build host.
# - The VMs split the mini's 12 cores and 16 GB between them, which leaves macOS a few GB; each
#   VM's memory goes back to macOS once its job is done.
{
  config,
  self,
  ...
}:
let
  # The user macOS logs in at boot, which runs the macOS VMs
  user = config.trev.ciMacos.user;
  home = "/Users/${user}";

in
{
  trev = {
    # The CI workers add checks that no job is running, since switching restarts a worker
    # when it changed, which cancels its job
    update.idle = {
      enable = true;
      minutes = 5;
    };

    ciMacos = {
      enable = true;
      volume = "/Volumes/ci-macos";
      images = {
        # The host's own macOS version: bump the label with each major upgrade
        ci-macos.labels = [
          "macos-27:host"
          "macos-latest:host"
        ];
        # For Nix checks, which don't need Xcode
        ci-macos-26 = {
          labels = [ "macos-26:host" ];
          base = "ghcr.io/cirruslabs/macos-tahoe-base@sha256:f747a1980f560701c3f91ea5559371df4d12d2ff78a4b0bf34ba2d48135bb51a";
          xcode = false;
        };
      };
      registrationTokenFile = config.age.secrets.forgejo-runner.path;
      apiTokenFile = config.age.secrets.forgejo-runner-api.path;
      # The host's own, but for the store's case sensitivity, which only matters here
      nixSettings = removeAttrs config.determinateNix.customSettings [
        "trusted-users"
        "use-case-hack"
      ];
      vcpus = 6;
      memoryMiB = 6 * 1024;
      # whoever may log into the host may look into its VMs
      authorizedKeys = config.users.users.trev.openssh.authorizedKeys.keys;
    };

    ciVz = {
      enable = true;
      registrationTokenFile = config.age.secrets.forgejo-runner.path;
      apiTokenFile = config.age.secrets.forgejo-runner-api.path;
      vcpus = 6;
      # The guest's compressed swap makes up for some of it
      memoryMiB = 6 * 1024;
      # Sparse, and keeps at most dataDiskGiB - minFreeGiB between jobs
      dataDiskGiB = 64;
      minFreeGiB = 52;
      # nix-fast-build starts one evaluation worker per CPU Python sees, which is all of the
      # VM's; at around 2 GB each, this keeps a job's workers within the VM's memory
      runnerEnvs.PYTHON_CPU_COUNT = "2";
      # whoever may log into the host may look into its VMs
      authorizedKeys = config.users.users.trev.openssh.authorizedKeys.keys;
    };
  };

  # Both workers read them: the macOS one as the user, the Linux ones as root
  age.secrets = {
    forgejo-runner = {
      file = self + /secrets/forgejo-runner.age;
      owner = user;
      group = "staff";
    };
    forgejo-runner-api = {
      file = self + /secrets/forgejo-runner-api.age;
      owner = user;
      group = "staff";
    };
  };

  # Before the macOS jobs moved into VMs, they ran on the host, from a launch agent of the
  # same user. It's gone with its state, and the Safari settings the user had for the jobs.
  system.activationScripts.preActivation.text = ''
    old=${home}/Library/LaunchAgents/${config.launchd.labelPrefix}.forgejo-runner.plist
    if [[ -e $old ]]; then
      echo "removing the macOS runner that ran jobs on the host..." >&2
      /bin/launchctl bootout gui/${toString config.trev.ciMacos.uid} "$old" 2>/dev/null || true
      rm -f "$old"
      rm -rf /var/lib/forgejo-runner
      /usr/sbin/dseditgroup -o edit -d ${user} -t user _webdeveloper 2>/dev/null || true
    fi
  '';
}
