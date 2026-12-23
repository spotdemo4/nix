# shellcheck shell=bash
# Builds a macOS CI image that jobs' VMs are clones of, and replaces the old one with it once
# it's done. Run as root (`sudo <image>-image [IPSW]`), after each macOS or Xcode update: it
# installs the latest macOS the host supports, or the IPSW given (a path or URL).
#
# The guest provisioning API below only works with guests of macOS 27 and later. An image of an
# older macOS starts from a prebuilt one instead (BASE), which already has the CI user, with a
# password everyone knows, auto-login and SSH; ./provision.sh turns SSH's passwords off.
#
# 1. Installs macOS from the IPSW, and boots it with the guest provisioning API, which
#    creates the CI user with auto-login and SSH, and a random password that's forgotten
#    afterwards.
# 2. Over SSH, with a key of its own: copies the host's newest Xcode in (WITH_XCODE), and runs
#    ./provision.sh, which sets macOS up like GitHub's runner images and installs Nix, the
#    iOS simulator runtime and the job agent (./bootstrap.sh).
# 3. Disables System Integrity Protection in recoveryOS, typing over VNC, which the Safari
#    interop lanes need to trust their CA. Screenshots of each step go to the work folder.
#    Skipped if it's off already, as in the prebuilt images.
# 4. Checks that SIP is off, removes its SSH key, and swaps the image in.
#
# Virtualization.framework only runs macOS guests for a user logged into the desktop, so tart
# runs as the CI runner's user, in its session. TART, TART_HOME, RUNNER_USER, RUNNER_UID,
# IMAGE, BASE (an OCI image, or empty), WITH_XCODE (true or false), DISK_GIB, PROVISION
# (./provision.sh, ./bootstrap.sh, ./job.plist, the tools' paths and Nix's settings),
# FIREWALL, VNCDO and SSHPASS_BIN are set by the Nix wrapper.

shopt -s inherit_errexit

