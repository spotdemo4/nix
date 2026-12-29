# Keeps updates, which switch right away, from cancelling the jobs of the runners besides
# Forgejo's (which see to it themselves, in modules/nixos/ci-microvm): each runner restarts once
# it has no job.
#
# A job is only seen once it has a process or container, so one that a runner has just taken can
# still be cancelled, such as while its image is pulled. Hence several checks in a row.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  # where the Gitea runner puts its jobs' containers (containers.nix)
  jobSlice = "system-runner-shared.slice";
  githubRunners = map (name: "github-runner-${name}") (
    lib.attrNames (lib.filterAttrs (_: runner: runner.enable) config.services.github-runners)
  );

  check =
    name: text:
    lib.getExe (
      pkgs.writeShellApplication {
        name = "${name}-idle";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.findutils
          config.systemd.package
        ];
        text = ''
          # prints a unit's cgroup directory, and fails without one
          cgroup() {
            local path
            path=$(systemctl show --property ControlGroup --value "$1")
            [[ -n $path ]] && echo "/sys/fs/cgroup$path"
          }
        ''
        + text;
      }
    );

  # the runner's listener starts a Runner.Worker for each job
  githubIdle =
    name:
    check name ''
      directory=$(cgroup ${name}.service)
      while read -r pid; do
        if [[ $(cat "/proc/$pid/comm" 2>/dev/null || true) == Runner.Worker ]]; then
          exit 1
        fi
      done < <(find "$directory" -name cgroup.procs -exec cat {} +)
    '';

  giteaIdle = check "gitea-runner" ''
    directory=$(cgroup ${jobSlice})
    containers=$(find "$directory" -maxdepth 1 -name 'docker-*.scope')
    [[ -z $containers ]]
  '';

  # its workflows' VMs, and whatever else it runs for them, are its child processes
  spindleIdle = check "spindle" ''
    directory=$(cgroup spindle.service)
    main=$(systemctl show --property MainPID --value spindle.service)
    processes=$(find "$directory" -name cgroup.procs -exec cat {} +)
    [[ $processes == "$main" ]]
  '';

  # The Gitea runner requires Docker, so restarts with it, and GitHub jobs may use it too
  dockerIdle = check "docker" (
    lib.concatMapStrings (idle: ''
      ${idle} || exit 1
    '') ([ giteaIdle ] ++ map githubIdle githubRunners)
  );
in
{
  imports = [ (self + /modules/nixos/restart-when-idle) ];

  trev.restartWhenIdle = {
    docker = {
      idleCheck = dockerIdle;
      quietChecks = 3;
    };
    gitea-runner-quanta = {
      idleCheck = giteaIdle;
      quietChecks = 3;
    };
    spindle = {
      idleCheck = spindleIdle;
      quietChecks = 3;
    };
  }
  // lib.genAttrs githubRunners (name: {
    idleCheck = githubIdle name;
    quietChecks = 3;
  });
}
