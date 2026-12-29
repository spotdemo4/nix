{
  config,
  hostname,
  inputs,
  pkgs,
  self,
  ...
}:
let
  lan = import (self + /lib/lan);
in
{
  imports = [
    ./hardware.nix
    ./ci.nix
    (self + /modules/nixos/builders)
    (self + /modules/nixos/gnome-auth-agent)
    (self + /modules/nixos/niks3)
    (self + /modules/nixos/rayfish)
    (self + /modules/nixos/update)
    inputs.trevdesk.nixosModules.default
    inputs.certv6.nixosModules.default
  ];

  environment.systemPackages = with pkgs; [
    android-studio
    android-tools
    attic-client
    bruno
    codex
    datagrip
    fastfetch
    feh
    (pkgs.ffmpeg.override {
      withVpl = true;
    })
    file
    file-roller
    gimp
    grimblast
    heroic
    igsc
    intellij-idea
    jq
    kdePackages.kdenlive
    libnotify
    monero-gui
    moonlight-qt
    mprocs
    ncdu
    nemo
    nemo-fileroller
    networkmanagerapplet
    nix-tree
    nmap
    nvtop
    obs-studio
    obsidian
    onlyoffice-desktopeditors
    openconnect
    openssl
    parsec-bin
    pavucontrol
    plexamp
    prismlauncher
    proton-vpn-cli
    ripgrep
    stunnel
    thunderbird
    tor-browser
    trev.helium
    trev.libvmaf-latest
    unzip
    vesktop
    wget
    wl-clipboard
    yt-dlp
    zip
    # Use the same SANE backends as the system scanimage.
    (pkgs.callPackage ./scan { sane-backends = config.hardware.sane.backends-package; })
    inputs.agenix.packages."${stdenv.hostPlatform.system}".default
    inputs.trevbar.packages."${stdenv.hostPlatform.system}".default
  ];

  fonts.packages = with pkgs; [
    fira-code
    meslo-lgs-nf
    noto-fonts
    noto-fonts-cjk-sans
    noto-fonts-color-emoji
    trev.trev-mono
  ];

  boot = {
    loader = {
      systemd-boot.enable = true;
      timeout = 10;
      efi.canTouchEfiVariables = true;
    };
    kernelPackages = pkgs.linuxPackages_latest;
    # /tmp is on the root disk, so result links left there (e.g. by interrupted
    # nixos-rebuilds) would otherwise keep their closures alive across reboots
    tmp.cleanOnBoot = true;
    # zram has no seek cost, so reading ahead of the page that faulted only wastes time
    kernel.sysctl."vm.page-cluster" = 0;
  };

  # Compressed swap in RAM, so running out of memory (e.g. a nix build running hundreds of
  # compilers at once) slows the desktop down instead of the kernel OOM-killing the session.
  # The kernel only swaps once free memory runs out, and an empty zram device takes no
  # memory. memoryPercent is the swap's uncompressed size: most memory compresses about
  # 3:1, so filling it takes about a third of that. The CI VMs don't swap here
  # (MemorySwapMax = 0 in modules/nixos/ci-microvm), and systemd-oomd watches no cgroups.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
  };

  catppuccin = {
    enable = true;
    autoEnable = false;
    tty = {
      enable = true;
      flavor = "mocha";
    };
  };

  age.secrets = {
    "wireguard-dev".file = self + /secrets/wireguard-desktop.age;
    "nix-access-tokens" = {
      file = self + /secrets/nix-access-tokens.age;
      owner = "trev";
      mode = "0400";
    };
  };
  # trev's identity, which home-manager generates (modules/home-manager/agenix), so this
  # machine can also edit secrets
  trev.agenix = {
    identity = "/home/trev/.config/age/identity.txt";
    generateIdentity = false;
    sshIdentities = [ "/home/trev/.ssh/id_ed25519" ];
  };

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
    eval-cores = 0;
    # Builds run make with -j$cores and nothing limits them by load, so the default of 32 jobs
    # with all 32 threads each ran 17 C++ builds with up to 32 compilers each and OOM-killed
    # the desktop session. This allows at most 64 compilers, mostly for one big package at
    # a time. Both limits apply to each nix command, not across all of them.
    max-jobs = 4;
    cores = 16;
    # Collect garbage while building or substituting whenever less than min-free is free, until
    # max-free is, so builds that grow the store quickly can't fill the disk. Determinate Nixd's
    # collector (disabled below) frees only a few GiB every 30 minutes, so it takes many hours to
    # catch up after a big build, and has no setting for how much space to keep free.
    min-free = 100 * 1024 * 1024 * 1024;
    max-free = 200 * 1024 * 1024 * 1024;
  };
  # Nix's min-free above and trev.update.gc collect garbage instead. Most of the disk is /home
  # rather than the store, so Nixd never reached its free space target, stayed in its "urgent"
  # mode and deleted all garbage every 30 minutes, throwing away build results worth keeping.
  environment.etc."determinate/config.json".text = builtins.toJSON {
    garbageCollector.strategy = "disabled";
  };
  systemd.services.nix-daemon = {
    # Nixd reads its config.json when it starts
    restartTriggers = [ config.environment.etc."determinate/config.json".source ];
    serviceConfig = {
      # only give local builds CPU time when nothing else (e.g. chromium) wants it
      # the cpu controller is enabled, so this has to be the cgroup cpu.idle rather than nix.daemonCPUSchedPolicy
      CPUWeight = "idle";
      # Builds run in the daemon's cgroup, so this limits all of them together, however many nix
      # commands (e.g. several agents) start them. Over MemoryHigh, they're slowed down and
      # pushed into zram; at MemoryMax, the kernel OOM-kills a build process instead of the
      # session. MemorySwapMax keeps builds from filling the zram swap, so the session
      # still has swap left. Out of the 78G of RAM, that leaves the CI VMs their 32G (ci.nix),
      # and the session the rest and the zram swap.
      MemoryHigh = "32G";
      MemoryMax = "40G";
      MemorySwapMax = "16G";
      # a build OOM-killed at MemoryMax fails on its own, without stopping the daemon and every
      # other build with it
      OOMPolicy = "continue";
    };
  };

  nix.extraOptions = ''
    warn-dirty = false
    !include ${config.age.secrets.nix-access-tokens.path}
  '';

  networking = {
    hostName = hostname;
    timeServers = [ "ntp-01.jeffgeerling.com" ];
    networkmanager.enable = true;
    firewall = {
      enable = true;
      trustedInterfaces = [ "tailscale0" ];
    };
    inherit (lan) hosts;
    nameservers = [
      "1.1.1.1"
      "9.9.9.9"
    ];
    wg-quick.interfaces.dev.configFile = config.age.secrets."wireguard-dev".path;
  };

  systemd.services.wg-quick-dev.restartTriggers = [
    (builtins.hashFile "sha256" config.age.secrets."wireguard-dev".file)
  ];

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

  programs = {
    appimage = {
      enable = true;
      binfmt = true;
    };
    dconf.enable = true;
    git = {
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
    gnupg.agent.enable = true;
    hyprland = {
      enable = true;
      portalPackage = pkgs.trev.xdg-desktop-portal-hyprland;
    };
    nix-ld.enable = true;
    steam = {
      enable = true;
      extraPackages = [ pkgs.gamescope ];
    };
    virt-manager.enable = true;
    zsh.enable = true;
  };

  security = {
    polkit.enable = true;
    pam.services.hyprlock = { };
    rtkit.enable = true;
  };

  services = {
    # Let's Encrypt certificate for the global IPv6 address, in /var/lib/certv6
    certv6 = {
      enable = true;
      agreeTos = true;
      # the router has no PCP or UPnP, inbound 443 is allowed manually
      pinhole = false;
      openFirewall = true;
      # read the certificate and key for dev servers
      users = [ "trev" ];
    };
    fwupd.enable = true;
    gnome.gnome-keyring.enable = true;
    greetd = {
      enable = true;
      useTextGreeter = true;
      settings.default_session = {
        user = "trev";
        command = "${pkgs.tuigreet}/bin/tuigreet --time --cmd start-hyprland --sessions ${config.services.displayManager.sessionData.desktops}/share/wayland-sessions";
      };
    };
    openssh = {
      enable = true;
      ports = [ 22 ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
    pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };
    postgresql = {
      enable = true;
      package = pkgs.postgresql_17;
    };
    syncthing = {
      enable = true;
      openDefaultPorts = true;
      user = "trev";
      dataDir = "/home/trev";
      settings = {
        devices.server = {
          id = "6Y5HP4G-VVTITOU-AXUS3T7-NCM33QB-3GRVWVE-PKD6BEG-NS5L2HV-X4FDGA2";
          name = "server";
          addresses = [
            "quic://192.96.218.133:22000"
            "tcp://192.96.218.133:22000"
          ];
        };
        folders.codex = {
          id = "7g6xq-7j2k4";
          devices = [ "server" ];
          label = "codex";
          path = "~/.codex";
          ignorePatterns = [
            "!auth.json"
            "**"
          ];
        };
      };
    };
    tailscale.enable = true;
    trevdesk = {
      enable = true;
      user = "trev";
      port = 8085;
      openFirewall = true;
    };
  };

  hardware.sane = {
    enable = true;
    brscan5.enable = true;
  };
  services.hardware.openrgb = {
    enable = true;
    motherboard = "amd";
    startupProfile = "trev.orp";
  };

  virtualisation.docker.enable = true;
  virtualisation.libvirtd = {
    enable = true;
    qemu.swtpm.enable = true;
  };

  users.users.trev = {
    isNormalUser = true;
    description = "trev";
    extraGroups = [
      "networkmanager"
      "wheel"
      "docker"
      "scanner"
      "lp"
      "libvirtd"
      "video"
      "render"
    ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = (import (self + /secrets/keys.nix)).sshClients;
  };

  home-manager = {
    useGlobalPkgs = true;
    extraSpecialArgs = {
      inherit inputs self;
    };
    backupFileExtension = "backup";
    users = {
      root.imports = [ ./root-home-manager.nix ];
      trev.imports = [ ./home-manager.nix ];
    };
  };

  trev = {
    rayfish = {
      enable = true;
      joinKeySecret = self + /secrets/rayfish-join.age;
    };
    # x86_64-linux builds stay here
    builders = {
      enable = true;
      linux = false;
    };
    gnome-auth-agent.enable = true;
    niks3.enable = true;
    update = {
      enable = true;
      inherit hostname;
      user = "trev";
      gc.idle.enable = true;
      session.enable = true;
    };
  };

  nixpkgs.config.allowUnfree = true;
  system.stateVersion = "24.05";
}
