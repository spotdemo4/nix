# NixOS guest on the mini that runs Forgejo's arm64 Linux jobs in podman containers.
#
# It runs on Apple's Virtualization.framework (vzvm), from a launchd daemon in ./ci.nix.
# The root filesystem is a tmpfs, and only /nix persists, on the data disk; the runner's
# registration and podman's images are kept under /nix/persist.
{
  lib,
  modulesPath,
  pkgs,
  self,
  ...
}:
let
  url = "https://trev.zip/";
  persist = "/nix/persist";
  stateDir = "${persist}/forgejo-runner";
  secrets = "/run/host-secrets";
  socket = "/run/podman/podman.sock";
  labels = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).arm;
  keys = import (self + /secrets/keys.nix);
  # evaluation workers per job, at around 2 GB each, in the VM's 8 GB
  evalWorkers = 2;

  runnerConfig = (pkgs.formats.json { }).generate "forgejo-runner.json" {
    log.level = "info";
    runner = {
      file = "${stateDir}/global/.runner";
      # One at a time: a job's evaluation workers use around 2 GB each, so two jobs at once
      # ran the VM out of memory and the kernel killed their workers
      capacity = 1;
      inherit labels;
      # nix-fast-build starts one evaluation worker per CPU Python sees, which is all of the
      # VM's; this keeps the job's workers within the VM's memory
      envs.PYTHON_CPU_COUNT = toString evalWorkers;
    };
    cache = {
      enabled = true;
      dir = "${stateDir}/cache";
    };
    container = {
      network = "host";
      privileged = true;
      docker_host = "unix://${socket}";
    };
  };

  register = pkgs.writeShellApplication {
    name = "forgejo-runner-register";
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
      NAME = "mini-linux";
      VERSION = "v${pkgs.forgejo-runner.version}";
      LABELS = lib.concatStringsSep " " labels;
      CONNECTIONS = "global=${secrets}/forgejo-runner";
    };
    text = builtins.readFile (self + /lib/forgejo-runner/register.sh);
  };
in
{
  imports = [
    "${modulesPath}/virtualisation/vz-vm.nix"
    # the Nix features and nixpkgs pins of the other NixOS hosts
    (self + /modules/nixos/nix)
  ];

  virtualisation = {
    # half of the mini, leaving the rest to macOS jobs
    cores = 6;
    memorySize = 8 * 1024;
    # sparse, so it only takes the space that's used
    diskSize = 128 * 1024;
    writableStoreUseTmpfs = false;

    vz = {
      rosetta.enable = false;
      console = "log";
      # `ssh -J trev@mini -p 2222 root@localhost`
      forwardPorts = [
        {
          host.port = 2222;
          guest.port = 22;
        }
      ];
    };

    # the host shares the runner's registration token here (source is set in ./ci.nix)
    sharedDirectories.secrets.target = secrets;

    podman = {
      enable = true;
      autoPrune = {
        enable = true;
        flags = [ "--all" ];
      };
    };

    containers = {
      # resolve short image names like gitea/runner-images without asking which registry
      registries.settings.unqualified-search-registries = [ "docker.io" ];
      # images on the data disk instead of the tmpfs root
      storage.rootful.settings.storage = {
        driver = "overlay";
        graphroot = "${persist}/containers";
        runroot = "/run/containers/storage";
      };
    };
  };

  # The data disk is a sparse file on the host, which only gives back the blocks the guest
  # discards. Without this, the space freed by jobs' builds and podman's prunes stayed taken
  # on the host until the weekly fstrim, and the image grew to fill the mini's disk.
  # mkVMOverride, so it merges with vz-vm's definition of /nix instead of losing to it
  fileSystems."/nix" = lib.mkVMOverride { options = [ "discard" ]; };

  # merged with modules/nixos/nix's, as on the other NixOS hosts
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0700 root root -"
  ];

  systemd.services.forgejo-runner = {
    description = "Forgejo runner for arm64 Linux jobs";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    requires = [ "podman.socket" ];
    after = [
      "network-online.target"
      "podman.socket"
    ];
    environment.HOME = stateDir;
    serviceConfig = {
      WorkingDirectory = stateDir;
      ExecStartPre = lib.getExe register;
      ExecStart = "${lib.getExe pkgs.forgejo-runner} daemon --config ${runnerConfig}";
      Restart = "always";
      RestartSec = 10;
      # leave the runner time to cancel its jobs and remove the containers
      TimeoutStopSec = 120;
    };
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
    # on the data disk, so the key doesn't change with every boot
    hostKeys = [
      {
        path = "${persist}/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
  };
  users.users.root.openssh.authorizedKeys.keys = keys.sshClients ++ [
    keys.devTrev
    # the host's updates check that no jobs are running before they switch
    "command=\"/run/current-system/sw/bin/podman ps --quiet\",restrict ${keys.mini}"
  ];

  documentation.enable = false;
  time.timeZone = "America/Detroit";
  i18n.defaultLocale = "en_US.UTF-8";

  system.stateVersion = "26.05";
}
