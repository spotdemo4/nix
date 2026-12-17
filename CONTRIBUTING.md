# contributing

## requirements

- [nix](https://nixos.org/)

## getting started

```sh
nix develop
```

with [direnv](https://direnv.net/):

```sh
direnv allow
```

### format

```sh
nix fmt
```

### check

```sh
nix flake check
```

with [deadnix](https://github.com/astro/deadnix):

```sh
deadnix
```

### build

```sh
nix build .#nixosConfigurations.<host>.config.system.build.toplevel
nix build .#darwinConfigurations.<host>.system
```
