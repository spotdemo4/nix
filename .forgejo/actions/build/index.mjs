import { spawn } from "node:child_process";
import { appendFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const assemblyExpression = `
  configuration: {
    toplevel = configuration.config.system.build.toplevel.drvPath;
    systemPath = configuration.config.system.path.drvPath;
    etc = configuration.config.system.build.etc.drvPath;
    homeManager = builtins.concatLists (
      builtins.attrValues (
        builtins.mapAttrs (_: user: [
          user.home.activationPackage.drvPath
          user.home.path.drvPath
        ]) configuration.config.home-manager.users
      )
    );
  }
`;

// Evaluates one host at a time, each in its own Nix process, so the job's memory peaks at the
// largest host's (around 7 GB) rather than every host's at once (around 14 GB), which is over
// the 8 GB each Forgejo runner on the build host gets.
export async function evaluateHosts(hosts, evaluate) {
  const assemblies = {};
  for (const host of hosts) {
    assemblies[host] = await evaluate(host);
  }
  return assemblies;
}

export function pruneGraph(graph, assemblyPaths) {
  const excluded = new Set(assemblyPaths);
  let changed = true;

  while (changed) {
    changed = false;

    for (const [drvPath, derivation] of Object.entries(graph)) {
      if (excluded.has(drvPath)) continue;

      const inputs = Object.keys(derivation.inputDrvs ?? {});
      if (inputs.some((input) => excluded.has(input))) {
        excluded.add(drvPath);
        changed = true;
      }
    }
  }

  return {
    candidates: Object.keys(graph).filter((drvPath) => !excluded.has(drvPath)),
    excluded,
  };
}

// Picks what to build from the hosts' own build plan, leaving out the assembly derivations.
// Planning from the hosts, rather than from every candidate, skips build tools that only
// already cached packages need: those may not be cached themselves, or even build.
export function selectBuilds(willBuild, { candidates, excluded }) {
  const candidateSet = new Set(candidates);
  const unexpected = willBuild.filter(
    (drvPath) => !candidateSet.has(drvPath) && !excluded.has(drvPath),
  );
  if (unexpected.length > 0) {
    throw new Error(
      `The build plan includes derivations missing from the graph:\n${unexpected.join("\n")}`,
    );
  }

  return willBuild.filter((drvPath) => candidateSet.has(drvPath));
}

export function normalizeGraph(document, storeDir = "/nix/store") {
  if (!("derivations" in document)) return document;

  return Object.fromEntries(
    Object.entries(document.derivations).map(([drvPath, derivation]) => {
      const normalizePath = (path) => (path.startsWith("/") ? path : join(storeDir, path));
      const inputDrvs = Object.fromEntries(
        Object.entries(derivation.inputs?.drvs ?? {}).map(([inputPath, input]) => [
          normalizePath(inputPath),
          input,
        ]),
      );

      return [normalizePath(drvPath), { ...derivation, inputDrvs }];
    }),
  );
}

export function parseBuildPlan(output) {
  const plan = {
    willBuild: [],
    willFetch: [],
    unknown: [],
    unparsed: [],
  };
  let section;

  for (const line of output.split(/\r?\n/)) {
    if (/^(?:this derivation|these \d+ derivations) will be built:$/.test(line)) {
      section = "willBuild";
      continue;
    }

    if (/^(?:this path|these \d+ paths) will be fetched \(.+\):$/.test(line)) {
      section = "willFetch";
      continue;
    }

    if (/^don't know how to build these paths(?: \(.+\))?:$/.test(line)) {
      section = "unknown";
      continue;
    }

    const path = line.match(/^\s+(\/\S+)$/)?.[1];
    if (path && section) {
      plan[section].push(path);
    } else if (path) {
      plan.unparsed.push(path);
    } else if (line.trim() !== "") {
      section = undefined;
    }
  }

  return plan;
}

// Concurrent CI jobs upload to the same binary cache, so a dry run can see a
// cached path before the paths it references finish uploading. Retry with a
// fresh cache lookup to give those uploads time to land.
export const unknownPathRetryDelays = [15_000, 30_000, 60_000];

export async function queryBuildPlan(
  query,
  { delays = unknownPathRetryDelays, sleep = delay, log = console.log } = {},
) {
  let plan = await query({ fresh: false });

  for (const [index, ms] of delays.entries()) {
    if (plan.unknown.length === 0) break;

    log(
      `::warning::${escapeWorkflowCommand(
        `Nix does not know how to build ${plan.unknown.length} path(s); retrying in ${ms / 1000}s (${index + 1}/${delays.length}):\n${plan.unknown.join("\n")}`,
      )}`,
    );
    await sleep(ms);
    plan = await query({ fresh: true });
  }

  return plan;
}

function getInput(name, defaultValue) {
  return process.env[`INPUT_${name.toUpperCase()}`]?.trim() || defaultValue;
}

function getBooleanInput(name, defaultValue) {
  const value = getInput(name, String(defaultValue)).toLowerCase();
  if (value === "true") return true;
  if (value === "false") return false;
  throw new Error(`${name} must be either true or false`);
}

function run(command, args, { cwd, input, capture = false, quiet = false } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      cwd,
      env: process.env,
      stdio: [
        input === undefined ? "ignore" : "pipe",
        capture ? "pipe" : "inherit",
        capture ? "pipe" : "inherit",
      ],
    });
    const stdout = [];
    const stderr = [];

    if (capture) {
      child.stdout.on("data", (chunk) => stdout.push(chunk));
      child.stderr.on("data", (chunk) => {
        stderr.push(chunk);
        if (!quiet) process.stderr.write(chunk);
      });
    }

    child.on("error", reject);
    child.on("close", (code, signal) => {
      if (code === 0) {
        resolve({
          stdout: Buffer.concat(stdout).toString(),
          stderr: Buffer.concat(stderr).toString(),
        });
        return;
      }

      const status = signal ? `signal ${signal}` : `exit code ${code}`;
      if (quiet) process.stderr.write(Buffer.concat(stderr));
      reject(new Error(`${command} ${args.join(" ")} failed with ${status}`));
    });

    if (input !== undefined) child.stdin.end(input);
  });
}

