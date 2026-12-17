# Splits the CPU into a housekeeping core and dedicated benchmark cores.
#
# - Everything systemd starts (services, ssh sessions, nix builds) defaults to
#   the housekeeping core; `bench-run` moves a command onto free benchmark cores.
# - IRQs and unbound kernel work stay on the housekeeping core.
# - resctrl gives every core its own slice of the shared L3 cache.
# - Boost is disabled so a core's clock doesn't depend on how busy the others are.
# - CI jobs borrow the benchmark cores through bench-run while no benchmark needs them (ci.nix).
{ lib, pkgs, ... }:
let
  # Ryzen 7 5800X: 8 cores, CPU N and CPU N+8 are the SMT threads of core N
  smtOffset = 8;
  housekeepingCore = 0;
  benchCores = lib.range 1 7;

  # Caps each core's memory bandwidth (GB/s), or null to leave it uncapped
  memoryBandwidthPerCore = null;

  cpusOf = core: [
    core
    (core + smtOffset)
  ];
  cpuList = cores: lib.concatMapStringsSep "," toString (lib.concatMap cpusOf cores);
  housekeepingCpus = cpuList [ housekeepingCore ];
  benchCpus = cpuList benchCores;

  lockDir = "/run/bench-run";
  lockFile = core: "${lockDir}/core${toString core}.lock";

  # resctrl groups as name=cpus, the first being the default group (housekeeping)
  resctrlGroups = [
    "default=${housekeepingCpus}"
  ]
  ++ map (core: "core${toString core}=${cpuList [ core ]}") benchCores;

  resctrlSetup = pkgs.writeShellApplication {
    name = "resctrl-setup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text =
      lib.replaceStrings
        [ "@groups@" "@memoryBandwidth@" ]
        [
          (lib.escapeShellArgs resctrlGroups)
          (
            # AMD expresses memory bandwidth limits in 1/8 GB/s
            if memoryBandwidthPerCore == null then "" else toString (memoryBandwidthPerCore * 8)
          )
        ]
        (builtins.readFile ./resctrl-setup.sh);
  };

  # How to use this host, shown at login and by `bench-run --help`, since agents running
  # `ssh bench <command>` never see the login message
  guide =
    let
      first = toString (lib.head benchCores);
      last = toString (lib.last benchCores);
    in
    ''
      Benchmark host: run benchmarks with bench-run, not directly.

        bench-run -- hyperfine './old' './new'   pin to 1 free core (both SMT threads)
        bench-run -c 4 -- cargo bench            reserve 4 cores for multi-threaded code
        bench-run --status                       show which cores are busy, by what, and the queue

      - Cores ${first}-${last} are for benchmarks, each with its own slice of the L3 cache.
        bench-run waits until enough are free. Waiting benchmarks start in the order they
        arrived, so a small benchmark waits behind a larger one that arrived first.
      - Everything else, this shell included, runs on core ${toString housekeepingCore} (CPUs ${housekeepingCpus}).
        Use bench-run -c ${toString (lib.length benchCores)} or taskset -c 0-15 for a fast build.
      - Boost is off, so clocks are fixed: compare relative %, not absolute times.
      - Only compare results that used the same core count.
      - Cores stay reserved until the command and everything it started exit.
      - CI jobs use the benchmark cores when no benchmark needs them. A benchmark waits for
        running CI jobs to finish, and CI starts no new jobs until every benchmark has exited.
        bench-run -t 30m gives up after 30 minutes instead of waiting indefinitely.

      Getting code here: build it on your own x86_64-linux machine and copy the result
      over with nix, instead of building here on the housekeeping core.

        # ../old: e.g. a git worktree of the old revision
        old=$(nix build --no-link --print-out-paths ../old#foo)
        new=$(nix build --no-link --print-out-paths .#foo)
        nix copy -s --to ssh-ng://bench "$old" "$new"
        ssh bench "bench-run -- hyperfine '$old/bin/foo --flag' '$new/bin/foo --flag'"

      - nix copy -s (--substitute-on-destination) fetches what it can from binary caches
        here instead of uploading it.
      - Quote the remote command as a whole, as above: ssh joins its arguments with spaces,
        so each hyperfine command needs its own quotes inside them.
      - Copied paths aren't GC roots, and the weekly garbage collection can remove them
        while no benchmark runs. Copy right before benchmarking; recopying is cheap.
      - gdb, git, hyperfine, numactl, perf and strace are installed; use nix shell
        nixpkgs#tool for others.
      - gdb, strace and perf work without sudo: they can attach to your own processes,
        and perf can also sample the kernel and whole CPUs (perf record -C 3).
    '';

  benchRun = pkgs.writeShellApplication {
    name = "bench-run";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text =
      lib.replaceStrings
        [ "@cores@" "@smtOffset@" "@lockDir@" "@guide@" ]
        [
          (lib.concatMapStringsSep " " toString benchCores)
          (toString smtOffset)
          lockDir
          (lib.removeSuffix "\n" guide)
        ]
        (builtins.readFile ./bench-run.sh);
  };
in
{
  options.bench = {
    run = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The bench-run package, for other modules that reserve benchmark cores.";
    };
    cores = lib.mkOption {
      type = lib.types.listOf lib.types.int;
      readOnly = true;
      internal = true;
      description = "Physical cores reserved for benchmarks.";
    };
  };

  config = {
    bench = {
      run = benchRun;
      cores = benchCores;
    };

    boot.kernelParams = [
      # keep regular and managed (e.g. NVMe queue) interrupts off benchmark cores
      "irqaffinity=${housekeepingCpus}"
      "isolcpus=managed_irq,${benchCpus}"
      # keep unbound kernel workqueues off benchmark cores
      "workqueue.unbound_cpus=${housekeepingCpus}"
    ];

    systemd = {
      # default affinity for PID 1 and everything it forks
      settings.Manager.CPUAffinity = housekeepingCpus;

      services.resctrl-setup = {
        description = "Partition the L3 cache between CPU cores";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = lib.getExe resctrlSetup;
        };
      };

      tmpfiles.settings."10-bench" = {
        "/sys/devices/system/cpu/cpufreq/boost".w.argument = "0";

        # not sticky, so fs.protected_regular doesn't block opening other users' lock files
        ${lockDir}.d.mode = "0755";
        # writable by everyone and not sticky, so any user's bench-run can join the queue
        # and remove entries left behind by another user's waiter that died.
        #
        # bench-run trusts local users not to sabotage each other: anyone can already block
        # every benchmark by holding every core's lock, so the queue can't be protected
        # from them either. Keeping out untrusted users would take a privileged helper that owns
        # all of these files. bench-run never runs what these files contain.
        "${lockDir}/queue".d.mode = "0777";
      }
      //
        lib.genAttrs
          (
            [
              "${lockDir}/allocation.lock"
              "${lockDir}/demand.lock"
              # numbers waiting benchmarks in arrival order
              "${lockDir}/ticket"
            ]
            ++ map lockFile benchCores
          )
          (_: {
            f.mode = "0666";
          });
    };

    environment.systemPackages = [ benchRun ];

    users.motd = "\n${guide}\n";
  };
}
