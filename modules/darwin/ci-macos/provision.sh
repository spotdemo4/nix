#!/bin/bash
# Sets up a fresh macOS guest as the CI image, run in it over SSH by ./image.sh as the CI
# user, which has auto-login and SSH already. ./image.sh copies the files it needs into
# ~/provision first: the job agent's script (bootstrap.sh) and launch agent (job.plist), the Nix store paths of the runner and tools (paths), Nix's settings
# (nix.custom.conf), and the user's password (password).
# XCODE (the Xcode to select, already copied into /Applications, or empty for an image without
# one) and DISK_GIB (the size of the disk) are set by ./image.sh.

set -euo pipefail

provision=$HOME/provision

# A prebuilt image's disk was smaller, and its recovery partition is in the way of growing its
# APFS container into the rest. Jobs' VMs have no use for that partition.
# resizeContainer takes the container's physical store, the partition that grows, as well as the
# container itself
store=$(diskutil info -plist / | plutil -extract APFSPhysicalStores.0.APFSPhysicalStore raw -)
size_gib() { echo $(($(diskutil info -plist / | plutil -extract APFSContainerSize raw -) / 1073741824)); }
if (($(size_gib) < DISK_GIB - 10)); then
  recovery=$(diskutil list disk0 | awk '/Apple_APFS_Recovery/ { print $NF }')
  # Moves the partition table's copy at the end of the disk to its new end
  echo y | sudo diskutil repairDisk disk0
  [[ -z $recovery ]] || sudo diskutil eraseVolume free none "$recovery"
  sudo diskutil apfs resizeContainer "$store" 0
  if (($(size_gib) < DISK_GIB - 10)); then
    echo "error: the disk's container is still only $(size_gib) GiB" >&2
    exit 1
  fi
fi

# SSH with keys only, since the password may be one everyone knows
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' |
  sudo tee /etc/ssh/sshd_config.d/000-ci.conf >/dev/null

# Public DNS servers: the host's DNS proxy, which DHCP hands out, is at an address the host's
# firewall keeps the VMs from
service=$(networksetup -listallnetworkservices | sed -n 2p)
sudo networksetup -setdnsservers "$service" 1.1.1.1 9.9.9.9

# What GitHub's and Cirrus's macOS runner images do: no sleep, screen saver, screen lock,
# Spotlight indexing or automatic updates, US English, and UTC
sudo systemsetup -setsleep Off 2>/dev/null || true
sudo defaults write /Library/Preferences/com.apple.screensaver loginWindowIdleTime 0
defaults -currentHost write com.apple.screensaver idleTime 0
sudo mdutil -a -i off >/dev/null
sudo softwareupdate --schedule off >/dev/null 2>&1 || true
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false
sudo defaults write /Library/Preferences/.GlobalPreferences AppleLanguages -array en-US
sudo defaults write /Library/Preferences/.GlobalPreferences AppleLocale -string en_US
defaults write NSGlobalDomain AppleLanguages -array en-US
defaults write NSGlobalDomain AppleLocale -string en_US
sudo ln -sf /var/db/timezone/zoneinfo/UTC /etc/localtime
# Only works while the user is logged in, which auto-login has done
sysadminctl -screenLock off -password "$(<"$provision/password")" 2>/dev/null || true

# Safari's WebDriver support, which needs Safari's defaults to exist first
/Applications/Safari.app/Contents/MacOS/Safari &
safari=$!
sleep 30
kill -9 "$safari" 2>/dev/null || true
sudo safaridriver --enable

# Xcode, as the active developer directory, with its licence and first-launch packages
if [[ -n $XCODE ]]; then
  sudo xcode-select --switch "$XCODE"
  sudo xcodebuild -license accept
  sudo xcodebuild -runFirstLaunch
fi

