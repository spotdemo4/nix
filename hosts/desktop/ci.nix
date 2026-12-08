# Runs Forgejo CI jobs on the desktop's second CCD while it isn't needed, each in a VM.
#
# - Every job runs in a fresh microVM (./ci-vm.nix) with a kernel of its own. Jobs used to
#   run in privileged containers on the desktop's kernel, which gave them root on the
#   desktop, and gave their nix builds the desktop's build user UIDs: the desktop's
#   nix-daemon kills every process of a build user before it builds with it, so local
#   builds killed CI's.
# - The VMs run on CCD1 (CPUs 8-15 and their SMT siblings), so games keep CCD0's L3 cache to
#   themselves. They get high CPU priority there, so the desktop can't starve a running job:
#   whatever else wants CCD1 mostly gets pushed onto CCD0.
# - Each worker runs one VM at a time, on 2 cores of its own like the build host's runners,
#   so concurrent jobs can't starve each other's tests, and under a memory cap of its own.
# - Workers ask Forgejo for waiting jobs they can take, and only start a VM for one, which
#   runs `forgejo-runner one-job --handle` for exactly that job. Each VM gets a runner
#   registration that Forgejo deletes after its one job, so a job that reads it can't use
#   it to take other jobs, and their secrets.
# - Workers only start a job while the desktop leaves their cores idle, and not once hypridle
#   has marked the user idle (it suspends 25 minutes later), so jobs have time to finish.
# - The VMs reach the internet through NAT, but not the desktop, the LAN, the tailnet, the
#   WireGuard network or each other.
# - The runner takes the same labels as the build host's, so the desktop picks up whatever
#   the build host hasn't taken yet.
# - Stopping a worker (including on a deploy that changes it) shuts its VM down, which
#   cancels its job.
{
  config,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  # one slot per worker, on CCD1: 2 physical cores and their SMT siblings each
  slotCPUs = [
    "8-9,24-25"
    "10-11,26-27"
    "12-13,28-29"
    "14-15,30-31"
  ];
  workers = lib.length slotCPUs;
  # each slot's memory cap, like the build host's runners; ./ci-vm.nix's memory fits in it
  slotMemoryGiB = 8;
  # seconds a worker waits after finding no job, or while its cores are busy
  pollInterval = 10;
  # a worker only asks for a job when the desktop used at most this percent of its cores
  # over the sample
  maxBusy = 25;
  sampleSeconds = 5;
  # longer than the runner's own 3 hour job timeout, so it can report the job as failed
  jobTimeout = "4h";

  # Workers run as root, to read hypridle's idle file in the user's private runtime
  # directory and to create the VMs' tap devices. QEMU drops to its own user once started.
  # The hypridle home-manager module keeps this file in its runtime directory while idle.
  idleUser = "trev";
  idleFile = "idle";
  vmUser = "desktop-ci";
  stateDir = "/var/lib/desktop-ci";
  claims = "/run/desktop-ci";
  url = "https://trev.zip/";
  labels = (import (self + /lib/forgejo-runner/labels.nix) { inherit lib; }).forgejo;
  slice = slot: "ci-${toString slot}.slice";

  # Each slot's VM is alone on a tap device, with a /30 of this /16
  subnet = "10.233.0.0/16";
  hostAddress = slot: "10.233.${toString slot}.1";
  guestAddress = slot: "10.233.${toString slot}.2";
  tap = slot: "ci-tap${toString slot}";
  # what the VMs may not reach through the desktop: the LAN, the WireGuard network, the
  # tailnet, link-local addresses, multicast, and the other VMs
  privateRanges = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/4"
  ];

  vm =
    (inputs.nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs self; };
      modules = [
        inputs.microvm.nixosModules.microvm
        ./ci-vm.nix
        { nixpkgs.hostPlatform = pkgs.stdenv.hostPlatform.system; }
      ];
    }).config.microvm.declaredRunner;

  worker =
    slot: cpus:
    pkgs.writeShellApplication {
      name = "desktop-ci-worker-${toString slot}";
      runtimeInputs = with pkgs; [
        coreutils
        curl
        forgejo-runner
        gnused
        gnutar
        iproute2
        jq
        procps
      ];
      runtimeEnv = {
        URL = url;
        RUNNER_NAME = "${config.networking.hostName}-${toString slot}";
        LABELS = lib.concatStringsSep "," labels;
        REGISTRATION_TOKEN = config.age.secrets.forgejo-runner.path;
        API_TOKEN = config.age.secrets.desktop-ci-api.path;
        STATE = "${stateDir}/${toString slot}";
        CLAIMS = claims;
        RUNNER = vm;
        TAP = tap slot;
        HOST_ADDRESS = "${hostAddress slot}/30";
        GUEST_ADDRESS = "${guestAddress slot}/30";
        GATEWAY = hostAddress slot;
        JOB_TIMEOUT = jobTimeout;
        CPUS = cpus;
        MAX_BUSY = maxBusy;
        SAMPLE = sampleSeconds;
        IDLE_USER = idleUser;
        IDLE_FILE = idleFile;
        INTERVAL = pollInterval;
        WORKERS = workers;
      };
      text = builtins.readFile ./ci-worker.sh;
    };