function formatInstallables(drvPaths) {
  return `${drvPaths.map((drvPath) => `${drvPath}^*`).join("\n")}\n`;
}

async function dryRun(drvPaths, { cwd, quiet = false, fresh = false }) {
  const args = ["build", "--stdin", "--dry-run", "--no-link", "--log-format", "raw"];
  // Nix remembers failed narinfo lookups; ignore them so retries ask the caches again.
  if (fresh) args.push("--option", "narinfo-cache-negative-ttl", "0");

  const { stderr } = await run("nix", args, {
    cwd,
    input: formatInstallables(drvPaths),
    capture: true,
    quiet,
  });
  return parseBuildPlan(stderr);
}

function group(name, operation) {
  console.log(`::group::${name}`);
  return Promise.resolve(operation()).finally(() => console.log("::endgroup::"));
}

async function writeSummary({ hosts, graph, candidates, excluded, plan, planOnly }) {
  if (!process.env.GITHUB_STEP_SUMMARY) return;

  const result = planOnly ? "Plan only" : plan.willBuild.length === 0 ? "Cache hit" : "Built";
  const summary = `
## Nix dependency build

| Result | Hosts | Derivations | Excluded | Selected | To build | To fetch |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ${result} | ${hosts} | ${Object.keys(graph).length} | ${excluded.size} | ${candidates.length} | ${plan.willBuild.length} | ${plan.willFetch.length} |
`;

  await appendFile(process.env.GITHUB_STEP_SUMMARY, summary);
}

