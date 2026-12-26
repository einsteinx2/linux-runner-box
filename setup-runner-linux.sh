#!/bin/bash
# setup-runner-linux.sh  (no gh, no account sign-in on this machine)
# One-time setup for a Debian 13 machine (bare metal, VM, or VPS) as a
# dedicated GitHub Actions runner box.
#
# Run as a normal user with sudo. The runners belong to that user, or to
# RUNNER_USER if it is set. Safe to re-run: configured runners and the stored
# watchdog token are kept.
#
# Settings: runner.conf next to this script (copy hosts/example.conf). It
# overrides the values below. git ignores it, so git pull never touches it.
#
# Usage: ./setup-runner-linux.sh [runner-count]
# A rerun reconciles the host to the runner count, or to the GROUP lines of
# runner.conf: it adds the missing runners and removes the runners that the
# settings do not want. The argument overrides RUNNER_COUNT below for one run;
# it is not saved, and it does not work with GROUP lines.
#
# Registration token: generate it on your own machine, not here.
#   Org:  Settings -> Actions -> Runners -> New self-hosted runner
#   (or: gh api -X POST orgs/ORG/actions/runners/registration-token --jq .token)
# It expires after 1 hour, and one token registers every runner in that
# window. The script prompts for it; pass REG_TOKEN=... to skip the prompt.
#
# Removal token: only needed when the script removes runners. This is not the
# registration token. Get it from the "Remove" dialog of a runner on GitHub
#   (or: gh api -X POST orgs/ORG/actions/runners/remove-token --jq .token)
# It expires after 1 hour, and one token removes every extra runner in that
# window. The script prompts for it; pass REMOVE_TOKEN=... to skip the prompt.
#
# Watchdog token: a fine-grained PAT with ONLY
#   org runners:  Organization permissions -> Self-hosted runners: Read-only
#   repo runners: Repository permissions   -> Administration: Read-only
# Stored root-owned in /var/lib/github-runner-watchdog/token (mode 600).
# Pass WATCHDOG_TOKEN=... to skip the prompt. Skipped if the file exists.
#
# Disk webhook: optional. Pass DISK_WEBHOOK_URL=... to save it root-owned in
# /var/lib/github-runner-watchdog/disk-webhook (mode 600). The disk check
# posts to it when free space gets low and when it is fine again.
set -euo pipefail

# ---- defaults; set your own values in runner.conf ----------------------------
RUNNER_URL="https://github.com/YOUR_ORG"   # org URL, or https://github.com/OWNER/REPO
SCOPE="orgs/YOUR_ORG"                      # API path matching RUNNER_URL: orgs/ORG or repos/OWNER/REPO
RUNNER_COUNT=""                            # empty: 8. For runners with different labels, use GROUP lines (see README.md)
RUNNER_PREFIX=""                           # required, ends in -, e.g. "box-"; the runners are box-1, box-2, ...
LABELS=""                                  # required, e.g. "self-hosted,Linux,X64"
CACHE_DIR="/var/cache/github-runners"      # shared cache, exported to jobs as RUNNER_SHARED_CACHE
EXTRA_APT_PACKAGES=""                      # space-separated, e.g. "sqlite3 imagemagick"
# Disk space (see "Disk space" in README.md). The ages are in runner-cleanup.sh.
# auto = a share of the disk size, within limits: 15% (5-20 GB), 4% (2-5 GB),
# and 10% of the Docker disk (2-20 GB). Or give a number of GB.
DISK_LOW_FREE_GB=auto     # under this: warning, notification, emergency cleanup
DISK_MIN_FREE_GB=auto     # under this: a job fails at its start, after one emergency cleanup
BUILD_CACHE_KEEP_GB=auto  # size of the Docker build cache that the daemon and the cleanup keep
TOOL_CACHE_DIR=""         # empty: each runner keeps its own _work/_tool (see README.md)
RUNNER_USER=""            # empty: the user that runs this script. Another name: created if absent
DATA_DIR=""               # a mounted volume for all runner data (see "A data disk" in README.md)
# -----------------------------------------------------------------------------

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -e "$HERE/runner.conf" ]; then
  # shellcheck source=/dev/null
  source "$HERE/runner.conf"
fi
# shellcheck source=runner-groups.sh
source "$HERE/runner-groups.sh"

GROUP_LINES=()
if [ -e "$HERE/runner.conf" ]; then
  read_group_lines "$HERE/runner.conf" || { echo "runner.conf has a bad line: $GROUP_ERROR" >&2; exit 1; }
