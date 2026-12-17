# CI runner labels, shared by every host that runs Forgejo and Gitea jobs
{ lib }:
rec {
  gitea = [
    "ubuntu-latest:docker://gitea/runner-images:ubuntu-latest@sha256:84d1dc7112959c55e75b4c91d6c8877d2a03a8bdbe7f0d3fdcd2b54924dd90ce"
    "ubuntu-24.04:docker://gitea/runner-images:ubuntu-24.04@sha256:103891f133c66b47951861b1af639d729946b2ace417eec815b3fd7cf9732d9d"
    "ubuntu-24.04-arm:docker://gitea/runner-images:ubuntu-24.04@sha256:e34fb27ad655bf1fb20d1ae6bbb71650ca29f286b3cf67e3e86dd91a90fd2976" # arch=arm64
    "ubuntu-26.04:docker://trev.zip/llc/runner-images:ubuntu-26.04@sha256:d3bc4031f113ab2d26eb1a4b59ad44fc92dd56a9ce0968b763f000b933083e99"
    "ubuntu-26.04-arm:docker://trev.zip/llc/runner-images:ubuntu-26.04-arm@sha256:d1abb554f3de9e208e942de2896e38f0dadc7a6f3bf6729a9934df769f66d235" # arch=arm64
    # GitHub's ubuntu-slim is a lightweight Ubuntu job container, as is ubuntu-26.04 here
    "ubuntu-slim:docker://trev.zip/llc/runner-images:ubuntu-26.04@sha256:d3bc4031f113ab2d26eb1a4b59ad44fc92dd56a9ce0968b763f000b933083e99"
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
