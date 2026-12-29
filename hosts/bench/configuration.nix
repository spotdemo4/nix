{
  config,
  hostname,
  lib,
  pkgs,
  self,
  ...
}:
let
  keys = import (self + /secrets/keys.nix);
in
{
  imports = [
    ./ci.nix
    ./hardware.nix
    ./partition.nix
    (self + /modules/nixos/rayfish)
    (self + /modules/nixos/update)
  ];

  boot.loader = {
    systemd-boot.enable = true;
    efi.canTouchEfiVariables = true;
  };

  # Let the login user debug and profile their own benchmarks without sudo. This host
  # has no other users, and CI jobs already run in privileged containers.
  boot.kernel.sysctl = {
    # gdb, strace and similar can attach to any process of the same user
    "kernel.yama.ptrace_scope" = 0;
    # perf can sample the kernel and whole CPUs, not just its own user-space code
    "kernel.perf_event_paranoid" = -1;
    # show kernel symbol addresses so perf can resolve kernel frames
    "kernel.kptr_restrict" = 0;
  };

  determinate.enable = false;
  documentation.enable = false;

  catppuccin = {
    enable = false;
    autoEnable = false;
  };

  environment = {
    defaultPackages = lib.mkForce [ ];
    systemPackages = with pkgs; [
      gdb
      git
      hyperfine
      numactl
      perf
      strace
    ];
  };

  nix = {
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      trusted-users = [
        "root"
        "trev"
      ];
      extra-substituters = [ "https://nix.trev.zip" ];
      extra-trusted-public-keys = [
        "trev:I39N/EsnHkvfmsbx8RUW+ia5dOzojTQNCTzKYij1chU="
      ];
      fallback = true;
    };
    extraOptions = ''
      warn-dirty = false
    '';
  };

  # keep cores at their highest clock (boost is disabled in partition.nix)
  powerManagement.cpuFreqGovernor = "performance";

  networking = {
    hostName = hostname;
    timeServers = [ "ntp-01.jeffgeerling.com" ];
    firewall = {
      enable = true;
      allowedTCPPorts = [ 22 ];
    };
  };

  time.timeZone = "America/Detroit";
  i18n.defaultLocale = "en_US.UTF-8";

  services = {
    fstrim.enable = false;
    journald.settings.Journal.Storage = "volatile";
    logrotate.enable = false;
    openssh = {
      enable = true;
      ports = [ 22 ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
  };

  systemd = {
    oomd.enable = false;
    services."systemd-tmpfiles-clean".enable = false;
    timers."systemd-tmpfiles-clean".enable = false;
  };

  trev.rayfish = {
    enable = true;
    joinKeySecret = self + /secrets/rayfish-join.age;
  };

  trev.update = {
    enable = true;
    inherit hostname;
    user = "trev";
    gc.idle = {
      enable = true;
      checks = [
        [
          (lib.getExe config.bench.run)
          "--idle"
        ]
      ];
    };
    # Switch and collect garbage like a benchmark on every core: once running benchmarks and
    # CI jobs finish, and keeping new ones waiting until it's done. Other hosts switch right
    # away, but here that would skew a running benchmark.
    wrapper = [
      (lib.getExe config.bench.run)
      "--cores"
      (toString (lib.length config.bench.cores))
      "--"
    ];
  };

  users = {
    groups.trev.gid = 1000;
    users.trev = {
      isNormalUser = true;
      uid = 1000;
      description = "trev";
      group = "trev";
      extraGroups = [ "wheel" ];
      openssh.authorizedKeys.keys = keys.sshClients ++ [ keys.devTrev ];
    };
  };

  system.stateVersion = "26.05";
}
