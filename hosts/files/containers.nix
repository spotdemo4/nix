{
  config,
  self,
  ...
}:
let
  inherit (config.virtualisation.quadlet) networks;
in
{
  imports = [
    (self + /modules/container/anubis)
    (self + /modules/container/copyparty)
    (self + /modules/container/forgejo)
    (self + /modules/container/garage)
    (self + /modules/container/immich)
    (self + /modules/container/immich-postgresql)
    (self + /modules/container/portainer-agent)
    (self + /modules/container/rsyncd)
    (self + /modules/container/syncthing)
    (self + /modules/container/valkey)
  ];

  virtualisation.quadlet = {
    secrets = {
      immich-postgresql.file = toString (self + /secrets/immich-postgresql.age);
    };
  };

  trev.containers = {
    anubis = {
      enable = true;
      instances.forgejo = {
        enable = true;
        domain = "trev.zip";
        hostIp = "10.10.10.113";
        target = "http://forgejo:3000";
        policyFile = self + /modules/container/anubis/forgejo.yaml;
        signingKeySecret = {
          ref = "anubis-forgejo-signing-key";
          file = self + /secrets/anubis-forgejo-signing-key.age;
        };
      };
    };

    copyparty.enable = true;
    forgejo = {
      enable = true;
      # Anubis fronts Forgejo.
      routed = false;
    };
    garage.enable = true;
    immich.enable = true;

    immich-postgresql = {
      enable = true;
      networks = [ networks.immich.ref ];
      passwordSecret = config.virtualisation.quadlet.secrets.immich-postgresql;
    };

    portainer-agent.enable = true;
    rsyncd.enable = true;
    syncthing.enable = true;

    valkey = {
      enable = true;
      instances.immich = {
        enable = true;
        networks = [ networks.immich.ref ];
      };
    };
  };
}
