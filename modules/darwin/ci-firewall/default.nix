# pf rules for the CI VMs on a Mac (modules/darwin/ci-vz, modules/darwin/ci-macos), which get
# their address from Virtualization.framework's NAT. That NAT would let them reach the host,
# the LAN and other private networks (a tailnet) too. These rules stop that; the workers load
# them before each VM, and start none without them.
#
# - vmnet isolates the VMs on the NAT network from each other, but not from ARP spoofing.
# - The host may SSH into the VMs, which ./ci-macos's image builds do.
{ lib, pkgs, ... }:
let
  # The pf anchor the rules go in: the main ruleset macOS loads at boot evaluates every
  # anchor under com.apple, in the order of their names, and quick rules end the evaluation
  anchor = "com.apple/100.ci-vms";
  # Virtualization.framework's NAT network, on the bridge vmnet creates for it
  bridge = "bridge100";
  subnet = "192.168.64.0/24";
  hostAddress = "192.168.64.1";
  privateRanges = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/4"
  ];

  # The VMs may ask the host for an address, but reach nothing else of it, nor private
  # networks, nor anything over IPv6, which the guests don't use. The state of the host's
  # SSH connections lets their replies through.
  rules = pkgs.writeText "ci-vms.pf.conf" ''
    pass in quick on ${bridge} inet proto udp from any port 68 to { ${hostAddress}, 255.255.255.255 } port 67
    pass out quick on ${bridge} inet proto tcp from ${hostAddress} to ${subnet} port 22 keep state
    block drop in quick inet from ${subnet} to { ${lib.concatStringsSep ", " privateRanges} }
    block drop in quick on ${bridge} inet6 all
  '';
in
{
  options.trev.ciFirewall = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    description = "Command, run as root, that loads the CI VMs' pf rules and enables pf.";
  };

  config.trev.ciFirewall = pkgs.writeShellApplication {
    name = "ci-firewall";
    runtimeInputs = [ pkgs.gnugrep ];
    text = ''
      # Without the main ruleset's anchor point, the anchor's rules would never be evaluated
      if ! /sbin/pfctl -s rules 2>/dev/null | grep -qF 'anchor "com.apple/*"'; then
        echo "error: pf's main ruleset has no com.apple anchor point, so the VMs can't be firewalled" >&2
        exit 1
      fi
      # pfctl warns about -f flushing the main ruleset every time, even into an anchor
      if ! output=$(/sbin/pfctl -a ${anchor} -f ${rules} 2>&1); then
        echo "$output" >&2
        exit 1
      fi
      if ! /sbin/pfctl -a ${anchor} -s rules 2>/dev/null | grep -q '^block'; then
        echo "error: the VMs' pf rules didn't load" >&2
        exit 1
      fi
      # Each user of pf enables it with a reference of its own, which this keeps
      if ! /sbin/pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'; then
        /sbin/pfctl -q -E
      fi
    '';
  };
}
