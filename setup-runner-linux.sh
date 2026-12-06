#!/bin/bash
# setup-runner-linux.sh  (no gh, no account sign-in on this machine)
# One-time setup for a Debian 13 machine (bare metal, VM, or VPS) as a
# dedicated GitHub Actions runner box.
#
# Run as the user that will own the runners; it sudos for packages, systemd
# units, and the watchdog. Safe to re-run: configured runners and the stored
# watchdog token are kept.
#
# Usage: ./setup-runner-linux.sh [runner-count]
# A rerun reconciles the host to the runner count: it adds the missing runners
# and removes the runners with a number above the count. The argument
# overrides RUNNER_COUNT below for one run; it is not saved.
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

# ---- edit these -------------------------------------------------------------
RUNNER_URL="https://github.com/YOUR_ORG"   # org URL, or https://github.com/OWNER/REPO
SCOPE="orgs/YOUR_ORG"                      # API path matching RUNNER_URL: orgs/ORG or repos/OWNER/REPO
RUNNER_COUNT=8
RUNNER_PREFIX="cachyos-sff-"
LABELS="self-hosted,Linux,X64,home-linux,cachyos-sff"
CACHE_DIR="/var/cache/github-runners"      # shared cache, exported to jobs as RUNNER_SHARED_CACHE
EXTRA_APT_PACKAGES=""                      # space-separated, e.g. "sqlite3 imagemagick"
# Disk space (see "Disk space" in README.md). The ages are in runner-cleanup.sh.
# auto = a share of the disk size, within limits: 15% (5-20 GB), 4% (2-5 GB),
# and 10% of the Docker disk (2-20 GB). Or give a number of GB.
DISK_LOW_FREE_GB=auto     # under this: warning, notification, emergency cleanup
DISK_MIN_FREE_GB=auto     # under this: a job fails at its start, after one emergency cleanup
BUILD_CACHE_KEEP_GB=auto  # size of the Docker build cache that the daemon and the cleanup keep
TOOL_CACHE_DIR=""         # empty: each runner keeps its own _work/_tool (see README.md)
# -----------------------------------------------------------------------------

HERE="$(cd "$(dirname "$0")" && pwd)"

RUNNER_COUNT="${1:-$RUNNER_COUNT}"
[[ "$RUNNER_COUNT" =~ ^[1-9][0-9]*$ ]] || {
  echo "Usage: $0 [runner-count]  (RUNNER_COUNT must be a positive integer)" >&2; exit 1
}
[[ "$RUNNER_PREFIX" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*-$ ]] || { echo 'RUNNER_PREFIX must be a name ending in -' >&2; exit 1; }
[[ "$SCOPE" =~ ^(repos/[^/]+/[^/]+|orgs/[^/]+)$ ]] || { echo 'SCOPE must be orgs/ORG or repos/OWNER/REPO' >&2; exit 1; }
[[ "$RUNNER_URL" == "https://github.com/${SCOPE#repos/}" || "$RUNNER_URL" == "https://github.com/${SCOPE#orgs/}" ]] || {
  echo 'RUNNER_URL and SCOPE do not match' >&2; exit 1
}
[[ "$CACHE_DIR" =~ ^/[a-zA-Z0-9_./-]+$ ]] || { echo 'CACHE_DIR must be an absolute path without spaces' >&2; exit 1; }
for v in DISK_LOW_FREE_GB DISK_MIN_FREE_GB BUILD_CACHE_KEEP_GB; do
  [[ "${!v}" =~ ^(auto|[1-9][0-9]*)$ ]] || { echo "$v must be auto or a positive integer" >&2; exit 1; }
