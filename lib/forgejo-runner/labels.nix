# CI runner labels, shared by every host that runs Forgejo and Gitea jobs
{ lib }:
rec {
  gitea = [
    "ubuntu-latest:docker://gitea/runner-images:ubuntu-latest@sha256:7f78df4a612b7a6961aaab3a2433a6c2afdb8a1197ececf33322cab92aad6cb9"
    "ubuntu-24.04:docker://gitea/runner-images:ubuntu-24.04@sha256:ad8c3a6b640493fd725c3f6b86818be8c9770939a2592011702cd0bc00cac61a"
    "ubuntu-24.04-arm:docker://gitea/runner-images:ubuntu-24.04@sha256:e34fb27ad655bf1fb20d1ae6bbb71650ca29f286b3cf67e3e86dd91a90fd2976" # arch=arm64
    "ubuntu-26.04:docker://trev.zip/llc/runner-images:ubuntu-26.04@sha256:e9d20580e0fbb677a0a0d00354de6f05f863576c3d3ce602efd8d7ddf429ea87"
    "ubuntu-26.04-arm:docker://trev.zip/llc/runner-images:ubuntu-26.04-arm@sha256:b34c8cc8e9d5fc8a2280e727266b0c43faeb3383fba68a135fb29594291def26" # arch=arm64
    # GitHub's ubuntu-slim is a lightweight Ubuntu job container, as is ubuntu-26.04 here
    "ubuntu-slim:docker://trev.zip/llc/runner-images:ubuntu-26.04@sha256:e9d20580e0fbb677a0a0d00354de6f05f863576c3d3ce602efd8d7ddf429ea87"
    "nixos-latest:docker://nixos/nix:2.36.1@sha256:c6d705b3a31501522d4492c4c136d785618a593ea0f30a6be1cbf3e5d8e0fc90"
  ];

  # Forgejo's arm jobs run in the mini host's Linux VM, and its ubuntu-slim jobs in small VMs
  # of their own (trev.ciMicrovm.slim), so they don't take up the full VMs
  forgejo = lib.filter (label: !isArm label && !isSlim label) gitea;
  arm = lib.filter isArm gitea;
  slim = lib.filter isSlim gitea;

  isArm = lib.hasInfix "-arm:";
  isSlim = lib.hasPrefix "ubuntu-slim:";
}
