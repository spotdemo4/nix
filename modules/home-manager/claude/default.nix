{
  config,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  cfg = config.trev.programs.claude;
  claudeRuntimeInputs = [
    pkgs.direnv
    pkgs.gh
    pkgs.nodejs_24
    pkgs.python3
  ]
  ++ lib.optional (config.trev.mcp.enable or false) (
    pkgs.callPackage ./forgejo-pr-wait { tokenFile = config.trev.mcp.forgejoTokenFile; }
  );
  claudeRuntimePath = lib.makeBinPath claudeRuntimeInputs;
  direnvHook = {
    hooks = [
      {
        type = "command";
        # Reloading direnv restores the PATH from before the inherited DIRENV_DIFF,
        # which drops the wrapper runtime inputs, so append them again.
        # Overlapping runs share the file, so write it whole and rename it into place;
        # truncating it directly can leave the tail of a longer run behind.
        # Bash doesn't read .zshenv, so load the session variables too, before direnv's
        # so that a project's values win.
        command = ''
          {
            printf '. %s\n' ${config.home.sessionVariablesPackage}/etc/profile.d/hm-session-vars.sh
            ${lib.getExe pkgs.direnv} export bash
            printf '\ncase ":$PATH:" in *:%s:*) ;; *) export PATH="$PATH:%s" ;; esac\n' ${claudeRuntimePath} ${claudeRuntimePath}
          } > "$CLAUDE_ENV_FILE.$$" && mv -f "$CLAUDE_ENV_FILE.$$" "$CLAUDE_ENV_FILE"
        '';
      }
    ];
  };
  # Merged with host definitions via mkDefault so single fields can be overridden.
  defaultModels = {
    "claude-haiku-5-5" = {
      alias = "haiku";
      effort = "high";
      context1m = true;
    };
    "claude-sonnet-5-6" = {
      alias = "sonnet";
      effort = "high";
      context1m = true;
    };
    "claude-opus-5-6" = {
      alias = "opus";
      effort = "high";
      context1m = true;
    };
    "claude-fable-5-2" = {
      alias = "fable";
      effort = "high";
      context1m = true;
    };
  };
  aliasedModels = lib.filterAttrs (_: model: model.alias != null) cfg.models;
  pickerModels = lib.sortOn (model: model.order) (
    lib.mapAttrsToList (id: model: model // { inherit id; }) (
      lib.filterAttrs (_: model: model.alias == null) cfg.models
    )
  );
  # Claude Code cannot verify 1M support behind a gateway, so opt in with the [1m] suffix.
  # The `or` keeps unknown IDs evaluable until the unknownModels assertion reports them.
  modelId = id: id + lib.optionalString (cfg.models.${id}.context1m or false) "[1m]";
  modelAliases = lib.mapAttrsToList (_: model: model.alias) aliasedModels;
  # Each skills/<name>.md becomes the /<name> skill.
  skillFiles = lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".md" name) (
    builtins.readDir ./skills
  );
  skills = lib.mapAttrs' (
    name: _: lib.nameValuePair (lib.removeSuffix ".md" name) (./skills + "/${name}")
  ) skillFiles;
  unknownModels = lib.filter (id: !(cfg.models ? ${id})) (
    [
      cfg.model
      cfg.subagentModel
    ]
    ++ cfg.fallbackModels
  );
  modelEnv = {
    ANTHROPIC_BASE_URL = cfg.baseUrl;
    ANTHROPIC_CUSTOM_MODEL_OPTION = cfg.resolvedModel;
    CLAUDE_CODE_SUBAGENT_MODEL = modelId cfg.subagentModel;
  }
  // lib.mapAttrs' (
    id: model: lib.nameValuePair "ANTHROPIC_DEFAULT_${lib.toUpper model.alias}_MODEL" (modelId id)
  ) aliasedModels;
  mkClaudeWrapper =
    {
      name,
      env ? { },
      exec,
    }:
    pkgs.writeShellApplication {
      inherit name;
      text = ''
        # Appended so project devshells and system profiles take priority.
        export PATH="$PATH:${claudeRuntimePath}"

        secret_path="''${XDG_RUNTIME_DIR}/agenix/cliproxyapi"

        if [[ ! -r "$secret_path" ]]; then
          printf 'Claude API token file is not readable: %s\n' "$secret_path" >&2
          exit 1
        fi

        ANTHROPIC_AUTH_TOKEN="$(<"$secret_path")"
        if [[ -z "$ANTHROPIC_AUTH_TOKEN" || "$ANTHROPIC_AUTH_TOKEN" == *$'\n'* ]]; then
          printf 'Claude API token must be a non-empty single line\n' >&2
          exit 1
        fi

        unset ANTHROPIC_API_KEY
        export ANTHROPIC_AUTH_TOKEN
        ${lib.concatLines (
          lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") (modelEnv // env)
        )}
        ${exec}
      '';
    };
  claudePackage = mkClaudeWrapper {
    name = "claude";
    exec = ''
      # Backticks in the model identity guidance are literal, not command substitutions.
      # shellcheck disable=SC2016
      exec ${lib.getExe cfg.package} \
        --model ${lib.escapeShellArg cfg.resolvedModel} \
        --append-system-prompt ${lib.escapeShellArg config.programs.claude-code.context} \
        "$@"
    '';
  };
  claudeAgentAcpPackage = mkClaudeWrapper {
    name = "claude-agent-acp";
    env.ANTHROPIC_MODEL = cfg.resolvedModel;
    exec = ''exec ${lib.getExe pkgs.claude-agent-acp} "$@"'';
  };
  # Talks to Anthropic directly with the /login subscription, for when CLIProxyAPI is down.
  claudeLocalPackage = pkgs.writeShellApplication {
    name = "claude-local";
    text = ''
      export PATH="$PATH:${claudeRuntimePath}"

      # Drop gateway variables inherited from a proxied session.
      unset ${
        lib.concatStringsSep " " (
          lib.attrNames modelEnv
          ++ [
            "ANTHROPIC_API_KEY"
            "ANTHROPIC_AUTH_TOKEN"
            "ANTHROPIC_MODEL"
          ]
        )
      }

      # The shared settings use model IDs and picker entries meant for CLIProxyAPI.
      exec ${lib.getExe cfg.package} \
        --settings ${
          lib.escapeShellArg (
            builtins.toJSON {
              fallbackModel = cfg.localFallbackModels;
              modelPicker.options = [ ];
            }
          )
        } \
        "$@"
    '';
  };
