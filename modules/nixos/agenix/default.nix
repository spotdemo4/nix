# Gives each host a post-quantum age identity for agenix, generated on activation like sshd's
# host keys. Secrets encrypted only to SSH keys are X25519 underneath, which a quantum
# computer could break, and this repository and keys.nix are public.
#
# age can't encrypt to post-quantum and classic recipients together, so the SSH keys stay
# identities too, for the secrets still encrypted to them (see secrets/secrets.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.trev.agenix;

  generate = pkgs.writeShellApplication {
    name = "agenix-generate-identity";
    runtimeInputs = with pkgs; [
      age
      coreutils
    ];
    text = builtins.readFile ../../../lib/agenix/generate-identity.sh;
  };
  generateCommand = "${lib.getExe generate} ${lib.escapeShellArg cfg.identity}";

  # agenix only adds its activation scripts or service on hosts with secrets, and decrypts in
  # a service instead of activation scripts when users come from sysusers
  hasSecrets = config.age.secrets != { };
  sysusers = config.systemd.sysusers.enable || config.services.userborn.enable;
in
{
  options.trev.agenix = {
    identity = lib.mkOption {
      type = lib.types.str;
      default = "/etc/age/identity.txt";
      description = ''
        Post-quantum age identity that decrypts this host's secrets. `age-keygen -y` prints
        its recipient, for secrets/keys.nix.
      '';
    };

    generateIdentity = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to generate the identity on activation when it doesn't exist.";
    };

    sshIdentities = lib.mkOption {
      type = with lib.types; listOf str;
      default = lib.optionals config.services.openssh.enable (
        map (key: key.path) (
          lib.filter (key: key.type == "rsa" || key.type == "ed25519") config.services.openssh.hostKeys
        )
      );
      defaultText = lib.literalExpression "the RSA and Ed25519 keys of services.openssh.hostKeys";
      description = "SSH keys that decrypt the secrets not yet encrypted to post-quantum recipients.";
    };
  };

  config = lib.mkMerge [
    {
      age.identityPaths = [ cfg.identity ] ++ cfg.sshIdentities;
    }

    # also on hosts without secrets yet, so their recipient is there to add for the first one
    (lib.mkIf cfg.generateIdentity {
      system.activationScripts.agenixIdentity = {
        text = generateCommand;
        deps = [ "specialfs" ];
      };
    })

    (lib.mkIf (cfg.generateIdentity && hasSecrets && !sysusers) {
      system.activationScripts.agenixNewGeneration.deps = [ "agenixIdentity" ];
    })

    (lib.mkIf (cfg.generateIdentity && hasSecrets && sysusers) {
      systemd.services.agenix-install-secrets.serviceConfig.ExecStartPre = generateCommand;
    })
  ];
}