in
{
  age.secrets = {
    # registers the VMs' one-job runners, like the build host's runners register
    forgejo-runner.file = self + /secrets/forgejo-runner.age;
    # a read:admin token, to list the jobs waiting for a runner
    desktop-ci-api.file = self + /secrets/desktop-ci-api.age;
  };

  users = {
    users.${vmUser} = {
      isSystemUser = true;
      group = vmUser;
    };
    groups.${vmUser} = { };
  };

  # CPU weight only counts against sibling cgroups, so ci.slice sits at the top level, next
  # to user.slice (the desktop session) and system.slice, which both have the default 100.
  # The ci-N slots nest under it.
  systemd.slices = {
    # 10x the default CPU weight, and a memory cap so jobs can't push the desktop into OOM.
    # There's no MemoryHigh here: throttling is shared by every slot under it, so one job
    # stuck over it stalled all of them. The slots' own caps add up to this one.
    ci.sliceConfig = {
      CPUWeight = 1000;
      MemoryMax = "${toString (workers * slotMemoryGiB)}G";
    };
  }
  // lib.listToAttrs (
    lib.imap1 (
      slot: cpus:
      lib.nameValuePair "ci-${toString slot}" {
        sliceConfig = {
          AllowedCPUs = cpus;
          MemoryMax = "${toString slotMemoryGiB}G";
        };
      }
    ) slotCPUs
  );

  # the workers claim jobs here, so two of them don't start a VM for the same one
  systemd.tmpfiles.rules = [ "d ${claims} 0700 root root 1d" ];

  systemd.services = lib.listToAttrs (
    lib.imap1 (
      slot: cpus:
      lib.nameValuePair "desktop-ci-${toString slot}" {
        description = "Desktop CI worker ${toString slot}";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "network-online.target"
          "firewall.service"
        ];
        environment.SLOT = toString slot;
        serviceConfig = {
          Slice = slice slot;
          ExecStart = lib.getExe (worker slot cpus);
          StateDirectory = "desktop-ci/${toString slot}";
          StateDirectoryMode = "0700";
          Restart = "always";
          RestartSec = 10;
          # Only the worker gets SIGTERM, and shuts its VM down so the guest's runner can
          # cancel its job; systemd kills what's left once TimeoutStopSec is up
          KillMode = "mixed";
          TimeoutStopSec = 150;
        };
      }
    ) slotCPUs
  );

  networking = {
    networkmanager.unmanaged = [ "interface-name:ci-tap*" ];
    firewall = {
      extraCommands = ''
        # The VMs may not reach the desktop itself
        ip46tables -w -I nixos-fw -i ci-tap+ -j nixos-fw-refuse

        # They may reach the internet, but no private addresses
        iptables -w -N desktop-ci-fwd 2>/dev/null || iptables -w -F desktop-ci-fwd
        iptables -w -C FORWARD -j desktop-ci-fwd 2>/dev/null || iptables -w -I FORWARD -j desktop-ci-fwd
        iptables -w -A desktop-ci-fwd -o ci-tap+ -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        iptables -w -A desktop-ci-fwd -o ci-tap+ -j DROP
        ${lib.concatMapStrings (range: ''
          iptables -w -A desktop-ci-fwd -i ci-tap+ -d ${range} -j DROP
        '') privateRanges}
        iptables -w -A desktop-ci-fwd -i ci-tap+ -j ACCEPT

        # They have no IPv6 to forward
        ip6tables -w -N desktop-ci-fwd 2>/dev/null || ip6tables -w -F desktop-ci-fwd
        ip6tables -w -C FORWARD -j desktop-ci-fwd 2>/dev/null || ip6tables -w -I FORWARD -j desktop-ci-fwd
        ip6tables -w -A desktop-ci-fwd -i ci-tap+ -j DROP
        ip6tables -w -A desktop-ci-fwd -o ci-tap+ -j DROP

        iptables -w -t nat -N desktop-ci-nat 2>/dev/null || iptables -w -t nat -F desktop-ci-nat
        iptables -w -t nat -C POSTROUTING -j desktop-ci-nat 2>/dev/null || iptables -w -t nat -A POSTROUTING -j desktop-ci-nat
        iptables -w -t nat -A desktop-ci-nat -s ${subnet} ! -d ${subnet} -j MASQUERADE
      '';
      extraStopCommands = ''
        for cmd in iptables ip6tables; do
          $cmd -w -D FORWARD -j desktop-ci-fwd 2>/dev/null || true
          $cmd -w -F desktop-ci-fwd 2>/dev/null || true
          $cmd -w -X desktop-ci-fwd 2>/dev/null || true
        done
        iptables -w -t nat -D POSTROUTING -j desktop-ci-nat 2>/dev/null || true
        iptables -w -t nat -F desktop-ci-nat 2>/dev/null || true
        iptables -w -t nat -X desktop-ci-nat 2>/dev/null || true
      '';
    };
  };
  boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = true;
}