done
[[ -z "$TOOL_CACHE_DIR" || "$TOOL_CACHE_DIR" =~ ^/[a-zA-Z0-9_./-]+$ ]] || {
  echo 'TOOL_CACHE_DIR must be empty or an absolute path without spaces' >&2; exit 1
}
# A plain shell variable: the commands that the script starts do not get it.
disk_webhook_url=${DISK_WEBHOOK_URL:-}
unset DISK_WEBHOOK_URL
[[ -z "$disk_webhook_url" || "$disk_webhook_url" =~ ^https://[^[:space:]\"\\]+$ ]] || {
  echo 'DISK_WEBHOOK_URL must be an https URL' >&2; exit 1
}
test "$(id -u)" -ne 0 || { echo 'Run as the user who will own the runners, not root' >&2; exit 1; }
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
docker_group_added=0
if ! grep -qx docker < <(id -nG "$USER" | tr ' ' '\n'); then
  # Container jobs need the socket. The runner services pick the group up when they start.
  sudo usermod -aG docker "$USER"
  docker_group_added=1
fi
if ! command -v uv >/dev/null; then
  # Debian 13 does not package uv.
  curl -LsSf https://astral.sh/uv/install.sh \
    | sudo env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
fi

echo '== Shared cache =='
sudo install -d -m 755 -o "$(id -u)" -g "$(id -g)" "$CACHE_DIR"
if [ -n "$TOOL_CACHE_DIR" ]; then
  sudo install -d -m 755 -o "$(id -u)" -g "$(id -g)" "$TOOL_CACHE_DIR"
fi

# Runner.Worker only exists while a runner executes a job. The pattern has no
# $HOME prefix, because the process path differs from $HOME if $HOME holds a
# symlink. After a self-update, bin is a symlink to bin.<version>.
is_busy() {
  pgrep -u "$(id -u)" -f "/actions-runner-$1/bin[^/]*/Runner\.Worker" >/dev/null
}
any_busy() {
  pgrep -u "$(id -u)" -f '/actions-runner-[0-9]+/bin[^/]*/Runner\.Worker' >/dev/null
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
docker_root=$(sudo docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
DISK_LOW_FREE_GB=$(auto_gb "$DISK_LOW_FREE_GB" 15 5 20 "$HOME")
DISK_MIN_FREE_GB=$(auto_gb "$DISK_MIN_FREE_GB" 4 2 5 "$HOME")
BUILD_CACHE_KEEP_GB=$(auto_gb "$BUILD_CACHE_KEEP_GB" 10 2 20 "$(sudo test -d "$docker_root" && echo "$docker_root" || echo /)")
((DISK_MIN_FREE_GB < DISK_LOW_FREE_GB)) || { echo 'DISK_MIN_FREE_GB must be below DISK_LOW_FREE_GB' >&2; exit 1; }
echo "DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB DISK_MIN_FREE_GB=$DISK_MIN_FREE_GB BUILD_CACHE_KEEP_GB=$BUILD_CACHE_KEEP_GB"
config=$(mktemp)
printf 'RUNNER_HOME=%q\nRUNNER_USER=%q\nRUNNER_DIRS=%q\nDOCKER_ROOT=%q\nDISK_LOW_FREE_GB=%q\nDISK_MIN_FREE_GB=%q\nBUILD_CACHE_KEEP_GB=%q\nEMERGENCY_COOLDOWN_MIN=15\nTOOL_CACHE_DIR=%q\n' \
  "$HOME" "$USER" "$HOME/actions-runner-*" "$docker_root" "$DISK_LOW_FREE_GB" "$DISK_MIN_FREE_GB" "$BUILD_CACHE_KEEP_GB" "$TOOL_CACHE_DIR" >"$config"
sudo install -m 644 "$config" /etc/github-runner-disk.conf
rm -f "$config"
sudo install -m 755 "$HERE/runner-cleanup.sh" /usr/local/sbin/github-runner-cleanup
# The runner refuses a hook path that does not end in .sh, and fails the job.
sudo install -m 755 "$HERE/runner-job-started.sh" /usr/local/bin/github-runner-job-started.sh
sudo install -m 755 "$HERE/runner-job-completed.sh" /usr/local/bin/github-runner-job-completed.sh
# The hooks run as the runner user. They need these two root commands only.
sudoers=$(mktemp)
printf '%s ALL=(root) NOPASSWD: /usr/bin/systemctl start github-runner-cleanup.service, /usr/local/sbin/github-runner-cleanup --fix-owner *\n' \
  "$USER" >"$sudoers"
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

echo '== Docker build cache limit =='
# BuildKit garbage collection keeps the build cache near BUILD_CACHE_KEEP_GB.
# Merge the keys into daemon.json and keep the other keys.
daemon_json=/etc/docker/daemon.json
restart_pending=$cleanup_state/docker-restart-pending
current='{}'
if sudo test -s "$daemon_json"; then current=$(sudo cat "$daemon_json"); fi
merged=$(jq --arg keep "${BUILD_CACHE_KEEP_GB}GB" \
  '.builder.gc.enabled = true | .builder.gc.defaultKeepStorage = $keep' <<<"$current") || {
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

echo '== Runners =='
# Remove the runners with a number above RUNNER_COUNT.
extras=()
for dir in "$HOME"/actions-runner-*; do
  [ -d "$dir" ] || continue
  i=${dir##*/actions-runner-}
  [[ "$i" =~ ^[0-9]+$ ]] || continue
  if ((10#$i > RUNNER_COUNT)); then extras+=("$i"); fi
done

stop_if_busy() {
  if is_busy "$1"; then
    echo "$RUNNER_PREFIX$1 is busy with a job. Wait for it to finish, then rerun." >&2
    exit 1
  fi
}

if [ "${#extras[@]}" -gt 0 ]; then
  echo "Runners above the count of $RUNNER_COUNT, to remove: ${extras[*]/#/$RUNNER_PREFIX}"
fi

# Check all the extra runners before the script removes a runner.
need_remove_token=0
for i in "${extras[@]}"; do
  stop_if_busy "$i"
  if [ -f "$HOME/actions-runner-$i/.runner" ]; then need_remove_token=1; fi
done
if [ "$need_remove_token" = 1 ]; then
  if [ -z "${REMOVE_TOKEN:-}" ]; then
    read -rsp "Removal token for $RUNNER_URL: " REMOVE_TOKEN; echo
  fi
  test -n "$REMOVE_TOKEN" || { echo 'Removal token is empty' >&2; exit 1; }
fi

for i in "${extras[@]}"; do
  name="$RUNNER_PREFIX$i"
  dir="$HOME/actions-runner-$i"
  # Check again. The runner can accept a job while the script waits for the token.
  stop_if_busy "$i"
  (
    cd "$dir"
    # config.sh remove refuses while the service is installed.
    if [ -s .service ]; then
      sudo ./svc.sh stop || true
      sudo ./svc.sh uninstall
    fi
    if [ -f .runner ]; then
      ./config.sh remove --token "$REMOVE_TOKEN"
    fi
  )
  # Container jobs can leave root-owned files in _work.
  sudo rm -rf "$dir"
  sudo rm -f "/var/lib/github-runner-watchdog/$name.strikes"
  echo "removed $name"
done
unset REMOVE_TOKEN

need_token=0
for ((i=1; i<=RUNNER_COUNT; i++)); do
  [ -f "$HOME/actions-runner-$i/.runner" ] || need_token=1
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

for ((i=1; i<=RUNNER_COUNT; i++)); do
  name="$RUNNER_PREFIX$i"
  dir="$HOME/actions-runner-$i"
  if [ -f "$dir/.runner" ]; then
    echo "$name already configured in $dir; skipping registration"
  else
    test -n "${REG_TOKEN:-}" || { echo 'Registration token is empty' >&2; exit 1; }
    mkdir -p "$dir"
    tar xzf "$TARBALL" -C "$dir"
    (cd "$dir" && ./config.sh --url "$RUNNER_URL" --token "$REG_TOKEN" --name "$name" \
      --labels "$LABELS" --work _work --unattended --replace)
  fi

  # The runner reads .env at its start and passes it to every job.
  touch "$dir/.env"
  env_new=$(mktemp)
  {
    grep -Ev "^($managed_env_keys)=" "$dir/.env" || true
    printf '%s\n' "${managed_env[@]}"
  } >"$env_new"
  env_changed=0
  cmp -s "$env_new" "$dir/.env" || env_changed=1

  if [ ! -s "$dir/.service" ]; then
    cat "$env_new" >"$dir/.env"
    (cd "$dir" && sudo ./svc.sh install "$USER" && sudo ./svc.sh start)
  elif [ "$env_changed" = 1 ] || [ "$docker_group_added" = 1 ]; then
    # A restart stops a running job. Write .env only just before the restart,
    # so that Ctrl-C here leaves a change that a rerun applies.
    waited=0
    while is_busy "$i"; do
      [ "$waited" = 1 ] || echo "$name runs a job. Waiting for it to end before the restart (Ctrl-C is safe)."
      waited=1
      sleep 10
    done
    cat "$env_new" >"$dir/.env"
    sudo systemctl restart "$(cat "$dir/.service")"
  fi
  rm -f "$env_new"
done
unset REG_TOKEN

echo '== Watchdog =='
state=/var/lib/github-runner-watchdog
sudo install -d -m 700 "$state"
check_token() {
  curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $1" \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/$SCOPE/actions/runners?per_page=1"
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

config=$(mktemp)
printf 'SCOPE=%q\nRUNNER_PREFIX=%q\nRUNNER_COUNT=%q\nRUNNER_HOME=%q\n' \
  "$SCOPE" "$RUNNER_PREFIX" "$RUNNER_COUNT" "$HOME" >"$config"
sudo install -m 600 "$config" /etc/github-runners.conf
rm -f "$config"
sudo install -m 755 "$HERE/runner-watchdog.sh" /usr/local/sbin/github-runner-watchdog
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
