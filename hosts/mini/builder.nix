# Lets the desktop, laptop and htpc build aarch64-darwin derivations here, over SSH as `builder`,
# as they build x86_64-linux ones on the build host.
{
  lib,
  pkgs,
  self,
  ...
}:
let
  user = "builder";
  keys = import (self + /secrets/keys.nix);
in
{
  users = {
    knownUsers = [ user ];
    users.${user} = {
      # a free system-range UID: _nixbld* take 351-382 and Rosetta's _oahd 441
      uid = 450;
      description = "remote build user";
      # zsh reads nix-darwin's /etc/zshenv, which puts nix-daemon on the PATH of the
      # non-interactive SSH sessions `ssh-ng://` runs it in
      shell = "/bin/zsh";
      # the key in secrets/builder-key.age, which the clients' nix-daemons connect with
      openssh.authorizedKeys.keys = keys.local ++ [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJPQ+mXNZQNbbFOQhk8t1uwgFk0FOgPRd70PL4mBjdml"
      ];
    };
  };

  # Builds from clients bring paths that nobody signed
  determinateNix.customSettings.trusted-users = [ user ];

  system.activationScripts.postActivation.text = ''
    # Remote Login only lets in members of com.apple.access_ssh (through admin, for trev)
    if ! /usr/sbin/dseditgroup -o checkmember -m ${user} com.apple.access_ssh &>/dev/null; then
      echo "letting ${user} log in over SSH..." >&2
      /usr/sbin/dseditgroup -o edit -a ${user} -t user com.apple.access_ssh
    fi

    # The daemon reads trusted-users when it starts, and switching doesn't restart it. This
    # stops the builds running in it, which updates wait for CI jobs to finish to avoid.
    if ! /usr/bin/sudo --user=${user} --set-home -- /nix/var/nix/profiles/default/bin/nix \
      store info --json 2>/dev/null | ${lib.getExe pkgs.jq} -e .trusted >/dev/null; then
      echo "restarting the Nix daemon, so it trusts ${user}..." >&2
      /bin/launchctl kickstart -k system/systems.determinate.nix-daemon
    fi
  '';
}
