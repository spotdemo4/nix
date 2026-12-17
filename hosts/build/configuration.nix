{
  config,
  hostname,
  inputs,
  lib,
  self,
  pkgs,
  ...
}:
let
  keys = import (self + /secrets/keys.nix);

  # expose /dev/kvm (passed through from proxmox) to sandboxed github runners,
  # and run them at idle priority with nix-daemon, which does their builds
  githubRunner = {
    PrivateDevices = false;
    DeviceAllow = [ "/dev/kvm rw" ];
    Slice = "system-runner-shared.slice";
  };
in
{
  imports = [
    ./hardware.nix
    ./containers.nix
    (self + /modules/nixos/niks3)
    (self + /modules/nixos/podman-secrets)
    (self + /modules/nixos/spindle)
    (self + /modules/nixos/update)
  ];

  environment.systemPackages = with pkgs; [
    fastfetch
    ffmpeg
    iperf
    kitty
    ncdu
    nmap
    traceroute
    unzip
    wget
    yt-dlp
    zip
  ];

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [
      "root"
      "trev"
    ];
    extra-substituters = [ "https://nix.trev.zip" ];
    extra-trusted-public-keys = [ "trev:I39N/EsnHkvfmsbx8RUW+ia5dOzojTQNCTzKYij1chU=" ];
    fallback = true;
  };

  networking = {
    hostName = hostname;
    firewall.enable = false;
  };

  time.timeZone = "America/Detroit";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  catppuccin = {
    enable = true;
    autoEnable = false;
  };

  programs.git = {
    enable = true;
    config = {
      init.defaultBranch = "main";
      user = {
        name = "trev";
        email = "me@trev.xyz";
        signingkey = "3AAF87E0B1A2AC36";
      };
      commit.gpgsign = "true";
      tag.gpgSign = "true";
      safe.directory = "/etc/nixos";
    };
  };
  programs.zsh.enable = true;

  services = {
    cadvisor = {
      enable = true;
      port = 8069;
      listenAddress = "0.0.0.0";
    };
    openssh = {
      enable = true;
      ports = [ 22 ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
    journald.upload = {
      enable = true;
      settings.Upload = {
        URL = "http://10.10.10.109:19532";
        Compression = "no";
      };
    };
    github-runners = {
      zig-template = {
        enable = true;
        url = "https://github.com/spotdemo4/zig-template";
        tokenFile = config.age.secrets."github-runner".path;
        name = "builder";
        replace = true;
        extraLabels = [ "builder" ];
        noDefaultLabels = true;
        user = "github-runner";
        extraPackages = with pkgs; [
          curl
          docker
          docker-compose
          gawk
          gh
          hostname-debian
          nodejs_24
          openssl
          procps
          wget
        ];
        nodeRuntimes = [
          "node24"
        ];
        serviceOverrides = githubRunner;
      };
      chromium-android-desktop = {
        enable = true;
        url = "https://github.com/spotdemo4/chromium-android-desktop";
        tokenFile = config.age.secrets."github-runner".path;
        name = "builder";
        replace = true;
        extraLabels = [ "builder" ];
        noDefaultLabels = true;
        user = "github-runner";
        workDir = "/chromium";
        extraPackages = with pkgs; [
          curl
          docker
          docker-compose
          gawk
          gh
          hostname-debian
          nodejs_24
          openssl
          procps
          wget
        ];
        nodeRuntimes = [
          "node24"
        ];
        serviceOverrides = githubRunner;
      };
    };
  };

  users.groups.trev.gid = 1000;

  # Add build users
  users.users = {
    trev = {
      isNormalUser = true;
      uid = 1000;
      description = "trev";
      group = "trev";
      extraGroups = [
        "wheel"
        "podman"
        "video"
        "render"
      ];
      shell = pkgs.zsh;
      openssh.authorizedKeys.keys = keys.sshClients ++ [ keys.devTrev ];
    };
    builder = {
      isNormalUser = true;
      description = "remote build user";
      extraGroups = [ "docker" ];
      openssh.authorizedKeys = {
        keys = keys.local ++ [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJPQ+mXNZQNbbFOQhk8t1uwgFk0FOgPRd70PL4mBjdml"
        ];
      };
    };
    github-runner = {
      isNormalUser = true;
      description = "github runner user";
      extraGroups = [
        "docker"
        "kvm"
      ];
    };
  };

  # allow users to use nix; niks3-auto-upload is the dynamic user the niks3 upload daemon
  # registers GC roots for queued paths as
  nix.extraOptions = ''
    warn-dirty = false
    allowed-users = github-runner niks3-auto-upload
    trusted-users = builder trev
  '';

  home-manager = {
    useGlobalPkgs = true;
    extraSpecialArgs = {
      inherit inputs self;
    };
    users.trev.imports = [ ./home-manager.nix ];
  };

  virtualisation = {
    podman = {
      enable = true;
      autoPrune = {
        enable = true;
        flags = [ "--all" ];
      };
    };
    quadlet = {
      autoEscape = true;
      autoUpdate.enable = true;
    };

    # Docker
    docker = {
      enable = true;
      autoPrune = {
        enable = true;
        flags = [ "--all" ];
      };
    };
  };

  trev = {
    niks3.enable = true;
    update = {
      enable = true;
      inherit hostname;
      user = "trev";
      # Switching restarts a CI worker (containers.nix) when it changed, which cancels its job
      idle = {
        enable = true;
        minutes = 5;
        check = [ (lib.getExe config.trev.ciMicrovm.idleCheck) ];
      };
    };
  };

  trev.spindle = {
    enable = true;
    # trev.zip
    owner = "did:plc:v7ar4oqhsbjmvmmmk4ymx2oq";
  };

  nixpkgs.config.allowUnfree = true;
  system.stateVersion = "24.05";

  systemd = {
    # make sure nix can't use too much memory when building
    services.nix-daemon.serviceConfig = {
      MemoryHigh = "10G";
      CPUWeight = 20;
      Slice = "system-runner-shared.slice";
    };

    # The rarely used runners (GitHub, spindle, Gitea) and nix-daemon, which runs the GitHub
    # jobs' builds and remote builds, share every CPU at idle priority: they only get time
    # the Forgejo jobs, pinned to their own cores in containers.nix, leave unused.
    # The "system-" prefix nests the slice under system.slice, so its IO caps still apply.
    slices.system-runner-shared.sliceConfig.CPUWeight = "idle";
    services.spindle.serviceConfig.Slice = "system-runner-shared.slice";

    # cap disk IO so builds don't starve the other containers on the hypervisor's nvme
    # "/" resolves to the rootfs block device at runtime; everything heavy runs under system.slice
    slices.system.sliceConfig = {
      IOReadBandwidthMax = "/ 200M";
      IOWriteBandwidthMax = "/ 150M";
      IOReadIOPSMax = "/ 8000";
    };

    # LXC: /proc/sys is ro (ConditionPathIsReadWrite=/proc/sys fails) but
    # lxc 7.0.0+ (lxc#4673) allows mount fstype=binfmt_misc RW even with ro /proc/sys
    # autofs automount is unsupported in unpriv LXC - use direct mount
    units."proc-sys-fs-binfmt_misc.automount" = {
      overrideStrategy = "asDropin";
      text = ''
        [Unit]
        ConditionPathIsReadWrite=
      '';
      enable = false;
    };
    mounts = [
      {
        what = "binfmt_misc";
        where = "/proc/sys/fs/binfmt_misc";
        type = "binfmt_misc";
        wantedBy = [ "sysinit.target" ];
      }
    ];
  };

  age.secrets = {
    # Github runners
    "github-runner".file = self + /secrets/github-runner.age;

    # Runner registration tokens
    "forgejo-runner".file = self + /secrets/forgejo-runner.age;
    "quanta-runner".file = self + /secrets/quanta-runner.age;
  };

  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];
  boot.binfmt.preferStaticEmulators = true;

}
