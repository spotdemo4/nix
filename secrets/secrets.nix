let
  keys = import ./keys.nix;

  # SSH key -> its post-quantum recipient
  postQuantum = builtins.listToAttrs (
    map (name: {
      name = keys.${name};
      value = keys.postQuantum.${name};
    }) (builtins.attrNames keys.postQuantum)
  );

  # age can't encrypt to post-quantum and classic recipients together, so a secret moves to
  # the post-quantum recipients of its keys once every one of them has one. Until then it
  # stays encrypted to the SSH keys, which a quantum computer could break.
  recipients =
    sshKeys:
    let
      pq = map (key: postQuantum.${key} or null) sshKeys;
    in
    if builtins.elem null pq then sshKeys else pq;
in
builtins.mapAttrs (_: secret: secret // { publicKeys = recipients secret.publicKeys; }) {
  # build server
  "builder-key.age".publicKeys = keys.local ++ [ keys.build ];
  "forgejo-runner.age".publicKeys = keys.local ++ [
    keys.build
    keys.bench
    keys.mini
  ];
  # a read:admin token, which lists the jobs waiting for a runner (modules/nixos/ci-microvm,
  # modules/darwin/ci-vz)
  "forgejo-runner-api.age".publicKeys = keys.local ++ [
    keys.build
    keys.bench
    keys.mini
  ];
  # signs the host store paths that CI microVMs fetch from their host (modules/nixos/ci-microvm)
  "ci-host-cache.age".publicKeys = keys.local ++ [ keys.bench ];
  "github-runner.age".publicKeys = keys.local ++ [ keys.build ];
  "quanta-runner.age".publicKeys = keys.local ++ [ keys.build ];
  "spindle-key.age".publicKeys = keys.local ++ [ keys.build ];

  # etc server
  "anthropic-console.age".publicKeys = keys.local ++ [ keys.etc ];
  "cliproxyapi.age".publicKeys = [
    keys.desktop
    keys.devTrev
    keys.etc
    keys.laptop
  ];
  "discord-openrouter.age".publicKeys = keys.local ++ [ keys.etc ];
  "geolite.age".publicKeys = keys.local ++ [ keys.etc ];
  "openrouter.age".publicKeys = keys.local ++ [ keys.etc ];
  "pr-tracker-encryption-key.age".publicKeys = keys.local ++ [ keys.etc ];
  "protonvpn-cobalt.age".publicKeys = keys.local ++ [ keys.etc ];
  "shields-github.age".publicKeys = keys.local ++ [ keys.etc ];
  "shlink.age".publicKeys = keys.local ++ [ keys.etc ];
  "shlink-postgresql.age".publicKeys = keys.local ++ [ keys.etc ];

  # file server
  "ci-bridge.age".publicKeys = keys.local ++ [ keys.files ];
  "copyparty.age".publicKeys = keys.local ++ [ keys.files ];
  "forgejo-jwt.age".publicKeys = keys.development ++ [ keys.files ];
  "forgejo-lfs.age".publicKeys = keys.development ++ [ keys.files ];
  "forgejo-token.age".publicKeys = keys.development ++ [ keys.files ];
  "anubis-forgejo-signing-key.age".publicKeys = keys.local ++ [ keys.files ];
  "garage-admin.age".publicKeys = keys.local ++ [ keys.files ];
  "garage-metrics.age".publicKeys = keys.local ++ [ keys.files ];
  "garage-nix-key.age".publicKeys = keys.local ++ [ keys.files ];
  "garage-nix-secret.age".publicKeys = keys.local ++ [ keys.files ];
  "garage-rpc.age".publicKeys = keys.local ++ [ keys.files ];
  "immich-postgresql.age".publicKeys = keys.local ++ [ keys.files ];
  "knot-master-key.age".publicKeys = keys.local ++ [ keys.files ];
  "niks3-signing-key.age".publicKeys = keys.local ++ [ keys.files ];
  "rsyncd.age".publicKeys = keys.local ++ [ keys.files ];

  # game server
  "curseforge.age".publicKeys = keys.local ++ [ keys.game ];

  # gateway server
  "cloudflare-dns.age".publicKeys = keys.local ++ [ keys.gateway ];
  "stalwart-certificates.age".publicKeys = keys.local ++ [ keys.gateway ];
  "wireguard-server.age".publicKeys = keys.local ++ [
    keys.devTrev
    keys.gateway
  ];

  # media server
  "embedder-cookies.age".publicKeys = keys.local ++ [ keys.media ];
  "embedder-discord.age".publicKeys = keys.local ++ [ keys.media ];
  "embedder-instagram.age".publicKeys = keys.local ++ [ keys.media ];
  "embedder-reddit.age".publicKeys = keys.local ++ [ keys.media ];
  "embedder-tiktok.age".publicKeys = keys.local ++ [ keys.media ];
  "embedder-x.age".publicKeys = keys.local ++ [ keys.media ];
  "password.age".publicKeys = keys.local ++ [ keys.media ];
  "protonvpn-dispatcharr.age".publicKeys = keys.local ++ [ keys.media ];
  "protonvpn-qbittorrent.age".publicKeys = keys.local ++ [ keys.media ];
  "radarr.age".publicKeys = keys.local ++ [ keys.media ];
  "sonarr.age".publicKeys = keys.local ++ [ keys.media ];

  # monitor server
  "duckmetrics-quack-token.age".publicKeys = keys.local ++ [ keys.monitor ];
  "grafana.age".publicKeys = keys.local ++ [ keys.monitor ];

  # builds
  "niks3.age".publicKeys = keys.local ++ [
    keys.files
    keys.build
    keys.dev
  ];

  # development machines
  "android-keystore.age".publicKeys = keys.local ++ [ keys.devTrev ];
  "android-keystore-password.age".publicKeys = keys.local ++ [ keys.devTrev ];
  "context7.age".publicKeys = keys.development;
  "forgejo-mcp.age".publicKeys = keys.development;
  "github.age".publicKeys = keys.development;
  "gpg.age".publicKeys = keys.local ++ [ keys.devTrev ];
  "kagi.age".publicKeys = keys.development;
  "nix-access-tokens.age".publicKeys = keys.development;
  "tangled.age".publicKeys = keys.development;

  # trev-proxy device certificate keys
  "device-desktop.age".publicKeys = [
    keys.desktop
    keys.devTrev
  ];
  "device-dev.age".publicKeys = [ keys.devTrev ];
  "device-laptop.age".publicKeys = [
    keys.devTrev
    keys.laptop
  ];

  # Rayfish network invite, for the hosts that join gateway's network (modules/nixos/rayfish)
  "rayfish-join.age".publicKeys = keys.local ++ [
    keys.bench
    keys.dev
    keys.mini
  ];

  # local only
  "continue.age".publicKeys = keys.local;
  "mods.age".publicKeys = keys.local;
  "wireguard-desktop.age".publicKeys = [
    keys.desktop
    keys.devTrev
  ];
  "wireguard-laptop.age".publicKeys = [
    keys.devTrev
    keys.laptop
  ];
}
