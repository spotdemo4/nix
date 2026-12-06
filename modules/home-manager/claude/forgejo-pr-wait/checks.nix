{
  callPackage,
  python3,
  writeText,
}:
{
  test = {
    root = ./.;
    packages = [
      (callPackage ./. {
        tokenFile = writeText "forgejo-token" "test";
      })
      python3
    ];
    script = ''
      python3 -m unittest -v
      # The package substitutes the Forgejo URL and token file, so check it still runs.
      forgejo-pr-wait --help >/dev/null
      code=0
      forgejo-pr-wait not-a-number 2>/dev/null || code=$?
      test "$code" -eq 64
    '';
  };
}
