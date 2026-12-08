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
    jetbrains.datagrip
    jetbrains.idea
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

  boot.loader = {
    systemd-boot.enable = true;
    timeout = 10;
    efi.canTouchEfiVariables = true;
  };
  boot.kernelPackages = pkgs.linuxPackages_latest;
  # /tmp is on the root disk, so result links left there (e.g. by interrupted
  # nixos-rebuilds) would otherwise keep their closures alive across reboots
  boot.tmp.cleanOnBoot = true;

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
  };
  # only give local builds CPU time when nothing else (e.g. chromium) wants it
  # the cpu controller is enabled, so this has to be the cgroup cpu.idle rather than nix.daemonCPUSchedPolicy
  systemd.services.nix-daemon.serviceConfig.CPUWeight = "idle";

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
    hosts = lan.hosts;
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
    # x86_64-linux builds stay here
    builders = {
      enable = true;
      linux = false;
    };
    gnome-auth-agent.enable = true;
    niks3.enable = true;
    update = {
      enable = true;
      hostname = hostname;
      user = "trev";
      idle.enable = true;
      session.enable = true;
    };
  };

  nixpkgs.config.allowUnfree = true;
  system.stateVersion = "24.05";
}
