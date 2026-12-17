{ inputs, ... }:
{
  nix = {
    # Pin `nix shell nixpkgs#...` and `nix run nixpkgs#...` to the nixpkgs locked in
    # flake.nix:24 / flake.lock:399 instead of Determinate's flakehub
    # https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1 which is
    # injected via /etc/nix/nix.conf:7 extra-nix-path and
    # /etc/nix/registry.json:1 / .direnv/.../determinate/modules/nixos.nix:33
    # Determinate guards with `mkIf (config.nix.registry.nixpkgs.flake or null == null)`
    # so a normal assignment (priority 100) overrides its mkPreferable 750.
    registry.nixpkgs.flake = inputs.nixpkgs;

    settings = {
      # Pin legacy `nix-shell -p ...`, `nix-shell '<nixpkgs>'` and `import <nixpkgs>`
      # which resolve via NIX_PATH / nix.settings.nix-path, not the
      # flake registry. Without this, nix-shell uses Determinate's
      # extra-nix-path=nixpkgs=flake:https://flakehub.com/...
      nix-path = [ "nixpkgs=${inputs.nixpkgs}" ];

      # Merged with the per-host `experimental-features` lists in hosts/*/configuration.nix
      experimental-features = [
        "ca-derivations"
        "dynamic-derivations"
        "recursive-nix"
      ];

      # Derivations that use recursive Nix must declare
      # `requiredSystemFeatures = [ "recursive-nix" ]`, and the NixOS module sets
      # `system-features` explicitly, so Nix never adds it on its own.
      # `extra-` appends to that default instead of replacing it.
      extra-system-features = [ "recursive-nix" ];
    };
  };

}
