## Benchmark host

`ssh bench` reaches a dedicated x86_64-linux benchmarking machine with isolated cores and fixed clocks. Run CPU-heavy experiments there instead of on this machine, which someone is using and which also runs CI jobs: timings here are noisy, and heavy load here slows down everything else. That covers:

- Performance measurements and comparisons, such as benchmarks, profiling and timing runs.
- Artificial load and stress tests, such as running a test many times in parallel or saturating cores to reproduce a flaky or timing-dependent CI failure.

Building and ordinary checks (`nix build`, `nix flake check`, running a test suite once) stay local. Before using the host, read the output of `ssh bench bench-run --help`: it explains how to copy builds there with `nix copy` and how to reserve cores with `bench-run` so that your load doesn't disturb other jobs. If the host is unreachable, ask the user instead of falling back to running the load here.
