{
  writers,
  git,
  lib,
  tokenFile,
}:
writers.writePython3Bin "forgejo-pr-wait"
  {
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [ git ])
    ];
    # Formatted by ruff, which wraps lines at 88 columns and breaks before binary operators.
    flakeIgnore = [
      "E203"
      "E501"
      "W503"
    ];
  }
  (
    builtins.replaceStrings [ "@forgejoUrl@" "@tokenFile@" ] [ "https://trev.zip" "${tokenFile}" ] (
      builtins.readFile ./forgejo_pr_wait.py
    )
  )
