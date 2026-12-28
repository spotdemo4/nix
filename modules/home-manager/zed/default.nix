{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  projects = config.trev.projects;
  claude = lib.attrByPath [
    "trev"
    "programs"
    "claude"
  ] { enable = false; } config;
  settings = lib.recursiveUpdate (builtins.fromJSON (builtins.readFile ./settings.json)) (
    {
      ssh_connections = map (host: {
        inherit host;
        nickname = host;
        projects = map (project: { paths = [ project.path ]; }) projects.entries;
      }) projects.sshHosts;
    }
    // lib.optionalAttrs claude.enable {
      agent_servers.claude-acp = {
        type = "custom";
        command = "${config.home.profileDirectory}/bin/claude-agent-acp";
        args = [ ];
        default_config_options = {
          mode = "bypassPermissions";
          model = claude.resolvedModel;
          effort = "high";
        };
      };
    }
  );
in
{
  options.trev.programs.zed.enable = lib.mkEnableOption "Trev's Zed configuration";

  config = lib.mkIf config.trev.programs.zed.enable {
    programs.zed-editor = {
      enable = true;
      extensions = [
        "bash"
        "dockerfile"
        "elixir"
        "emmet"
        "erlang"
        "git-firefly"
        "gleam"
        "golangci-lint"
        "html"
        "ini"
        "kotlin"
        "log"
        "lua"
        "neocmake"
        "nim"
        "nix"
        "odin"
        "oxc"
        "proto"
        "ruff"
        "scss"
        "sql"
        # pulls "sql" onto remote hosts; zed-industries/zed#60442
        "sqlmesh"
        "svelte"
        "swift"
        "tombi"
        "toml"
        "tsgo"
        "wgsl"
        "windows-batch"
        "xml"
        "zig"
      ];
      mutableUserSettings = false;
      mutableUserKeymaps = false;
      mutableUserTasks = false;
      userSettings = settings;
      userKeymaps = builtins.fromJSON (builtins.readFile ./keymap.json);
      userTasks = builtins.fromJSON (builtins.readFile ./tasks.json);
      enableMcpIntegration = false;
    };

    # Zed Theme
    catppuccin.zed = {
      enable = true;
      accent = "sky";
      flavor = "mocha";
      italics = false;

      icons = {
        enable = true;
        flavor = "mocha";
      };
    };

    # symlinked extensions are loaded as dev extensions, which zed doesn't auto-update
    xdg.dataFile = {
      "zed/extensions/installed/catppuccin-icons".source = inputs.catppuccin-zed-icons;
      # not in the extension registry yet
      "zed/extensions/installed/blood".source = pkgs.trev.zed-blood;
    };
  };
}