export async function main() {
  const cwd = process.env.GITHUB_WORKSPACE ?? process.cwd();
  const flake = getInput("flake", ".");
  const planOnly = getBooleanInput("plan-only", false);

  const assemblies = await group("Evaluate NixOS configurations", async () => {
    const { stdout } = await run(
      "nix",
      ["eval", "--json", `${flake}#nixosConfigurations`, "--apply", "builtins.attrNames"],
      { cwd, capture: true },
    );

    return evaluateHosts(JSON.parse(stdout), async (host) => {
      console.log(`Evaluating ${host}`);
      const { stdout } = await run(
        "nix",
        [
          "eval",
          "--json",
          `${flake}#nixosConfigurations.${JSON.stringify(host)}`,
          "--apply",
          assemblyExpression,
        ],
        { cwd, capture: true },
      );
      return JSON.parse(stdout);
    });
  });

  const hostAssemblies = Object.values(assemblies);
  if (hostAssemblies.length === 0) throw new Error("No NixOS configurations were found");

  const roots = hostAssemblies.map(({ toplevel }) => toplevel);
  const assemblyPaths = new Set(
    hostAssemblies.flatMap(({ toplevel, systemPath, etc, homeManager }) => [
      toplevel,
      systemPath,
      etc,
      ...homeManager,
    ]),
  );

  const graph = await group("Load derivation graph", async () => {
    const { stdout } = await run("nix", ["derivation", "show", "--recursive", ...roots], {
      cwd,
      capture: true,
    });
    return normalizeGraph(JSON.parse(stdout), dirname(roots[0]));
  });

  for (const drvPath of assemblyPaths) {
    if (!(drvPath in graph))
      throw new Error(`Assembly derivation is missing from the graph: ${drvPath}`);
  }

  const { candidates, excluded } = pruneGraph(graph, assemblyPaths);
  if (candidates.length === 0)
    throw new Error("No dependency derivations remain after excluding assembly outputs");

  const plan = await group("Query binary caches", () =>
    queryBuildPlan(({ fresh }) => dryRun(roots, { cwd, quiet: true, fresh })),
  );

  if (plan.unknown.length > 0) {
    throw new Error(`Nix does not know how to build:\n${plan.unknown.join("\n")}`);
  }

  if (plan.unparsed.length > 0) {
    throw new Error(
      `The Nix cache query contains unrecognized paths:\n${plan.unparsed.join("\n")}`,
    );
  }

  const needed = selectBuilds(plan.willBuild, { candidates, excluded });

  const buildPlan =
    needed.length === 0
      ? { willBuild: [], willFetch: [], unknown: [], unparsed: [] }
      : await group("Plan uncached builds", () =>
          queryBuildPlan(({ fresh }) => dryRun(needed, { cwd, fresh })),
        );

  if (buildPlan.unknown.length > 0) {
    throw new Error(`Nix does not know how to build:\n${buildPlan.unknown.join("\n")}`);
  }

  if (buildPlan.unparsed.length > 0) {
    throw new Error(
      `The Nix build plan contains unrecognized paths:\n${buildPlan.unparsed.join("\n")}`,
    );
  }

  const candidateSet = new Set(candidates);
  const unexpectedBuilds = buildPlan.willBuild.filter((drvPath) => !candidateSet.has(drvPath));
  if (unexpectedBuilds.length > 0) {
    throw new Error(
      `The final plan includes excluded derivations:\n${unexpectedBuilds.join("\n")}`,
    );
  }

  console.log(
    `Hosts: ${hostAssemblies.length}; graph: ${Object.keys(graph).length}; excluded: ${excluded.size}; selected: ${candidates.length}; build: ${buildPlan.willBuild.length}; fetch: ${buildPlan.willFetch.length}`,
  );

  if (!planOnly && buildPlan.willBuild.length > 0) {
    await group("Build uncached dependencies", () =>
      run("nix", ["build", "--stdin", "--no-link", "--keep-going", "--log-format", "raw"], {
        cwd,
        input: formatInstallables(buildPlan.willBuild),
      }),
    );
  }

  await writeSummary({
    hosts: hostAssemblies.length,
    graph,
    candidates,
    excluded,
    plan: buildPlan,
    planOnly,
  });
}

function escapeWorkflowCommand(value) {
  return value.replaceAll("%", "%25").replaceAll("\r", "%0D").replaceAll("\n", "%0A");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    const message = error instanceof Error ? (error.stack ?? error.message) : String(error);
    console.error(`::error::${escapeWorkflowCommand(message)}`);
    process.exitCode = 1;
  });
}
