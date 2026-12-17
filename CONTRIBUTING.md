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

with [statix](https://github.com/oppiliappan/statix) and [deadnix](https://github.com/astro/deadnix):

```sh
statix check
deadnix
```

### build

```sh
nix build .#nixosConfigurations.<host>.config.system.build.toplevel
nix build .#darwinConfigurations.<host>.system
```