if [[ -n $BASE && $# -gt 0 ]]; then
  echo "error: $IMAGE is built from $BASE, not from an IPSW" >&2
  exit 1
fi
if [[ ! -d $TART_HOME ]]; then
  echo "error: there's no $TART_HOME; is the volume it's on connected?" >&2
  exit 1
fi

ipsw=${1:-latest}
name=$IMAGE-next
work=$(mktemp -d -t ci-macos-image.XXXXXX)
chmod 700 "$work"
echo "Working in $work"

as_runner() {
  /bin/launchctl asuser "$RUNNER_UID" /usr/bin/sudo -u "$RUNNER_USER" \
    env HOME="$TART_HOME" TART_HOME="$TART_HOME" "$@"
}
tart() { as_runner "$TART" "$@"; }

vm=
stop_vm() {
  [[ -n $vm ]] || return 0
  tart stop "$name" --timeout 60 >/dev/null 2>&1 || true
  wait "$vm" 2>/dev/null || true
  vm=
}
trap 'stop_vm; echo "The image was left as $name for a look; the next run replaces it" >&2' ERR
trap stop_vm EXIT

boot() {
  tart run --no-graphics "$@" "$name" >"$work/run.log" 2>&1 &
  vm=$!
}

# Waits for the VM to power itself off
wait_vm() {
  wait "$vm" || true
  vm=
}

ssh_opts=(-i "$work/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10)
# The commands expand here, on purpose
# shellcheck disable=SC2029
guest() { /usr/bin/ssh "${ssh_opts[@]}" "admin@$ip" "$@"; }

# Waits for the guest's SSH server after a boot
wait_ssh() {
  ip=$(tart ip "$name" --wait 600)
  for _ in {1..60}; do
    /usr/bin/nc -z -G 5 "$ip" 22 2>/dev/null && return 0
    sleep 5
  done
  echo "error: the guest's SSH server didn't come up" >&2
  return 1
}

# The host's SSH connections to the VMs get through the VMs' firewall
"$FIREWALL"

xcode=
if $WITH_XCODE; then
  xcode=$(/usr/bin/find /Applications -maxdepth 1 -name 'Xcode*.app' | sort -V | tail -n 1)
  if [[ -z $xcode ]]; then
    echo "error: no Xcode in /Applications to copy into the image" >&2
    exit 1
  fi
fi

tart delete "$name" >/dev/null 2>&1 || true
# The image takes around 55 GB, with Xcode and the iOS simulator runtimes. Without room for
# two, the old one goes first, and macOS jobs wait for the new one.
free_gib=$(/bin/df -g "$TART_HOME" | /usr/bin/awk 'NR == 2 { print $4 }')
if ((free_gib < 70)) && tart list --quiet | grep -qx "$IMAGE"; then
  echo "Only $free_gib GB are free, so deleting the old image; macOS jobs wait for the new one"
  tart delete "$IMAGE"
fi

/usr/bin/ssh-keygen -q -t ed25519 -N "" -C ci-macos-image -f "$work/key"
if [[ -n $BASE ]]; then
  echo "Pulling $BASE..."
  tart clone "$BASE" "$name"
  # The clone keeps its own copy
  tart delete "$BASE" || echo "warning: could not delete the pulled image" >&2
  # Its own memory size may be more than the host can spare while jobs run
  tart set "$name" --disk-size "$DISK_GIB" --cpu 4 --memory 4096
  password="admin"
  boot
else
  echo "Installing macOS from $ipsw..."
  tart create --from-ipsw "$ipsw" "$name" --disk-size "$DISK_GIB" --disk-format asif
  password=$(/usr/bin/openssl rand -hex 16)
  echo "Provisioning the CI user..."
  boot --provisioning-opts="fullName=CI,username=admin,password=$password,logsInAutomatically=true,enablesRemoteLogin=true"
fi
wait_ssh
# The guest's first login takes a while after its SSH server comes up
for _ in {1..30}; do
  if SSHPASS=$password "$SSHPASS_BIN" -e /usr/bin/ssh "${ssh_opts[@]}" -o PubkeyAuthentication=no \
    "admin@$ip" "mkdir -p ~/.ssh && cat >>~/.ssh/authorized_keys" <"$work/key.pub"; then
    break
  fi
  sleep 10
done
guest "sudo -S -p '' sh -c 'echo \"admin ALL=(ALL) NOPASSWD: ALL\" >/etc/sudoers.d/admin && chmod 440 /etc/sudoers.d/admin'" <<<"$password"

if [[ -n $xcode ]]; then
  echo "Copying $xcode..."
  # macOS's own tar, which keeps the bundle's extended attributes
  /usr/bin/tar -C /Applications -cf - "${xcode##*/}" | guest "sudo tar -C /Applications -xpf -"
fi

echo "Setting up macOS..."
guest "rm -rf ~/provision && mkdir ~/provision"
tar -C "$PROVISION" -cf - . | guest "tar -C ~/provision -xf -"
guest "cat >~/provision/password" <<<"$password"
guest "XCODE='$xcode' DISK_GIB=$DISK_GIB bash ~/provision/provision.sh"
sip=$(guest "csrutil status")
guest "sudo shutdown -h now" || true
wait_vm

if [[ $sip != *disabled* ]]; then
  echo "Disabling System Integrity Protection in recoveryOS..."
  boot --recovery --vnc-experimental
  for _ in {1..30}; do
    url=$(grep -o 'vnc://[^ ]*' "$work/run.log" || true)
    [[ -n $url ]] && break
    sleep 2
  done
  # vnc://:PASSWORD@HOST:PORT
  vnc_password=${url#vnc://:}
  vnc_password=${vnc_password%@*}
  vnc_port=${url##*:}
  screen=0
  vnc() {
    "$VNCDO" -s "127.0.0.1::$vnc_port" -p "$vnc_password" "$@"
    screen=$((screen + 1))
    "$VNCDO" -s "127.0.0.1::$vnc_port" -p "$vnc_password" capture "$work/screen-$screen.png"
  }
  # The startup options' Options, then the volume, user and password to recover with. The
  # coordinates are on tart's default 1024x768 display, which VNC doubles.
  sleep 75
  vnc key right pause 1 key right pause 1 key enter
  sleep 45
  vnc move 861 745 click 1 pause 1 move 1128 1217 click 1
  sleep 15
  vnc move 1018 745 click 1 pause 1 move 1136 1217 click 1
  sleep 10
  vnc type "$password" pause 1 key enter
  sleep 20
  # Terminal, from the Utilities menu
  vnc key alt-shift-t
  sleep 10
  vnc type "csrutil disable" key enter
  sleep 10
  vnc type y key enter
  sleep 10
  vnc type "$password" key enter
  sleep 15
  vnc type halt key enter
  wait_vm
fi

echo "Checking the image..."
boot
wait_ssh
if ! guest "csrutil status" | grep -q disabled; then
  echo "error: SIP is still enabled; the screenshots in $work show where recoveryOS went" >&2
  exit 1
fi
# The simulator runtimes after a reboot, logged only, as provision.sh logs them: each should be
# listed once, and none as Unusable. It doesn't fail the build, which may have deleted the old
# image for room already.
! $WITH_XCODE || guest "xcrun simctl runtime list" || true
# Forget the key, which leaves the guest's SSH server with no way in, but for the keys that
# each job's VM may get from the host (./job.sh)
guest "rm -f ~/.ssh/authorized_keys && sudo shutdown -h now" || true
wait_vm

tart delete "$IMAGE" >/dev/null 2>&1 || true
tart rename "$name" "$IMAGE"
rm -rf "$work"
echo "The new image is in place; the next job clones it"
