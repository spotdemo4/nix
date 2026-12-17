# Mac mini (M6, 16 GB), running Forgejo CI jobs for macOS and arm64 Linux, each in a VM.
{
  hostname,
  pkgs,
  self,
  ...
}:
let
  keys = import (self + /secrets/keys.nix);
in
{
  imports = [
    ./builder.nix
    ./ci.nix
    (self + /modules/darwin/rayfish)
    (self + /modules/darwin/update)
  ];

  nixpkgs.hostPlatform = "aarch64-darwin";

  # Determinate Nix owns /etc/nix/nix.conf and the daemon; these go to /etc/nix/nix.custom.conf
  determinateNix = {
    customSettings = {
      trusted-users = [
        "root"
        "trev"
      ];
      extra-substituters = [ "https://nix.trev.zip" ];
      extra-trusted-public-keys = [ "trev:I39N/EsnHkvfmsbx8RUW+ia5dOzojTQNCTzKYij1chU=" ];
      fallback = true;
      warn-dirty = false;
      # The store is on a case-sensitive volume (installed with `--case-sensitive`). Linux
      # paths that differ only in case would otherwise be renamed, which breaks Linux builds
      # with the Native Linux Builder, since it mounts this store.
      use-case-hack = false;
      # Like modules/nixos/nix on the NixOS hosts, for the builds other hosts send here, and
      # given to the macOS CI VMs' Nix (./ci.nix). `extra-` keeps Determinate's own features (external-builders) and the
      # default system features (apple-virt, ...).
      extra-experimental-features = [
        "ca-derivations"
        "dynamic-derivations"
        "recursive-nix"
      ];
      extra-system-features = [ "recursive-nix" ];
    };
    # Determinate's Native Linux Builder builds the aarch64-linux closure of the CI VMs
    determinateNixd.builder.state = "enabled";
  };
  # the file the Determinate installer writes (with `--extra-conf "use-case-hack = false"`),
  # which nix-darwin may replace
  environment.etc."nix/nix.custom.conf".knownSha256Hashes = [
    "199db93132a62beb9e54386f2fba43f1c8f70976758ad0d3e2c5feefb211fe77"
  ];

  environment.systemPackages = with pkgs; [
    git
    # xterm-kitty, for SSH sessions from kitty
    kitty.terminfo
  ];

  networking = {
    hostName = hostname;
    computerName = hostname;
    localHostName = hostname;
  };

  time.timeZone = "America/Detroit";

  # It's a server: stay awake and come back after a power cut or a hang
  power = {
    sleep = {
      computer = "never";
      display = 10;
      harddisk = "never";
    };
    restartAfterPowerFailure = true;
    restartAfterFreeze = true;
  };

  services = {
    openssh = {
      enable = true;
      # macOS's /bin/zsh doesn't see a TERMINFO_DIRS exported once it's running, as
      # nix-darwin's set-environment does, so sshd sets it for kitty's terminfo
      extraConfig = ''
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        SetEnv TERMINFO_DIRS=/run/current-system/sw/share/terminfo:/usr/share/terminfo
      '';
    };
  };

  trev.rayfish = {
    enable = true;
    joinKeySecret = self + /secrets/rayfish-join.age;
  };

  # follows main from /etc/nix-darwin; ./ci.nix waits for CI jobs to finish
  trev.update.enable = true;

  system.primaryUser = "trev";
  users.users.trev = {
    home = "/Users/trev";
    openssh.authorizedKeys.keys = keys.sshClients ++ [ keys.devTrev ];
  };

  system.stateVersion = 6;
}
