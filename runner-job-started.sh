#!/bin/bash
# runner-job-started.sh
#
# The job-started hook (ACTIONS_RUNNER_HOOK_JOB_STARTED in each runner's .env).
# It runs as the runner user before each job, before the checkout. It does
# two things:
#   1. Container jobs leave root-owned files in _work, and the checkout then
#      fails with EACCES. If the last job did not end cleanly, or a quick test
#      finds a file of another owner near the top of _work, the hook gives the
#      files back to the runner user.
#   2. If free space is under DISK_MIN_FREE_GB, it runs the emergency cleanup
#      once. If space stays under the minimum, the job fails at once with a
#      message that names the cause.
# When all is fine, it costs one find of four levels and one df.
#
# Installed by setup-runner-linux.sh as /usr/local/bin/github-runner-job-started.sh.
set -uo pipefail

# The runner starts a hook with bash -e -o pipefail, and a hook that fails
# fails the job. Only a full disk may fail it: every other exit, also an error
# of this script, ends with 0.
full_disk=0
trap '[ "$full_disk" = 1 ] || exit 0' EXIT

# shellcheck source=/dev/null
source /etc/github-runner-disk.conf 2>/dev/null || exit 0
for v in RUNNER_HOME DOCKER_ROOT DISK_MIN_FREE_GB EMERGENCY_COOLDOWN_MIN; do
  [ -n "${!v:-}" ] || exit 0
done
[[ "$DISK_MIN_FREE_GB$EMERGENCY_COOLDOWN_MIN" =~ ^[0-9]+$ ]] || exit 0

runner=${RUNNER_NAME:-$(hostname)}

# RUNNER_TEMP is <runner folder>/_work/_temp.
work=$(dirname "${RUNNER_TEMP:-/nonexistent/x}")
if [ "${work##*/}" = _work ] && [ -d "$work" ]; then
  # The job-completed hook writes this marker.
  marker=$work/.github-runner-job-completed
  if [ ! -e "$marker" ] || [ -n "$(find "$work" -mindepth 1 -maxdepth 4 -xdev ! -user "$(id -u)" -print -quit 2>/dev/null)" ]; then
    # The sudoers rule of setup-runner-linux.sh allows this command without a password.
    sudo -n /usr/local/sbin/github-runner-cleanup --fix-owner "$(dirname "$work")" \
      || echo "::warning::Could not give the files of other owners under $work back to $(id -un)."
  fi
  rm -f "$marker" || true
fi

free_gb() {
  local -a paths=("$RUNNER_HOME")
  if [ -d "$DOCKER_ROOT" ]; then paths+=("$DOCKER_ROOT"); fi
  df -P -k "${paths[@]}" 2>/dev/null \
    | awk 'NR > 1 && (m == "" || $4 < m) {m = $4} END {if (m != "") print int(m / 1048576)}'
}

free=$(free_gb) || true
# A failed df must not stop the job.
[ -n "$free" ] || exit 0
[ "$free" -lt "$DISK_MIN_FREE_GB" ] || exit 0

stamp=/var/lib/github-runner-cleanup/last-emergency
if [ -n "$(find "$stamp" -mmin -"$EMERGENCY_COOLDOWN_MIN" 2>/dev/null)" ]; then
  echo "Disk space on runner $runner: $free GB free. An emergency cleanup ran in the last $EMERGENCY_COOLDOWN_MIN minutes."
else
  echo "Disk space on runner $runner: $free GB free, under the minimum of $DISK_MIN_FREE_GB GB. Running the emergency cleanup."
  # The sudoers rule of setup-runner-linux.sh allows this command without a password.
  # systemctl waits for the end of the service, also of a daily run that runs
  # already. The timeout stops only the wait: the service runs on.
  timeout 10m sudo -n /usr/bin/systemctl start github-runner-cleanup.service \
    || echo "::warning::The emergency cleanup did not end in 10 minutes, or sudo or systemctl failed."
  free=$(free_gb) || true
  [ -n "$free" ] || exit 0
fi

if [ "$free" -lt "$DISK_MIN_FREE_GB" ]; then
  echo "::error::Disk full on runner $runner: $free GB free, under the minimum of $DISK_MIN_FREE_GB GB. The job did not start. See: journalctl -t github-runner-cleanup"
  full_disk=1
  exit 1
fi
echo "Disk space on runner $runner: $free GB free after the cleanup."