in
{
  options.trev.programs.claude = {
    enable = lib.mkEnableOption "Claude Code wrapper using CLIProxyAPI";

    package = lib.mkPackageOption pkgs "claude-code" { };

    baseUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://proxy.trev.xyz";
      description = "CLIProxyAPI endpoint used by Claude Code.";
    };

    models = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              alias = lib.mkOption {
                type = lib.types.nullOr (
                  lib.types.enum [
                    "haiku"
                    "sonnet"
                    "opus"
                    "fable"
                  ]
                );
                default = null;
                description = "Claude Code model alias this model serves. Aliased models are listed by Claude Code itself, so they are left out of the model picker.";
              };

              label = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Model picker label.";
              };

              description = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Model picker description.";
              };

              order = lib.mkOption {
                type = lib.types.int;
                default = 0;
                description = "Model picker sort key; ties are sorted by model ID.";
              };

              effort = lib.mkOption {
                type = lib.types.nullOr (
                  lib.types.enum [
                    "low"
                    "medium"
                    "high"
                    "xhigh"
                    "max"
                  ]
                );
                default = null;
                description = "Default effort level for this model, or null to leave it to Claude Code.";
              };

              context1m = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether this Claude model has a 1M token context window. Claude Code assumes 200K for Claude models behind a gateway unless the model ID carries the [1m] suffix this adds.";
              };
            };
          }
        )
      );
      default = { };
      description = "Models served through CLIProxyAPI, keyed by model ID.";
    };

    subagentModel = lib.mkOption {
      type = lib.types.str;
      default = "claude-sonnet-5-6";
      description = "Default model used by Claude Code subagents, independently of the model aliases.";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-opus-5-6";
      description = "Default model used by Claude Code.";
    };

    resolvedModel = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = modelId cfg.model;
      defaultText = lib.literalMD "`model` with the `[1m]` suffix when its `context1m` is set";
      description = "Model ID Claude Code is launched with.";
    };

    fallbackModels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "claude-sonnet-5-6" ];
      description = "Models Claude Code falls back to, in order, when the selected model is unavailable.";
    };

    localFallbackModels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "sonnet" ];
      description = "Models claude-local falls back to, in order. Without CLIProxyAPI, aliases resolve to Claude Code's built-in models.";
    };

    maxOutputTokens = lib.mkOption {
      type = lib.types.ints.positive;
      default = 128000;
      description = "Maximum output tokens Claude Code requests. Auto-compaction reserves at most 20K of it.";
    };
  };

  config = lib.mkIf cfg.enable {
    trev.programs.claude.models = lib.mapAttrs (_: lib.mapAttrs (_: lib.mkDefault)) defaultModels;

    assertions = [
      {
        assertion = unknownModels == [ ];
        message = "trev.programs.claude references models missing from trev.programs.claude.models: ${lib.concatStringsSep ", " (lib.unique unknownModels)}.";
      }
      {
        assertion = lib.allUnique modelAliases;
        message = "trev.programs.claude.models must not assign the same alias to more than one model.";
      }
    ];

    age.secrets.cliproxyapi.file = self + /secrets/cliproxyapi.age;

    home = {
      packages = [
        claudeAgentAcpPackage
        claudeLocalPackage
        claudePackage
      ];
    };

    programs.claude-code = {
      enable = true;
      package = null;
      enableMcpIntegration = true;
      inherit skills;

      plugins = {
        nix-progress = inputs.nix-progress.packages.${pkgs.stdenv.hostPlatform.system}.default;
        unstuck = inputs.claude-unstuck.packages.${pkgs.stdenv.hostPlatform.system}.default;
        caffeine = inputs.claude-caffeine.packages.${pkgs.stdenv.hostPlatform.system}.default;
      };

      context = ''
        You run inside Claude Code through CLIProxyAPI, which serves Anthropic Claude models.

        Use the current runtime model ID to identify yourself, for example from "You are powered by the model <model-id>." When asked which model you are, answer with that exact model ID. After a /model switch, use the updated runtime model information rather than the startup default or earlier responses. Do not infer model identity from alias labels or previous responses. If no reliable runtime model ID is provided, say that the model identity is unknown instead of guessing.

        ## Running `nix flake check`

        - Run it in the foreground with the Bash tool's maximum timeout (600000 ms), sending all output to a log and printing the exit status: `log=$(mktemp); nix flake check -L >"$log" 2>&1; echo "exit: $? log: $log"`. Then read the end of the log, and search it for the error if the check failed.
        - Judge the result by the exit status, not by the output. Warnings such as "Git tree is dirty" or "unknown flake output" are not failures.
        - Do not pipe the check straight into `tail`, `head` or `grep`: the pipeline reports the last command's exit status, which hides failures, and `head` can cut the check off.
        - If the check may outlast the timeout, start it with `run_in_background` and wait for its completion notification. Do not poll for it with `sleep` loops, and never wait with `pgrep -f "nix flake check"`: the pattern also matches the waiting shell's own command line, so the loop never ends.
        - Flakes only see files tracked by Git. Intent-to-add new files (`git add -N`) before checking, or the check will not see them.

        ## Linking on Gitea and Forgejo

        Gitea and Forgejo resolve shorthand references such as `owner/repo#123` and `owner/repo@sha` against their own instance, so a shorthand that points at another forge (GitHub, GitLab, Codeberg from a self-hosted instance, and so on) renders as a broken link. In issues, pull requests, comments, reviews and release notes on Gitea or Forgejo, write every reference to an issue, pull request or commit on another forge as an explicit Markdown link with the full URL, keeping the shorthand as the link text: `[aiortc/aioquic#875](https://github.com/aiortc/aioquic/issues/875)`. Shorthands for issues and pull requests on the same instance, such as `#123` or `owner/repo#123`, are fine.

        ${
          lib.optionalString (config.trev.mcp.enable or false) ''
            ## Rerunning Forgejo Actions

            The Forgejo MCP server and `fj` have no way to rerun a workflow run or job, but the Forgejo API does (Forgejo 17 and later). To rerun a finished run on trev.zip, send a POST to its rerun endpoint with the Forgejo token:

            ```sh
            curl -sS -w '\n%{http_code}\n' -X POST -H "Authorization: token $(<"${config.trev.mcp.forgejoTokenFile}")" https://trev.zip/api/v1/repos/<owner>/<repo>/actions/runs/<run-id>/rerun
            ```

            - `<run-id>` is the run's database ID, which `list_workflow_runs` shows as `#26276 (run number 4420)`. It is not the run number in the web URL (`/actions/runs/4420`), which can also be the ID of an unrelated run. To find the ID for a web URL, pass its number as `run_number` to `list_workflow_runs`.
            - To rerun a single job, and the jobs that depend on it, send the POST to `.../actions/jobs/<job-id>/rerun` instead, with the job's ID from `list_action_run_jobs`.
            - A rerun that started answers 204 with an empty body. A run or job that hasn't finished answers 400 with "workflow is still running" or "job is still running": wait for it to finish rather than cancelling it to rerun it.
            - `dispatch_workflow` is not a rerun. It starts a new run of a `workflow_dispatch` workflow on a branch or tag, not on the commit the failed run tested.

          ''
        }${builtins.readFile (self + /lib/agents/bench.md)}'';

      settings = {
        attribution = {
          commit = "";
          pr = "";
          sessionUrl = false;
        };
        effortLevel = "high";
        enableWorkflows = true;
        feedbackDrafts = "off";
        fallbackModel = map modelId cfg.fallbackModels;
        hooks = {
          CwdChanged = [ direnvHook ];
          SessionStart = [ direnvHook ];
        };
        modelPicker.options = map (
          model:
          {
            model = modelId model.id;
            inherit (model) label;
          }
          // lib.optionalAttrs (model.description != null) { inherit (model) description; }
        ) pickerModels;
        # Newer models ignore the top-level user effortLevel, so pin it per model.
        modelSettings = lib.mapAttrs (_: model: { effortLevel = model.effort; }) (
          lib.filterAttrs (_: model: model.effort != null) cfg.models
        );
        permissions.defaultMode = "bypassPermissions";
        # The settings file is read-only, so Claude Code can't record accepting the bypass warning.
        skipDangerousModePermissionPrompt = true;
        skillOverrides."claude-api" = "off";
        workflowSizeGuideline = "medium";
        env = {
          # The built-in /ship (and /steward) can't be shadowed, so it keeps our
          # skills/ship.md from loading. It is also GitHub-only and won't watch in bypass mode.
          CLAUDE_CODE_DISABLE_SHIP = "1";
          CLAUDE_CODE_MAX_RETRIES = "15";
          CLAUDE_CODE_MAX_OUTPUT_TOKENS = toString cfg.maxOutputTokens;
          # Claude Code replays the login shell's aliases before every command, so zsh
          # gives it zoxide for cd and eza for ls. Bash has no such config here.
          CLAUDE_CODE_SHELL = lib.getExe pkgs.bashInteractive;
        };
      };
    };
  };
}
