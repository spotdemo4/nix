{ self, ... }:
{
  imports = [
    (self + /modules/container/duckmetrics)
    (self + /modules/container/json-exporter)
    (self + /modules/container/portainer-agent)
    (self + /modules/container/victoria-logs)
  ];

  trev.containers = {
    duckmetrics = {
      enable = true;
      publishPorts = [
        "10.10.10.109:4317:4317"
        "10.10.10.109:4318:4318"
        "10.10.10.109:19532:19532"
        "127.0.0.1:19532:19532"
        "10.10.10.109:9494:9494"
      ];
      extraArgs = [
        # DuckDB's default of 80% of RAM, plus memory outside its limit,
        # fills the 16 GiB container and leaves it thrashing.
        "--duckdb.memory-limit"
        "8GB"
        "--duckdb.threads"
        "2"
        "--storage.received-at-retention"
        "24h"
        "--storage.minimum-free-bytes"
        "53687091200"
      ];
    };
    json-exporter.enable = true;
    portainer-agent.enable = true;
    victoria-logs = {
      enable = true;
      extraArgs = [
        "-retentionPeriod=7d"
        "-retention.maxDiskSpaceUsageBytes=10GiB"
        "-storage.minFreeDiskSpaceBytes=10GiB"
      ];
    };
  };
}
