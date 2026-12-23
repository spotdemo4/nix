{
  description = "trev's config flake";

  nixConfig = {
    extra-substituters = [
      "https://nix.trev.zip"
      "https://install.determinate.systems"
      "https://nix-community.cachix.org"
    ];
    extra-trusted-public-keys = [
      "trev:I39N/EsnHkvfmsbx8RUW+ia5dOzojTQNCTzKYij1chU="
      "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  inputs = {
    systems = {
      url = "github:spotdemo4/systems";
    };
    nixpkgs = {
      url = "github:nixos/nixpkgs/nixos-unstable";
    };

    # quadlet nix
    quadlet-nix = {
      url = "github:SEIAROTg/quadlet-nix";
    };

    # determinate nix
    determinate = {
      url = "github:DeterminateSystems/determinate/v3.25.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nix-darwin
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # home manager
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nix user repository
    nur = {
      url = "github:nix-community/NUR";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # catppuccin nix
    catppuccin = {
      url = "github:catppuccin/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # catppuccin zed icons
    catppuccin-zed-icons = {
      url = "github:spotdemo4/zed-icons";
      flake = false;
    };

    # niks3
    niks3 = {
      url = "github:Mic92/niks3/v1.19.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # agenix
    agenix = {
      url = "github:ryantm/agenix/0.18.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # microvm.nix, for the desktop's CI job VMs
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nix vscode extensions
    nix4vscode = {
      url = "github:nix-community/nix4vscode";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
      };
    };

    # trev's repository
    trevpkgs = {
      url = "github:spotdemo4/trevpkgs";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
      };
    };

    # zen browser
    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        home-manager.follows = "home-manager";
      };
    };

    # trevbar
    trevbar = {
      url = "git+https://trev.zip/llc/trevbar?ref=refs/tags/v0.9.2&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # trev-proxy
    trev-proxy = {
      url = "git+https://trev.zip/llc/trev-proxy?ref=refs/tags/v0.9.4&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # nix-progress
    nix-progress = {
      url = "git+https://trev.zip/llc/nix-progress?ref=refs/tags/v0.3.0&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # claude-unstuck
    claude-unstuck = {
      url = "git+https://trev.zip/llc/claude-unstuck?ref=refs/tags/v0.1.2&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # claude-caffeine
    claude-caffeine = {
      url = "git+https://trev.zip/llc/claude-caffeine?ref=refs/tags/v0.1.2&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # ci-bridge
    ci-bridge = {
      url = "git+https://trev.zip/llc/ci-bridge?ref=refs/tags/v0.3.6&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # certv6
    certv6 = {
      url = "git+https://trev.zip/llc/certv6?ref=refs/tags/v0.3.1&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };

    # tangled knot
    tangled = {
      url = "git+https://tangled.org/did:plc:j5hmlfdrwkvtxm7cjmu7j2is?ref=refs/tags/v1.20.2&shallow=1";
      # Keeps its own nixpkgs, which its Rust toolchain is pinned against.
      # Renovate only finds the URL when it comes first in the block.
    };

    # tangled cli
    tg = {
      url = "github:alyraffauf/tg/v0.14.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # trevdesk
    trevdesk = {
      url = "git+https://trev.zip/llc/TrevDesk?ref=refs/tags/v0.7.2&shallow=1";
      inputs = {
        systems.follows = "systems";
        nixpkgs.follows = "nixpkgs";
        trevpkgs.follows = "trevpkgs";
      };
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nix-darwin,
      quadlet-nix,
      determinate,
      home-manager,
      nur,
      catppuccin,
      niks3,
      trevpkgs,
      agenix,
      ...
    }@inputs:

    let
      # Hosts with a darwin-configuration.nix run nix-darwin, the rest NixOS
      hosts = nixpkgs.lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./hosts);
      isDarwin = hostname: builtins.pathExists ./hosts/${hostname}/darwin-configuration.nix;
    in
    trevpkgs.libs.mkFlake (
      system: pkgs: {

        # nixos-rebuild switch --flake .#<host>
        nixosConfigurations = nixpkgs.lib.mapAttrs (
          hostname: _:
          nixpkgs.lib.nixosSystem {
            specialArgs = {
              inherit inputs self hostname;
            };
            modules = [
              determinate.nixosModules.default
              agenix.nixosModules.default
              catppuccin.nixosModules.catppuccin
              home-manager.nixosModules.home-manager
              quadlet-nix.nixosModules.quadlet
              niks3.nixosModules.default
              niks3.nixosModules.niks3-auto-upload
              nur.modules.nixos.default
              trevpkgs.nixosModules.overlay
              ./modules/nixos/agenix
              ./modules/nixos/ci-microvm
              ./modules/nixos/journald-upload
              ./modules/nixos/nix
              ./modules/nixos/nscd
              ./modules/nixos/podman
              ./modules/nixos/proxy
              ./hosts/${hostname}/configuration.nix
            ];
          }
        ) (nixpkgs.lib.filterAttrs (hostname: _: !isDarwin hostname) hosts);

        # darwin-rebuild switch --flake .#<host>
        darwinConfigurations = nixpkgs.lib.mapAttrs (
          hostname: _:
          nix-darwin.lib.darwinSystem {
            specialArgs = {
              inherit inputs self hostname;
            };
            modules = [
              determinate.darwinModules.default
              agenix.darwinModules.default
              ./modules/darwin/agenix
              ./modules/darwin/ci-macos
              ./modules/darwin/ci-vz
              ./hosts/${hostname}/darwin-configuration.nix
            ];
          }
        ) (nixpkgs.lib.filterAttrs (hostname: _: isDarwin hostname) hosts);

        # nix develop [#...]
        devShells = {
          default = pkgs.mkShell {
            shellHook = pkgs.trev.shellhook.ref;
            packages = with pkgs; [
              podlet
              (pkgs.writeShellApplication {
                name = "secret";
                runtimeInputs = [
                  agenix.packages.${system}.default
                  pkgs.jq
                ];
                text = builtins.readFile ./lib/agenix/secret.sh;
              })

              # nix
              nixd
              nil
              nixfmt
              statix
              deadnix

              vscode-json-languageserver # json
              yaml-language-server # yaml
              tombi # toml
              lua # lua
              shellcheck # shell
              ruff # python
              pyright # python
              action-validator # actions
              zizmor # actions
              oxfmt # format

              # util
              treefmt
            ];
          };

          update = pkgs.mkShell {
            packages = with pkgs; [
              trev.renovate
              nodejs_24
            ];
          };

          vulnerable = pkgs.mkShell {
            packages = with pkgs; [
              flake-checker # nix
              zizmor # actions
            ];
          };
        };

        # nix flake check
        checks = pkgs.trev.libs.mkChecks {
          nix-lint = {
            root = ./.;
            filter = file: file.hasExt "nix";
            packages = with pkgs; [
              statix
              deadnix
            ];
            script = ''
              statix check .
              deadnix --fail .
            '';
          };

          config = {
            root = ./.;
            filter =
              file:
              file.hasExt "json"
              || file.hasExt "jsonc"
              || file.hasExt "yaml"
              || file.hasExt "toml"
              || file.hasExt "md"
              || file.hasExt "mjs"
              || file.hasExt "ts"
              || file.hasExt "tsx";
            packages = with pkgs; [
              oxfmt
            ];
            script = ''
              oxfmt --check
            '';
          };

          scripts = {
            root = ./.;
            filter = file: file.hasExt "sh";
            packages = with pkgs; [
              shellcheck
            ];
            script = ''
              shellcheck "$file"
            '';
          };

          javascript = {
            root = ./.forgejo/actions/build;
            packages = with pkgs; [
              nodejs_24
            ];
            script = ''
              node --test index.test.mjs
            '';
          };

          forgejo-pr-wait = ./modules/home-manager/claude/forgejo-pr-wait;

          secrets = {
            root = ./secrets;
            packages = [
              (pkgs.writeShellApplication {
                name = "check-recipients";
                runtimeInputs = with pkgs; [
                  coreutils
                  gnused
                  jq
                ];
                text = builtins.readFile ./lib/agenix/check-recipients.sh;
              })
            ];
            script = ''
              check-recipients ${
                pkgs.writeText "secrets.json" (
                  builtins.toJSON (builtins.mapAttrs (_: secret: secret.publicKeys) (import ./secrets/secrets.nix))
                )
              }
            '';
          };

          actions-fj = {
            root = ./.forgejo/workflows;
            filter = file: file.hasExt "yaml";
            packages = with pkgs; [
              forgejo-runner
              zizmor
            ];
            script = ''
              forgejo-runner validate --workflow --path "$file"
              zizmor --offline "$file"
            '';
          };

          actions = {
            root = ./.forgejo/actions;
            filter = file: file.name == "action.yaml";
            packages = with pkgs; [
              forgejo-runner
              zizmor
            ];
            script = ''
              forgejo-runner validate --action --path "$file"
              zizmor --offline "$file"
            '';
          };

          nix = {
            root = ./.;
            filter = file: file.hasExt "nix";
            packages = with pkgs; [
              nixfmt
            ];
            script = ''
              nixfmt --check "$file"
            '';
          };

          python = {
            root = ./.;
            filter = file: file.hasExt "py";
            packages = with pkgs; [
              ruff
              pyright
            ];
            script = ''
              ruff format --check "$file"
              ruff check "$file"
              pyright "$file"
            '';
          };

          lua =
            let
              # The editor config, with Hyprland's stubs from the store instead of the profile
              luarc = pkgs.writeText "luarc.json" (
                builtins.toJSON (
                  pkgs.lib.recursiveUpdate (builtins.fromJSON (builtins.readFile ./.luarc.json)) {
                    workspace.library = [ "${pkgs.hyprland}/share/hypr/stubs" ];
                  }
                )
              );
            in
            {
              root = ./.;
              filter = file: file.hasExt "lua";
              packages = with pkgs; [
                lua-language-server
              ];
              script = ''
                lua-language-server --check . --configpath=${luarc} --logpath="$TMPDIR/lua-language-server"
              '';
            };

          renovate-fj = {
            root = ./.forgejo;
            files = ./.forgejo/renovate.jsonc;
            packages = with pkgs; [
              trev.renovate
            ];
            script = ''
              renovate-config-validator renovate.jsonc
            '';
          };
        };

        # nix fmt
        formatter = pkgs.treefmt.withConfig {
          configFile = ./treefmt.toml;
          runtimeInputs = with pkgs; [
            nixfmt
            oxfmt
            ruff
          ];
        };

        inherit (trevpkgs) schemas;
      }
    );
}
