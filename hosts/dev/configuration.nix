{
  config,
  hostname,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  mcpSecretFiles = {
    context7 = self + /secrets/context7.age;
    forgejo-mcp = self + /secrets/forgejo-mcp.age;
    github = self + /secrets/github.age;
    kagi = self + /secrets/kagi.age;
    tangled = self + /secrets/tangled.age;
  };
in
{
  imports = [
    ./hardware.nix
    (self + /modules/nixos/niks3)
    (self + /modules/nixos/podman-secrets)
    (self + /modules/nixos/rayfish)
    (self + /modules/nixos/update)
  ];

  trev.proxy.routes = {
    dev = {
      domains = [ "dev.trev.zip" ];
      port = 8080;
      auth = "trev";
    };
    # No client certificate: T3 Code requires its own session, paired with a
    # one-time token, for everything past its health and session endpoints.
    t3 = {
      domains = [ "t3.trev.zip" ];
      port = 3773;
    };
  };

  environment.systemPackages = with pkgs; [
    attic-client
    codex
    fastfetch
    ffmpeg
    file
    iperf
    jq
    kitty
    mprocs
    ncdu
    nix-tree
    nmap
    openssl
    ripgrep
    traceroute
    unzip
    wget
    yt-dlp
    zip
    inputs.agenix.packages."${stdenv.hostPlatform.system}".default
  ];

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
      !include ${config.age.secrets.nix-access-tokens.path}
    '';
  };

  networking = {
    hostName = hostname;
    firewall.enable = false;
  };

  time.timeZone = "America/Detroit";
  i18n = {
    defaultLocale = "en_US.UTF-8";
    extraLocaleSettings = {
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
  };

  catppuccin = {
    enable = true;
    autoEnable = false;
  };

  programs = {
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
    gnupg.agent = {
      enable = true;
      settings = {
        default-cache-ttl = 60 * 60 * 24 * 365;
        max-cache-ttl = 60 * 60 * 24 * 365;
      };
    };
    nix-ld.enable = true;
    zsh.enable = true;
  };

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
        MaxSessions = 32;
      };
    };
    journald.upload = {
      enable = true;
      settings.Upload = {
        URL = "http://10.10.10.109:19532";
        Compression = "no";
      };
    };
    tailscale.enable = true; # /dev/net/tun is passed through from proxmox
  };

  users = {
    groups.trev.gid = 1000;
    users.trev = {
      isNormalUser = true;
      uid = 1000;
      description = "trev";
      group = "trev";
      extraGroups = [
        "wheel"
        "podman"
        "video"
        "render"
        "kvm" # /dev/kvm is passed through from proxmox
      ];
      shell = pkgs.zsh;
      linger = true;
      openssh.authorizedKeys.keys = (import (self + /secrets/keys.nix)).sshClients;
    };
  };

  # T3 Code shows that its agents are working with a sleep inhibitor, which keeps it from being
  # restarted meanwhile (modules/home-manager/t3code). logind only lets users with a local
  # session take one by default, and nobody has one here.
  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function (action, subject) {
        if (action.id == "org.freedesktop.login1.inhibit-block-sleep" && subject.user == "trev") {
          return polkit.Result.YES;
        }
      });
    '';
  };

  age.secrets = lib.mapAttrs (_: file: {
    inherit file;
    owner = "trev";
    group = "trev";
    mode = "0400";
  }) (mcpSecretFiles // { nix-access-tokens = self + /secrets/nix-access-tokens.age; });

  home-manager = {
    useGlobalPkgs = true;
    extraSpecialArgs = {
      inherit inputs self;
    };
    users.trev = {
      imports = [ ./home-manager.nix ];
      trev.mcp.secretPaths = lib.mapAttrs (name: _: config.age.secrets.${name}.path) mcpSecretFiles;
    };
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
  };

  trev = {
    rayfish = {
      enable = true;
      joinKeySecret = self + /secrets/rayfish-join.age;
    };
    niks3.enable = true;
    update = {
      enable = true;
      inherit hostname;
      user = "trev";
    };
  };

  nixpkgs.config.allowUnfree = true;
  system.stateVersion = "24.05";
}
