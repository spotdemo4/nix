{
  config,
  inputs,
  pkgs,
  self,
  ...
}:
let
  tmuxCommandPicker = pkgs.writeShellApplication {
    name = "tmux-command-picker";
    runtimeInputs = [
      pkgs.fzf
      pkgs.tmux
    ];
    text = builtins.readFile ./tmux-command-picker.sh;
  };
  tmuxProjectSession = pkgs.writeShellApplication {
    name = "tmux-project-session";
    runtimeInputs = [
      pkgs.tmux
      pkgs.util-linux
    ];
    text = builtins.readFile ./tmux-project-session.sh;
  };
  tmuxSessionPicker = pkgs.writeShellApplication {
    name = "tmux-session-picker";
    runtimeInputs = [
      pkgs.fzf
      pkgs.tmux
      tmuxProjectSession
    ];
    text = builtins.readFile ./tmux-session-picker.sh;
  };
in
{
  imports = [
    inputs.catppuccin.homeModules.catppuccin
    inputs.agenix.homeManagerModules.default
    (self + /modules/home-manager/agenix)
    (self + /modules/home-manager/android-signing)
    (self + /modules/home-manager/claude)
    (self + /modules/home-manager/codex)
    (self + /modules/home-manager/device-certificate)
    (self + /modules/home-manager/forgejo-cli)
    (self + /modules/home-manager/gpg)
    (self + /modules/home-manager/mcp)
    (self + /modules/home-manager/ssh)
    (self + /modules/home-manager/starship)
    (self + /modules/home-manager/t3code)
  ];

  home = {
    username = "trev";
    homeDirectory = "/home/trev";
    stateVersion = "24.05";
    packages = [
      tmuxCommandPicker
      tmuxProjectSession
      tmuxSessionPicker
    ];
    sessionVariables.NIX_PATH = "nixpkgs=${inputs.nixpkgs.outPath}";
    shellAliases = {
      cd = "z";
      docker = "podman --url unix:///run/podman/podman.sock";
      logs = "journalctl -b -e -u";
      ls = "eza";
      top = "btop";
    };
  };

  programs = {
    bat.enable = true;
    btop.enable = true;
    direnv = {
      enable = true;
      nix-direnv.enable = true;
      enableZshIntegration = true;
      silent = true;
    };
    eza = {
      enable = true;
      enableZshIntegration = true;
      git = true;
    };
    fzf = {
      enable = true;
      enableZshIntegration = true;
    };
    home-manager.enable = true;
    tmux = {
      enable = true;
      baseIndex = 1;
      escapeTime = 0;
      extraConfig = ''
        set -g allow-passthrough on
        set -g status-right ""
        set -s extended-keys on
        set -s extended-keys-format csi-u
        set -s terminal-features[100] 'xterm*:extkeys'
        unbind-key -nq C-S-p
        bind-key -n -N "Search and run key bindings (Ctrl-Shift-P)" C-F12 \
          set-environment -gF TMUX_COMMAND_PICKER_CLIENT "#{client_name}" \; \
          display-popup -E -w 80% -h 80% -T " tmux commands " \
          "${tmuxCommandPicker}/bin/tmux-command-picker" \; \
          set-environment -gu TMUX_COMMAND_PICKER_CLIENT
      '';
      focusEvents = true;
      historyLimit = 100000;
      mouse = true;
      terminal = "tmux-256color";
    };
    zoxide = {
      enable = true;
      enableZshIntegration = true;
    };
    zsh = {
      enable = true;
      autosuggestion.enable = true;
      initContent = ''
        if [[ "$ZED_TERM" == true && -z "$TMUX" && -t 0 ]]; then
          exec "${tmuxProjectSession}/bin/tmux-project-session" "$PWD"
        fi
      '';
      loginExtra = ''
        if [[ -n "$SSH_CONNECTION" && -t 0 ]]; then
          export GPG_TTY="$(tty)"
          gpg-connect-agent updatestartuptty /bye >/dev/null

          if ! gpg-connect-agent "KEYINFO 02F9D60E16452DC74C0FBFC2ECA9E20D1D75C89C" /bye 2>/dev/null \
            | grep -q '^S KEYINFO 02F9D60E16452DC74C0FBFC2ECA9E20D1D75C89C [^ ]* [^ ]* [^ ]* 1 '; then
            print -n | gpg --quiet --yes --local-user 3AAF87E0B1A2AC36 --detach-sign --output /dev/null
          fi

          if [[ "$ZED_TERM" != true && -z "$TMUX" && "$PWD" == "$HOME" ]]; then
            "${tmuxSessionPicker}/bin/tmux-session-picker"
          fi
        fi
      '';
      syntaxHighlighting.enable = true;
    };
  };

  catppuccin = {
    enable = true;
    autoEnable = false;
    bat = {
      enable = true;
      flavor = "mocha";
    };
    btop = {
      enable = true;
      flavor = "mocha";
    };
    fzf = {
      enable = true;
      flavor = "mocha";
    };
    tmux = {
      enable = true;
      flavor = "mocha";
    };
  };

  trev = {
    mcp = {
      enable = true;
      chromeHeadless = true;
    };
    programs = {
      android-signing.enable = true;
      claude.enable = true;
      codex.enable = true;
      device-certificate = {
        enable = true;
        certificate = ./device.pem;
        key = self + /secrets/device-dev.age;
      };
      forgejo-cli.enable = true;
      gpg.enable = true;
      starship.enable = true;
      ssh = {
        enable = true;
        proxyJump = null;
      };
    };
    services.t3code = {
      enable = true;
      host = "10.10.10.115";
      port = 3773;
    };
  };

  xdg.configFile."tmux/tmux.conf".onChange = ''
    export TMUX_TMPDIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if ${pkgs.tmux}/bin/tmux has-session 2>/dev/null; then
      ${pkgs.tmux}/bin/tmux source-file "${config.xdg.configHome}/tmux/tmux.conf"
    fi
  '';
}
