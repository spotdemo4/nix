# trev's post-quantum age identity, for home-manager's agenix and for editing secrets with
# `secret`. On desktop, htpc and laptop, the system's agenix decrypts with it too
# (trev.agenix.identity). Like the system's, it's generated on activation, and the SSH key
# stays an identity for the secrets still encrypted to it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  identity = "${config.xdg.configHome}/age/identity.txt";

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
  age.identityPaths = [
    identity
    "${config.home.homeDirectory}/.ssh/id_ed25519"
  ];

  home.activation.agenixIdentity = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe generate} ${lib.escapeShellArg identity}
  '';
}
