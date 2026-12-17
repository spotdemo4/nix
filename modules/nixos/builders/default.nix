# Remote builders, which the nix-daemon logs in to as `builder` with secrets/builder-key.age:
# the build host for x86_64-linux, and the Mac mini for aarch64-darwin.
{
  config,
  lib,
  self,
  ...
}:
let
  cfg = config.trev.builders;
  keys = import (self + /secrets/keys.nix);
  sshKey = config.age.secrets."builder-key".path;
in
{
  options.trev.builders = {
    enable = lib.mkEnableOption "remote builds on the build host and the Mac mini";
    linux = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to also send x86_64-linux builds to the build host. Nix sends a build to a
        remote builder whenever one has a free slot, so without this, this host builds them
        itself and only sends darwin builds away.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    age.secrets."builder-key".file = self + /secrets/builder-key.age;

    nix = {
      distributedBuilds = true;
      settings.builders-use-substitutes = true;
      buildMachines =
        lib.optional cfg.linux {
          hostName = "build";
          sshUser = "builder";
          inherit sshKey;
          system = "x86_64-linux";
          protocol = "ssh-ng";
          maxJobs = 20;
        }
        ++ [
          {
            # Rayfish, so it's reachable away from home
            hostName = "mini.trev.ray";
            sshUser = "builder";
            inherit sshKey;
            system = "aarch64-darwin";
            protocol = "ssh-ng";
            # Each build gets all 12 cores, and the Mac also runs two macOS CI jobs and an 8 GB
            # Linux VM in its 16 GB
            maxJobs = 2;
            supportedFeatures = [
              "apple-virt"
              "benchmark"
              "big-parallel"
            ];
          }
        ];
    };

    # root's SSH, which the nix-daemon connects with, has never seen it
    programs.ssh.knownHosts."mini.trev.ray".publicKey = keys.mini;
  };
}
