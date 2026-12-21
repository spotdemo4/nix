# shellcheck shell=bash

usage() {
  cat <<EOF
Usage: scan [-r DPI] [-g] [-n] [OUTPUT.pdf]

Scan pages one at a time into a single PDF. Insert a page and press Enter to
scan it. Press Ctrl+D, or type q and press Enter, when you are done.

Each page is scanned in a separate scanimage run, because the Brother driver
reports an empty feeder when scanimage asks it for a second page.

Options:
  -r DPI   resolution: 100, 150, 200, 300, 400, 600 or 1200 (default: 300)
  -g       scan in greyscale instead of colour
  -n       skip OCR, so the PDF has no text layer
  -h       show this help

OUTPUT defaults to scan-YYYY-MM-DD-HHMMSS.pdf in the current directory.
Set SCAN_DEVICE to use a scanner other than the first Brother one found.
EOF
}

resolution=300
mode="24bit Color[Fast]"
ocr=1

while getopts ":r:gnh" opt; do
  case "$opt" in
  r) resolution="$OPTARG" ;;
  g) mode="True Gray" ;;
  n) ocr=0 ;;
  h)
    usage
    exit 0
    ;;
  :)
    echo "scan: -$OPTARG needs a value" >&2
    exit 2
    ;;
  *)
    echo "scan: unknown option -$OPTARG" >&2
    usage >&2
    exit 2
    ;;
  esac
done
shift $((OPTIND - 1))

if (($# > 1)); then
  usage >&2
  exit 2
fi

output="${1:-scan-$(date +%Y-%m-%d-%H%M%S).pdf}"
if [[ "$output" != *.pdf ]]; then
  output="$output.pdf"
fi
if [[ -e "$output" ]]; then
  echo "scan: $output already exists" >&2
  exit 1
fi

device="${SCAN_DEVICE:-}"
if [[ -z "$device" ]]; then
  echo "Looking for the scanner..."
  devices="$(scanimage -f '%d%n')"
  device="$(grep -m1 '^brother5:' <<<"$devices" || head -n1 <<<"$devices")"
  if [[ -z "$device" ]]; then
    echo "scan: no scanner found" >&2
    exit 1
  fi
fi
echo "Using $device"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pages=()
while true; do
  page=$((${#pages[@]} + 1))
  printf 'Insert page %d and press Enter (Ctrl+D or q to finish): ' "$page"
  if ! read -r answer; then
    echo
    break
  fi
  if [[ "$answer" == q ]]; then
    break
  fi

  file="$(printf '%s/page-%04d.png' "$tmp" "$page")"
  if scanimage -d "$device" \
    --mode "$mode" \
    --resolution "$resolution" \
    --AutoDocumentSize=yes \
    -o "$file"; then
    pages+=("$file")
    echo "Scanned page $page."
  else
    rm -f "$file"
    echo "Page $page failed to scan. Reinsert it and try again." >&2
  fi
done

if ((${#pages[@]} == 0)); then
  echo "No pages scanned, so no PDF was written."
  exit 0
fi

img2pdf "${pages[@]}" -o "$tmp/scan.pdf"

if ((ocr)); then
  echo "Running OCR..."
  if ! ocrmypdf -q --output-type pdf "$tmp/scan.pdf" "$tmp/ocr.pdf"; then
    echo "scan: OCR failed, saving the PDF without a text layer" >&2
  else
    mv "$tmp/ocr.pdf" "$tmp/scan.pdf"
  fi
fi

mv "$tmp/scan.pdf" "$output"
echo "Saved ${#pages[@]} page(s) to $output"
