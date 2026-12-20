{
  runCommand,
  librsvg,
}:
# Mirrors the outputs of Forgejo's tools/generate-images.js, which renders
# assets/logo.svg into these files under public/assets/img.
runCommand "forgejo-catppuccin-sky-logo"
  {
    nativeBuildInputs = [ librsvg ];
  }
  ''
    mkdir $out
    cp ${./logo.svg} $out/logo.svg
    cp ${./logo.svg} $out/favicon.svg
    rsvg-convert -w 512 -h 512 ${./logo.svg} -o $out/logo.png
    rsvg-convert -w 180 -h 180 ${./logo.svg} -o $out/favicon.png
    rsvg-convert -w 200 -h 200 ${./logo.svg} -o $out/avatar_default.png
    rsvg-convert -w 180 -h 180 -b white ${./logo.svg} -o $out/apple-touch-icon.png
  ''