# The iOS simulator runtime, exported and then imported. A runtime that `-downloadPlatform`
# installs gets a second registration in every VM cloned from the image: a cryptex mount of its
# own beside the image's copy. Once a simulator boots, simdiskimaged removes the image's copy and
# unmounts the volume the simulator runs from, which shuts it down ("Malformed bundle does not
# contain an identifier", then "runtime profile not found"). An imported runtime registers once,
# under /Library/Developer/CoreSimulator/Cryptex/Images, and keeps it in every clone.
if [[ -n $XCODE ]] && ! xcrun simctl list runtimes available --json | grep -q '"platform" : "iOS"'; then
  # `-exportPath` installs what it downloads as well, and those copies stay registered beside the
  # imported ones, as "Unusable - Cryptex Mount Preferred", each with a disk image of its own.
  # They're the runtimes the download adds, deleted once the imports are in. Their IDs come from
  # the plain list ("iOS 27.2 (24B8117) - <ID> (Ready)"): the guest has no jq before Nix is in.
  registered() {
    xcrun simctl runtime list |
      { grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' || true; } | sort -u
  }
  # Best effort like the deletion: a list that fails leaves the copies, not the image build
  before=$(registered) || before=failed
  runtimes=$(mktemp -d)
  # It's reported to exit 70 even when it has exported the runtime, so what it left is checked
  # instead
  xcodebuild -downloadPlatform iOS -architectureVariant arm64 -exportPath "$runtimes" || true
  # One format only, the exported bundles if there are any: importing a runtime's bundle and its
  # disk image would register it twice. More than one file of a format are different runtimes,
  # such as a device's own beside the plain one, and each is imported.
  shopt -s nullglob
  exported=("$runtimes"/*.exportedBundle)
  if ((${#exported[@]} == 0)); then
    exported=("$runtimes"/*.dmg)
  fi
  shopt -u nullglob
  if ((${#exported[@]} == 0)); then
    echo "error: exporting the iOS simulator runtime left nothing to import:" >&2
    ls -la "$runtimes" >&2
    exit 1
  fi
  downloaded=
  if [[ $before == failed ]] || ! after=$(registered); then
    echo "warning: couldn't list the simulator runtimes, so the download's copies stay" >&2
  else
    downloaded=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))
  fi
  for runtime in "${exported[@]}"; do
    sudo xcodebuild -importPlatform "$runtime"
  done
  rm -rf "$runtimes"
  # A copy that stays only costs disk space, so failing to delete one doesn't fail the image.
  # macOS's bash is 3.2: no mapfile, and an empty array trips set -u, so the IDs are read by line.
  while read -r runtime; do
    [[ -n $runtime ]] || continue
    sudo xcrun simctl runtime delete "$runtime" ||
      echo "warning: couldn't delete the downloaded copy $runtime of the iOS simulator runtime" >&2
  done <<<"$downloaded"
fi
# Logged for the image log only: each runtime should be listed once, and none as Unusable
[[ -z $XCODE ]] || xcrun simctl runtime list || true

# Nix, with a store of its own
if [[ ! -x /nix/var/nix/profiles/default/bin/nix ]]; then
  curl -fsSL https://install.determinate.systems/nix | sh -s -- install --no-confirm
fi
# The host's settings, and the CI user as a trusted user, as on GitHub's runners with Nix
sudo install -m 0644 "$provision/nix.custom.conf" /etc/nix/nix.custom.conf
sudo launchctl kickstart -k system/systems.determinate.nix-daemon
# The daemon may take a while to come up after the install
for _ in {1..60}; do
  /nix/var/nix/profiles/default/bin/nix store info >/dev/null 2>&1 && break
  sleep 5
done
# The runner and tools, so jobs don't fetch them unless they changed, kept from the garbage
# collector
sudo mkdir -p /nix/var/nix/gcroots/ci
while IFS= read -r path; do
  sudo /nix/var/nix/profiles/default/bin/nix-store --realise \
    --add-root "/nix/var/nix/gcroots/ci/${path##*/}" "$path" >/dev/null
done <"$provision/paths"

# The job agent, which runs the host's job script in this user's desktop session after each
# boot
sudo install -d -o root -g wheel /usr/local/libexec
sudo install -m 0755 -o root -g wheel "$provision/bootstrap.sh" /usr/local/libexec/ci-job
mkdir -p "$HOME/Library/LaunchAgents"
install -m 0644 "$provision/job.plist" "$HOME/Library/LaunchAgents/ci-job.plist"

rm -rf "$provision"
