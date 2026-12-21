{
  coreutils,
  gnugrep,
  img2pdf,
  ocrmypdf,
  sane-backends,
  writeShellApplication,
}:
writeShellApplication {
  name = "scan";
  runtimeInputs = [
    coreutils
    gnugrep
    img2pdf
    ocrmypdf
    sane-backends
  ];
  text = builtins.readFile ./scan.sh;
}
