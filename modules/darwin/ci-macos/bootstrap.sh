#!/bin/bash
# The CI image's job agent (./job.plist), which runs in the CI user's desktop session when
# macOS logs it in at boot. In a job's VM, it runs the job script the host shares with it
# (./job.sh), so that changes to how jobs run don't need a new image. A VM booted without the
# shares is the image itself, booted by ./image.sh to set it up, which this leaves alone.

shared="/Volumes/My Shared Files"

# The shares are mounted shortly after login
for _ in {1..60}; do
  [[ -x $shared/input/job.sh ]] && exec "$shared/input/job.sh"
  sleep 1
done
echo "no job script shared, so not a job VM"
