# nix-darwin counterpart of modules/nixos/agenix: a post-quantum age identity for agenix,
# generated on activation, with the SSH host keys kept for the secrets still encrypted to them.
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
      default = [
        "/etc/ssh/ssh_host_ed25519_key"
        "/etc/ssh/ssh_host_rsa_key"
      ];
      description = "SSH keys that decrypt the secrets not yet encrypted to post-quantum recipients.";
    };
  };

  config = {
    age.identityPaths = [ cfg.identity ] ++ cfg.sshIdentities;

    # before activation reloads agenix's launchd daemon, which decrypts the secrets when it loads
    system.activationScripts.preActivation.text = lib.mkIf cfg.generateIdentity ''
      ${lib.getExe generate} ${lib.escapeShellArg cfg.identity}
    '';
  };
}