fi
if [ "${#GROUP_LINES[@]}" -gt 0 ]; then
  [ $# -eq 0 ] || { echo 'runner.conf has GROUP lines: change the counts there, not with an argument' >&2; exit 1; }
  [ -z "$RUNNER_COUNT" ] || { echo "runner.conf has RUNNER_COUNT and GROUP lines. Replace RUNNER_COUNT with GROUP=:$RUNNER_COUNT:<labels>" >&2; exit 1; }
else
  RUNNER_COUNT="${1:-${RUNNER_COUNT:-8}}"
  [[ "$RUNNER_COUNT" =~ ^[1-9][0-9]*$ ]] || {
    echo "Usage: $0 [runner-count]  (RUNNER_COUNT must be a positive integer)" >&2; exit 1
  }
  GROUP_LINES=(":$RUNNER_COUNT:")
fi
[[ -n "$RUNNER_PREFIX" && "$LABELS" =~ [^,[:space:]] ]] || { echo 'Set RUNNER_PREFIX and LABELS in runner.conf (see hosts/example.conf)' >&2; exit 1; }
[[ "$RUNNER_PREFIX" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*-$ ]] || { echo 'RUNNER_PREFIX must be a name ending in -' >&2; exit 1; }
build_wanted || { echo "runner.conf has a bad value: $GROUP_ERROR" >&2; exit 1; }
[[ "$SCOPE" =~ ^(repos/[^/]+/[^/]+|orgs/[^/]+)$ ]] || { echo 'SCOPE must be orgs/ORG or repos/OWNER/REPO' >&2; exit 1; }
[[ "$RUNNER_URL" == "https://github.com/${SCOPE#repos/}" || "$RUNNER_URL" == "https://github.com/${SCOPE#orgs/}" ]] || {
  echo 'RUNNER_URL and SCOPE do not match' >&2; exit 1
}
[[ "$SCOPE" != orgs/YOUR_ORG && "$SCOPE" != repos/YOUR_ORG/* ]] || { echo 'Set RUNNER_URL and SCOPE in runner.conf (copy hosts/example.conf)' >&2; exit 1; }
[[ "$CACHE_DIR" =~ ^/[a-zA-Z0-9_./-]+$ ]] || { echo 'CACHE_DIR must be an absolute path without spaces' >&2; exit 1; }
for v in DISK_LOW_FREE_GB DISK_MIN_FREE_GB BUILD_CACHE_KEEP_GB; do
  [[ "${!v}" =~ ^(auto|[1-9][0-9]*)$ ]] || { echo "$v must be auto or a positive integer" >&2; exit 1; }
done
[[ -z "$TOOL_CACHE_DIR" || "$TOOL_CACHE_DIR" =~ ^/[a-zA-Z0-9_./-]+$ ]] || {
  echo 'TOOL_CACHE_DIR must be empty or an absolute path without spaces' >&2; exit 1
}
RUNNER_USER="${RUNNER_USER:-$USER}"
[[ "$RUNNER_USER" =~ ^[a-z_][a-z0-9_-]{0,30}$ && "$RUNNER_USER" != root ]] || { echo 'RUNNER_USER is not a valid user name' >&2; exit 1; }
[[ -z "$DATA_DIR" || "$DATA_DIR" =~ ^(/[a-zA-Z0-9_-]+)+$ ]] || {
  echo 'DATA_DIR must be empty or an absolute path of letters, digits, "_", and "-"' >&2; exit 1
}
if [ -n "$DATA_DIR" ]; then
  [ "$RUNNER_USER" != "$USER" ] || { echo 'With DATA_DIR, set RUNNER_USER to another user: your own home must not depend on the volume' >&2; exit 1; }
  mountpoint -q "$DATA_DIR" || { echo "$DATA_DIR is not mounted. Mount the data disk first." >&2; exit 1; }
fi
# A plain shell variable: the commands that the script starts do not get it.
disk_webhook_url=${DISK_WEBHOOK_URL:-}
unset DISK_WEBHOOK_URL
[[ -z "$disk_webhook_url" || "$disk_webhook_url" =~ ^https://[^[:space:]\"\\]+$ ]] || {
  echo 'DISK_WEBHOOK_URL must be an https URL' >&2; exit 1
}
test "$(id -u)" -ne 0 || { echo 'Run as a normal user with sudo, not as root' >&2; exit 1; }

# The checks of an earlier setup come before the first change.
RUNNER_HOME=$(getent passwd "$RUNNER_USER" | cut -d: -f6) || true
RUNNER_HOME=${RUNNER_HOME:-${DATA_DIR:-/home}/$RUNNER_USER}
if [ -n "$DATA_DIR" ]; then
  [[ "$RUNNER_HOME" == "$DATA_DIR"/* ]] || {
    echo "The home of $RUNNER_USER is $RUNNER_HOME, not under $DATA_DIR. Use a new RUNNER_USER, or move the home." >&2; exit 1
  }
  [ "$RUNNER_HOME" != "$DATA_DIR/cache" ] || { echo "$RUNNER_HOME is the shared cache. Choose another RUNNER_USER." >&2; exit 1; }
  # The cleanup deletes old files in tmp.
  for path in "$RUNNER_HOME" "$CACHE_DIR" ${TOOL_CACHE_DIR:+"$TOOL_CACHE_DIR"}; do
    [[ "$(realpath -m "$path")/" != "$(realpath -m "$DATA_DIR")"/@(docker|tmp)/* ]] || {
      echo "$path is in a folder for other data ($DATA_DIR/docker or $DATA_DIR/tmp). Choose another RUNNER_USER, CACHE_DIR, or TOOL_CACHE_DIR." >&2; exit 1
    }
  done
fi
if [ -r /etc/github-runner-disk.conf ]; then
  # shellcheck source=/dev/null
  old=$(JOB_TMP_DIR=''; source /etc/github-runner-disk.conf; echo "RUNNER_USER=$RUNNER_USER DATA_DIR=${JOB_TMP_DIR%/tmp}")
  [ "$old" = "RUNNER_USER=$RUNNER_USER DATA_DIR=$DATA_DIR" ] || {
    echo "This host is set up with $old. This script does not move the runner data (see \"Changing these settings later\" in README.md)." >&2; exit 1
  }
fi
for unit in /etc/systemd/system/actions.runner.*."$RUNNER_PREFIX"*.service; do
  [ -e "$unit" ] || continue
  id=${unit##*."$RUNNER_PREFIX"}
  is_ours "${id%.service}" || continue
  grep -qx "User=$RUNNER_USER" "$unit" || {
    echo "${unit##*/} belongs to another user than $RUNNER_USER. Remove that runner first: in its folder, run \"sudo ./svc.sh uninstall\" and \"./config.sh remove\"." >&2; exit 1
  }
done
# The setup keeps the name of each registered runner, but the watchdog looks for RUNNER_PREFIX.
if [ -d "$RUNNER_HOME" ]; then
  registered=$(sudo find "$RUNNER_HOME" -mindepth 2 -maxdepth 2 -type f -path '*/actions-runner-*/.runner')
  while IFS= read -r file; do
    id=${file%/.runner}
    id=${id##*/actions-runner-}
    is_ours "$id" || continue
    name="$RUNNER_PREFIX$id"
    old=$(sudo sed -n 's/.*"agentName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file")
    [ "$old" = "$name" ] || {
      echo "$file has the runner name \"$old\", not \"$name\". Set RUNNER_PREFIX in runner.conf to the prefix of the present names." >&2; exit 1
    }
  done <<<"$registered"
fi
plan_runners "$RUNNER_HOME" || { echo "$PLAN_ERROR" >&2; exit 1; }
{ grep -q '^ID=debian$' /etc/os-release && grep -q '^VERSION_ID="\?13"\?$' /etc/os-release; } || {
  echo 'Debian 13 required' >&2; exit 1
}

case "$(uname -m)" in
  x86_64) ARCH=x64; ARCH_LABEL=X64 ;;
  aarch64) ARCH=arm64; ARCH_LABEL=ARM64 ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
if ! grep -qix "$ARCH_LABEL" < <(tr ',' '\n' <<<"$LABELS"); then
  echo "WARNING: LABELS does not contain $ARCH_LABEL, the architecture of this machine" >&2
fi

echo '== Host packages =='
# libicu76, libkrb5-3, libssl3t64, and zlib1g are the runner's own dependencies.
# docker.io holds only the daemon. The docker client is docker-cli, which
# docker.io only recommends, so --no-install-recommends skips it. docker-buildx
# is the buildx plugin, for jobs that run `docker buildx build`.
sudo apt-get update
# shellcheck disable=SC2086
sudo apt-get install -y --no-install-recommends \
  bash ca-certificates curl git git-lfs jq tar gzip unzip zip zstd xz-utils \
  build-essential pkg-config python3 python3-venv util-linux procps iproute2 \
  libicu76 libkrb5-3 libssl3t64 zlib1g docker.io docker-cli docker-buildx \
  $EXTRA_APT_PACKAGES
sudo systemctl enable --now docker

echo '== Runner user =='
if ! id -u "$RUNNER_USER" >/dev/null 2>&1; then
  sudo useradd --create-home --home-dir "$RUNNER_HOME" --key HOME_MODE=0755 --shell /bin/bash "$RUNNER_USER"
  echo "created $RUNNER_USER with the home $RUNNER_HOME"
fi
RUNNER_UID=$(id -u "$RUNNER_USER")
RUNNER_GID=$(id -g "$RUNNER_USER")
# The home is gone after a new format of the volume.
sudo test -d "$RUNNER_HOME" || sudo install -d -m 755 -o "$RUNNER_UID" -g "$RUNNER_GID" "$RUNNER_HOME"
[ -r "$RUNNER_HOME" ] && [ -x "$RUNNER_HOME" ] || {
  echo "This script reads the runner folders as $USER, but $USER cannot read $RUNNER_HOME. Use a new RUNNER_USER, or run: sudo chmod 755 $RUNNER_HOME" >&2; exit 1
}
as_runner() { if [ "$RUNNER_USER" = "$USER" ]; then "$@"; else sudo -u "$RUNNER_USER" -H -- "$@"; fi; }

docker_group_added=0
if ! grep -qx docker < <(id -nG "$RUNNER_USER" | tr ' ' '\n'); then
  # Container jobs need the socket. The runner services pick the group up when they start.
  sudo usermod -aG docker "$RUNNER_USER"
  docker_group_added=1
fi
if ! as_runner bash -c 'command -v uv' >/dev/null; then
  # Debian 13 does not package uv.
  curl -LsSf https://astral.sh/uv/install.sh \
    | sudo env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
fi

# need_mount <unit>: the unit starts only while the volume is mounted.
# RequiresMountsFor waits for the mount, but it does nothing if no mount unit
# exists for the path, for example for a disk that was mounted by hand.
need_mount() {
  local dropin="/etc/systemd/system/$1.d/data-volume.conf"
  if [ -n "$DATA_DIR" ]; then
    sudo install -d -m 755 "${dropin%/*}"
    printf '[Unit]\nRequiresMountsFor=%s\nAssertPathIsMountPoint=%s\n' "$DATA_DIR" "$DATA_DIR" | sudo tee "$dropin" >/dev/null
  else
    sudo rm -f "$dropin"
  fi
  sudo systemctl daemon-reload
}

# cache_dir <folder>: creates the folder for the runner user. After a change of
# RUNNER_USER, the folder and its files still belong to the old user.
cache_dir() {
  local owner
  if [ -d "$1" ]; then
    owner=$(stat -c %u "$1/")
    if [ "$owner" != 0 ] && [ "$owner" != "$RUNNER_UID" ]; then
      echo "giving $1 to $RUNNER_USER"
      sudo chown -R "$RUNNER_UID:$RUNNER_GID" "$1/"
    fi
  fi
  sudo install -d -m 755 -o "$RUNNER_UID" -g "$RUNNER_GID" "$1"
}

echo '== Shared cache =='
JOB_TMP_DIR=
if [ -n "$DATA_DIR" ]; then
  # Workflows can mount a fixed path under CACHE_DIR into a container, so
  # CACHE_DIR keeps its path and links to the volume.
  cache_dir "$DATA_DIR/cache"
  if ! [ "$CACHE_DIR" -ef "$DATA_DIR/cache" ]; then
    [ ! -L "$CACHE_DIR" ] || { echo "$CACHE_DIR links to another place than $DATA_DIR/cache" >&2; exit 1; }
    if [ -d "$CACHE_DIR" ]; then
      sudo rmdir "$CACHE_DIR" || { echo "$CACHE_DIR is not empty. Delete it, or run: sudo mv -T $CACHE_DIR $DATA_DIR/cache. Then rerun." >&2; exit 1; }
    fi
    sudo mkdir -p "$(dirname "$CACHE_DIR")"
    sudo ln -sT "$DATA_DIR/cache" "$CACHE_DIR"
  fi
  # Debian 13 keeps /tmp in memory. The jobs get a TMPDIR on the volume.
  JOB_TMP_DIR=$DATA_DIR/tmp
  sudo install -d -m 1777 "$JOB_TMP_DIR"
else
  cache_dir "$CACHE_DIR"
fi
if [ -n "$TOOL_CACHE_DIR" ]; then
  cache_dir "$TOOL_CACHE_DIR"
fi

# Runner.Worker only exists while a runner executes a job. The pattern has no
# $HOME prefix, because the process path differs from $HOME if $HOME holds a
# symlink. After a self-update, bin is a symlink to bin.<version>.
is_busy() {
  pgrep -u "$RUNNER_UID" -f "/actions-runner-$1/bin[^/]*/Runner\.Worker" >/dev/null
}
any_busy() {
  pgrep -u "$RUNNER_UID" -f '/actions-runner-[a-z0-9-]+/bin[^/]*/Runner\.Worker' >/dev/null
}

# auto_gb <value> <percent> <min> <max> <path>: runner-cleanup.sh has the same rule.
auto_gb() {
  local value=$1 percent=$2 min=$3 max=$4 path=$5 size
  if [ "$value" != auto ]; then echo "$value"; return; fi
  size=$(df -P -k "$path" | awk 'NR == 2 {print int($2 / 1048576)}')
  value=$((size * percent / 100))
  if [ "$value" -lt "$min" ]; then value=$min; fi
  if [ "$value" -gt "$max" ]; then value=$max; fi
  echo "$value"
}

echo '== Disk space =='
cleanup_state=/var/lib/github-runner-cleanup
sudo install -d -m 755 "$cleanup_state"
if [ -n "$DATA_DIR" ]; then
  docker_root=$DATA_DIR/docker
  sudo install -d -m 710 "$docker_root"
else
  docker_root=$(sudo docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
fi
DISK_LOW_FREE_GB=$(auto_gb "$DISK_LOW_FREE_GB" 15 5 20 "$RUNNER_HOME")
DISK_MIN_FREE_GB=$(auto_gb "$DISK_MIN_FREE_GB" 4 2 5 "$RUNNER_HOME")
BUILD_CACHE_KEEP_GB=$(auto_gb "$BUILD_CACHE_KEEP_GB" 10 2 20 "$(sudo test -d "$docker_root" && echo "$docker_root" || echo /)")
((DISK_MIN_FREE_GB < DISK_LOW_FREE_GB)) || { echo 'DISK_MIN_FREE_GB must be below DISK_LOW_FREE_GB' >&2; exit 1; }
echo "DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB DISK_MIN_FREE_GB=$DISK_MIN_FREE_GB BUILD_CACHE_KEEP_GB=$BUILD_CACHE_KEEP_GB"
config=$(mktemp)
printf 'RUNNER_HOME=%q\nRUNNER_USER=%q\nRUNNER_DIRS=%q\nDOCKER_ROOT=%q\nDISK_LOW_FREE_GB=%q\nDISK_MIN_FREE_GB=%q\nBUILD_CACHE_KEEP_GB=%q\nEMERGENCY_COOLDOWN_MIN=15\nTOOL_CACHE_DIR=%q\nJOB_TMP_DIR=%q\n' \
  "$RUNNER_HOME" "$RUNNER_USER" "$RUNNER_HOME/actions-runner-*" "$docker_root" "$DISK_LOW_FREE_GB" "$DISK_MIN_FREE_GB" "$BUILD_CACHE_KEEP_GB" "$TOOL_CACHE_DIR" "$JOB_TMP_DIR" >"$config"
sudo install -m 644 "$config" /etc/github-runner-disk.conf
rm -f "$config"
sudo install -m 755 "$HERE/runner-cleanup.sh" /usr/local/sbin/github-runner-cleanup
# The runner refuses a hook path that does not end in .sh, and fails the job.
sudo install -m 755 "$HERE/runner-job-started.sh" /usr/local/bin/github-runner-job-started.sh
sudo install -m 755 "$HERE/runner-job-completed.sh" /usr/local/bin/github-runner-job-completed.sh
# The hooks run as the runner user. They need these two root commands only.
sudoers=$(mktemp)
printf '%s ALL=(root) NOPASSWD: /usr/bin/systemctl start github-runner-cleanup.service, /usr/local/sbin/github-runner-cleanup --fix-owner *\n' \
  "$RUNNER_USER" >"$sudoers"
sudo visudo -cqf "$sudoers"
sudo install -m 440 "$sudoers" /etc/sudoers.d/github-runner-cleanup
rm -f "$sudoers"
for unit in github-runner-cleanup.service github-runner-cleanup.timer; do
  sudo install -m 644 "$HERE/$unit" "/etc/systemd/system/$unit"
done
sudo systemctl daemon-reload
sudo systemctl enable --now github-runner-cleanup.timer
if [ -n "$disk_webhook_url" ]; then
  sudo install -d -m 700 /var/lib/github-runner-watchdog
  printf '%s' "$disk_webhook_url" | sudo tee /var/lib/github-runner-watchdog/disk-webhook >/dev/null
  sudo chmod 600 /var/lib/github-runner-watchdog/disk-webhook
  echo 'Saved the disk webhook'
fi
unset disk_webhook_url

echo '== Docker settings =='
# BuildKit garbage collection keeps the build cache near BUILD_CACHE_KEEP_GB.
# With DATA_DIR, Docker also keeps its data on the volume.
# Merge the keys into daemon.json and keep the other keys.
need_mount docker.service
daemon_json=/etc/docker/daemon.json
restart_pending=$cleanup_state/docker-restart-pending
current='{}'
if sudo test -s "$daemon_json"; then current=$(sudo cat "$daemon_json"); fi
merged=$(jq --arg keep "${BUILD_CACHE_KEEP_GB}GB" --arg root "${DATA_DIR:+$docker_root}" \
  '.builder.gc.enabled = true | .builder.gc.defaultKeepStorage = $keep
   | if $root != "" then ."data-root" = $root else . end' <<<"$current") || {
  echo "$daemon_json is not valid JSON. Fix it, then rerun." >&2; exit 1
}
if [ "$(jq -S . <<<"$current")" != "$(jq -S . <<<"$merged")" ]; then
  config=$(mktemp)
  printf '%s\n' "$merged" >"$config"
  sudo dockerd --validate --config-file "$config" >/dev/null
  if sudo test -s "$daemon_json"; then sudo cp "$daemon_json" "$daemon_json.bak"; fi
  sudo install -D -m 644 "$config" "$daemon_json"
  rm -f "$config"
  echo "Updated $daemon_json"
  sudo touch "$restart_pending"
fi
if sudo test -e "$restart_pending"; then
  # A Docker restart stops the containers of running jobs.
  if any_busy; then
    echo "WARNING: Docker needs a restart to use $daemon_json, but a runner runs a job." >&2
    echo "Rerun the script when no job runs, or run: sudo systemctl restart docker" >&2
  else
    sudo systemctl restart docker
    sudo rm -f "$restart_pending"
  fi
fi

echo '== Runner release =='
# Latest version from the unauthenticated releases redirect (no API token).
VER=$(curl -fsSI https://github.com/actions/runner/releases/latest \
  | awk -F'/tag/v' 'tolower($0) ~ /^location:/ {print $2}' | tr -d '\r\n')
[ -n "$VER" ] || { echo 'Could not determine runner version' >&2; exit 1; }
asset="actions-runner-linux-$ARCH-$VER.tar.gz"
TARBALL="$HOME/.cache/$asset"
if [ ! -f "$TARBALL" ]; then
  digest=$(curl -fsSL "https://api.github.com/repos/actions/runner/releases/tags/v$VER" \
    | jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest // empty')
  [[ "$digest" =~ ^sha256:[a-fA-F0-9]{64}$ ]] || { echo "Missing SHA256 digest for $asset" >&2; exit 1; }
  mkdir -p "$HOME/.cache"
  curl -fsSL -o "$TARBALL.part" "https://github.com/actions/runner/releases/download/v$VER/$asset"
  echo "${digest#sha256:}  $TARBALL.part" | sha256sum -c -
  mv "$TARBALL.part" "$TARBALL"
fi
find "$HOME/.cache" -maxdepth 1 -type f -regex ".*/actions-runner-linux-$ARCH-[0-9.]+\.tar\.gz\(\.part\)?" ! -name "$asset" -delete

echo '== Runners =='
# Remove the runners that the settings do not want.
# The plan of the start can miss a home that this user could not read then.
plan_runners "$RUNNER_HOME" || { echo "$PLAN_ERROR" >&2; exit 1; }
extras=("${EXTRAS[@]}")

# run_config <token> <config.sh arguments...>: runs config.sh in the current
# folder as the runner user. The token goes through stdin and the environment,
# so it shows neither in the process list nor in the log of sudo.
run_config() {
  local token=$1
  shift
  # shellcheck disable=SC2016  # The inner bash expands these.
  as_runner bash -c 'IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN && export ACTIONS_RUNNER_INPUT_TOKEN && exec ./config.sh "$@" </dev/null' \
    config.sh "$@" <<<"$token"
}

stop_if_busy() {
  if is_busy "$1"; then
    echo "$RUNNER_PREFIX$1 is busy with a job. Wait for it to finish, then rerun." >&2
    exit 1
  fi
}

if [ "${#extras[@]}" -gt 0 ]; then
  echo "Runners that the settings do not want, to remove: ${extras[*]/#/$RUNNER_PREFIX}"
fi

# Check all the extra runners before the script removes a runner.
need_remove_token=0
for i in "${extras[@]}"; do
  stop_if_busy "$i"
  if [ -f "$RUNNER_HOME/actions-runner-$i/.runner" ]; then need_remove_token=1; fi
done
if [ "$need_remove_token" = 1 ]; then
  if [ -z "${REMOVE_TOKEN:-}" ]; then
    read -rsp "Removal token for $RUNNER_URL: " REMOVE_TOKEN; echo
  fi
  test -n "$REMOVE_TOKEN" || { echo 'Removal token is empty' >&2; exit 1; }
fi

for i in "${extras[@]}"; do
  name="$RUNNER_PREFIX$i"
  dir="$RUNNER_HOME/actions-runner-$i"
  # Check again. The runner can accept a job while the script waits for the token.
  stop_if_busy "$i"
  (
    cd "$dir"
    # config.sh remove refuses while the service is installed.
    if [ -s .service ]; then
      unit=$(cat .service)
      sudo ./svc.sh stop || true
      sudo ./svc.sh uninstall
      sudo rm -f "/etc/systemd/system/$unit.d/data-volume.conf"
      if [ -d "/etc/systemd/system/$unit.d" ]; then sudo rmdir --ignore-fail-on-non-empty "/etc/systemd/system/$unit.d"; fi
    fi
    if [ -f .runner ]; then
      run_config "$REMOVE_TOKEN" remove
    fi
  )
  # Container jobs can leave root-owned files in _work.
  sudo rm -rf "$dir"
  sudo rm -f "/var/lib/github-runner-watchdog/$name.strikes"
  echo "removed $name"
done
unset REMOVE_TOKEN

need_token=0
for i in "${WANTED_IDS[@]}"; do
  [ -f "$RUNNER_HOME/actions-runner-$i/.runner" ] || need_token=1
done
if [ "$need_token" = 1 ] && [ -z "${REG_TOKEN:-}" ]; then
  read -rsp "Registration token for $RUNNER_URL: " REG_TOKEN; echo
fi

# The lines of .env that this script owns. Other lines stay.
managed_env_keys='RUNNER_SHARED_CACHE|ACTIONS_RUNNER_HOOK_JOB_STARTED|ACTIONS_RUNNER_HOOK_JOB_COMPLETED|RUNNER_TOOL_CACHE'
managed_env=(
  "RUNNER_SHARED_CACHE=$CACHE_DIR"
  'ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/bin/github-runner-job-started.sh'
  'ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/bin/github-runner-job-completed.sh'
)
if [ -n "$TOOL_CACHE_DIR" ]; then managed_env+=("RUNNER_TOOL_CACHE=$TOOL_CACHE_DIR"); fi
if [ -n "$JOB_TMP_DIR" ]; then
  managed_env_keys+='|TMPDIR'
  managed_env+=("TMPDIR=$JOB_TMP_DIR")
fi

for k in "${!WANTED_IDS[@]}"; do
  i=${WANTED_IDS[k]}
  name="$RUNNER_PREFIX$i"
  dir="$RUNNER_HOME/actions-runner-$i"
  if [ -f "$dir/.runner" ]; then
    echo "$name already configured in $dir; skipping registration"
  else
    test -n "${REG_TOKEN:-}" || { echo 'Registration token is empty' >&2; exit 1; }
    as_runner mkdir -p "$dir"
    # A runner of a group never replaces one that GitHub knows: with the group
    # in it, the name can be the one of a runner of another host.
    replace=(--replace)
    if [[ "$i" == *[!0-9]* ]]; then
      as_runner tee "$dir/$MARKER" <<<"$i" >/dev/null
      if [ "${REPLACE_NAMED:-}" != yes ]; then replace=(); fi
    fi
    as_runner tar xz -C "$dir" <"$TARBALL"
    (cd "$dir" && run_config "$REG_TOKEN" --url "$RUNNER_URL" --name "$name" \
      --labels "${WANTED_LABELS[k]}" --work _work --unattended "${replace[@]}")
  fi

  # The runner reads .env at its start and passes it to every job.
  as_runner touch "$dir/.env"
  env_old=$(mktemp)
  env_new=$(mktemp)
  as_runner cat "$dir/.env" >"$env_old"
  {
    grep -Ev "^($managed_env_keys)=" "$env_old" || [ $? -eq 1 ]   # 1: no other lines
    printf '%s\n' "${managed_env[@]}"
  } >"$env_new"
  env_changed=0
  cmp -s "$env_new" "$env_old" || env_changed=1

  if [ ! -s "$dir/.service" ]; then
    as_runner tee "$dir/.env" <"$env_new" >/dev/null
    # After a new format of the volume, the service of the lost runner is still
    # there, and svc.sh refuses to install over it.
    for unit in /etc/systemd/system/actions.runner.*.service; do
      grep -qsxF "WorkingDirectory=$dir" "$unit" || continue
      sudo systemctl disable --now "${unit##*/}"
      sudo rm -f "$unit"
    done
    (cd "$dir" && sudo ./svc.sh install "$RUNNER_USER")
    need_mount "$(cat "$dir/.service")"
    (cd "$dir" && sudo ./svc.sh start)
    rm -f "$env_old" "$env_new"
    continue
  fi
  need_mount "$(cat "$dir/.service")"
  if [ "$env_changed" = 1 ] || [ "$docker_group_added" = 1 ]; then
    # A restart stops a running job. Write .env only just before the restart,
    # so that Ctrl-C here leaves a change that a rerun applies.
    waited=0
    while is_busy "$i"; do
      [ "$waited" = 1 ] || echo "$name runs a job. Waiting for it to end before the restart (Ctrl-C is safe)."
      waited=1
      sleep 10
    done
    as_runner tee "$dir/.env" <"$env_new" >/dev/null
    sudo systemctl restart "$(cat "$dir/.service")"
  fi
  rm -f "$env_old" "$env_new"
done
unset REG_TOKEN

echo '== Watchdog =='
state=/var/lib/github-runner-watchdog
sudo install -d -m 700 "$state"
check_token() {
  # The token goes through stdin, so it does not show in the process list.
  curl -s -o /dev/null -w '%{http_code}' -H @- \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/$SCOPE/actions/runners?per_page=1" <<<"Authorization: Bearer $1"
}
# Check a new token before it is saved, so a bad paste is never stored.
if sudo test -s "$state/token"; then
  token=$(sudo cat "$state/token")
else
  token="${WATCHDOG_TOKEN:-}"
  [ -n "$token" ] || { read -rsp 'Watchdog PAT (read-only self-hosted runners): ' token; echo; }
  test -n "$token" || { echo 'Watchdog token is empty' >&2; exit 1; }
fi
unset WATCHDOG_TOKEN
code=$(check_token "$token")
if [ "$code" != 200 ]; then
  echo "Token check failed: HTTP $code for $SCOPE/actions/runners (401/403 = bad token, 404 = wrong SCOPE or missing permission)" >&2
  echo "To replace a stored token: sudo rm $state/token, then rerun." >&2
  exit 1
fi
printf '%s' "$token" | sudo tee "$state/token" >/dev/null
sudo chmod 600 "$state/token"
unset token

# The script before its settings: it also reads the settings of an older version.
sudo install -m 755 "$HERE/runner-watchdog.sh" /usr/local/sbin/github-runner-watchdog
config=$(mktemp)
printf 'SCOPE=%q\nRUNNER_PREFIX=%q\nRUNNER_IDS=%q\nRUNNER_HOME=%q\n' \
  "$SCOPE" "$RUNNER_PREFIX" "${WANTED_IDS[*]}" "$RUNNER_HOME" >"$config"
sudo install -m 600 "$config" /etc/github-runners.conf
rm -f "$config"
for unit in github-runner-watchdog.service github-runner-watchdog.timer; do
  sudo install -m 644 "$HERE/$unit" "/etc/systemd/system/$unit"
done
sudo systemctl daemon-reload
sudo systemctl enable --now github-runner-watchdog.timer

echo
echo 'Done. Check:'
echo "  systemctl list-units 'actions.runner.*'"
echo '  journalctl -t github-runner-watchdog -f'
echo '  journalctl -t github-runner-cleanup'
echo '  sudo github-runner-cleanup --dry-run'
