#!/bin/bash
# runner-cleanup.sh
#
# Frees disk space on a runner box. It removes only data that regenerates:
# old Docker build cache, images, and stopped containers, the files that a
# runner self-update leaves, old runner logs, and old temporary files. It also
# gives the files of other owners under each runner's _work back to the runner
# user. It never touches a runner that runs a job, the registration files of a
# runner, or CACHE_DIR.
#
# Installed by setup-runner-linux.sh as /usr/local/sbin/github-runner-cleanup
# and run as root:
#   - by github-runner-cleanup.timer once a day (the normal pass),
#   - by the watchdog every two minutes with --check,
#   - by the job-started hook, through the service, when free space is under
#     DISK_MIN_FREE_GB, and with --fix-owner, through sudo.
# If free space is under DISK_LOW_FREE_GB, the run adds the emergency pass.
#
# It also runs as the plain runner user on a machine that this repository did
# not set up. Then it skips the steps that need root, with one log line each.
# Give the settings as environment variables, for example:
#   RUNNER_DIRS='/opt/github-runners/*' ./runner-cleanup.sh --dry-run
#
# Usage: github-runner-cleanup [--dry-run] [--emergency]
#        github-runner-cleanup --check [--dry-run]
#        github-runner-cleanup --fix-owner <runner dir>
#   --dry-run    Print each action and the space it frees. Change nothing.
#   --emergency  Add the emergency pass, also when free space is fine.
#   --check      Check free space only: warn, notify, start the cleanup service.
#   --fix-owner  Give the files under <runner dir>/_work back to the runner user.
set -euo pipefail

# Ages of the normal pass.
DIAG_MAX_AGE_DAYS=7          # runner _diag logs
TEMP_MAX_AGE_DAYS=2          # files in each runner's _work/_temp
TMP_MAX_AGE_DAYS=2           # files of the runner user in /tmp
IMAGE_MAX_AGE_DAYS=3         # unused Docker images and stopped containers
BUILD_CACHE_MAX_AGE_DAYS=7   # Docker build cache records not used for this long
# Recovery margin: a low disk counts as fine again at DISK_LOW_FREE_GB + this.
RECOVER_MARGIN_GB=2

# The environment can set these. /etc/github-runner-disk.conf, if present,
# overrides the environment. "auto" sizes a value from the disk size.
RUNNER_USER=${RUNNER_USER:-}
RUNNER_HOME=${RUNNER_HOME:-}
RUNNER_DIRS=${RUNNER_DIRS:-}             # runner folders or glob patterns, space-separated
DOCKER_ROOT=${DOCKER_ROOT:-/var/lib/docker}
DISK_LOW_FREE_GB=${DISK_LOW_FREE_GB:-auto}
BUILD_CACHE_KEEP_GB=${BUILD_CACHE_KEEP_GB:-auto}
EMERGENCY_COOLDOWN_MIN=${EMERGENCY_COOLDOWN_MIN:-15}
TOOL_CACHE_DIR=${TOOL_CACHE_DIR:-}
TMP_DIR=${TMP_DIR:-/tmp}
JOB_TMP_DIR=${JOB_TMP_DIR:-}             # the TMPDIR of the jobs, if it is not TMP_DIR
STATE_DIR=${STATE_DIR:-}
WEBHOOK_FILE=${WEBHOOK_FILE:-/var/lib/github-runner-watchdog/disk-webhook}
DOCKER_STEPS=${DOCKER_STEPS:-1}
SERVICE=github-runner-cleanup.service
CONF=${GITHUB_RUNNER_DISK_CONF:-/etc/github-runner-disk.conf}
if [ -r "$CONF" ]; then
  # shellcheck source=/dev/null
  source "$CONF"
fi

DRY_RUN=0 MODE=clean FORCE_EMERGENCY=0 FIX_DIR=
# A dry run prints only. Under systemd, stdout goes to the journal, so a real
# run prints only outside systemd.
log() {
  if [ "$DRY_RUN" = 0 ]; then logger -t github-runner-cleanup "$*" 2>/dev/null || true; fi
  if [ "$DRY_RUN" = 1 ] || [ -z "${INVOCATION_ID:-}" ]; then echo "$*"; fi
}
die() { log "ERROR: $*"; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --emergency) FORCE_EMERGENCY=1 ;;
    --check) MODE=check ;;
    # The sudoers rule allows "--fix-owner *". No argument may follow the folder.
    --fix-owner)
      [ $# -eq 2 ] || { echo '--fix-owner takes one runner folder as the last argument' >&2; exit 2; }
      MODE=fix-owner; FIX_DIR=$2; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

if [ -z "$RUNNER_USER" ]; then
  [ "$(id -u)" -ne 0 ] || die "RUNNER_USER is not set (in $CONF or the environment)"
  RUNNER_USER=$(id -un)
fi
id -u "$RUNNER_USER" >/dev/null 2>&1 || die "RUNNER_USER '$RUNNER_USER' does not exist"
RUNNER_GROUP=$(id -gn "$RUNNER_USER")
if [ -z "$RUNNER_HOME" ]; then RUNNER_HOME=$(getent passwd "$RUNNER_USER" | cut -d: -f6); fi
if [ -z "$RUNNER_DIRS" ]; then RUNNER_DIRS="$RUNNER_HOME/actions-runner-*"; fi
if [ -z "$STATE_DIR" ]; then
  if [ "$(id -u)" -eq 0 ]; then STATE_DIR=/var/lib/github-runner-cleanup; else STATE_DIR=$RUNNER_HOME/.local/state/github-runner-cleanup; fi
fi

safe_path() {
  [[ "$1" =~ ^/[a-zA-Z0-9_./-]*[a-zA-Z0-9_-]$ ]] && [[ "/$1/" != */../* && "/$1/" != */./* && "$1" != *//* ]]
}
for v in RUNNER_HOME TMP_DIR STATE_DIR; do
  safe_path "${!v}" || die "$v must be an absolute path without spaces, . or .., or a trailing /"
done
[ -z "$JOB_TMP_DIR" ] || safe_path "$JOB_TMP_DIR" || die 'JOB_TMP_DIR must be empty or an absolute path without spaces, . or .., or a trailing /'
[[ -z "$JOB_TMP_DIR" || "$RUNNER_HOME/" != "$JOB_TMP_DIR"/* ]] || die "RUNNER_HOME $RUNNER_HOME is in JOB_TMP_DIR"
[ -d "$RUNNER_HOME" ] || die "RUNNER_HOME $RUNNER_HOME is not a folder"

# "auto": <percent> of the size of the filesystem of <path>, within <min>..<max> GB.
auto_gb() {
  local value=$1 percent=$2 min=$3 max=$4 path=$5 size
  if [ "$value" != auto ]; then echo "$value"; return; fi
  size=$(df -P -k "$path" | awk 'NR == 2 {print int($2 / 1048576)}')
  value=$((size * percent / 100))
  if [ "$value" -lt "$min" ]; then value=$min; fi
  if [ "$value" -gt "$max" ]; then value=$max; fi
  echo "$value"
}
docker_fs=$RUNNER_HOME
if [ -d "$DOCKER_ROOT" ]; then docker_fs=$DOCKER_ROOT; fi
DISK_LOW_FREE_GB=$(auto_gb "$DISK_LOW_FREE_GB" 15 5 20 "$RUNNER_HOME")
BUILD_CACHE_KEEP_GB=$(auto_gb "$BUILD_CACHE_KEEP_GB" 10 2 20 "$docker_fs")

for v in DIAG_MAX_AGE_DAYS TEMP_MAX_AGE_DAYS TMP_MAX_AGE_DAYS IMAGE_MAX_AGE_DAYS \
  BUILD_CACHE_MAX_AGE_DAYS RECOVER_MARGIN_GB DISK_LOW_FREE_GB \
  BUILD_CACHE_KEEP_GB EMERGENCY_COOLDOWN_MIN; do
  [[ "${!v}" =~ ^[0-9]+$ ]] || die "$v must be a whole number or auto"
done

# The runner folders. A folder counts only if it holds config.sh, the file
# that every runner release has.
RUNNERS=()
shopt -s nullglob
# shellcheck disable=SC2206  # Word splitting and globbing are intended here.
candidates=($RUNNER_DIRS)
shopt -u nullglob
for dir in "${candidates[@]}"; do
  if ! safe_path "$dir" || [ "$dir" = "$RUNNER_HOME" ] || [ "$dir" = "$TMP_DIR" ] || \
     [ ! -d "$dir" ] || [ -L "$dir" ] || [ ! -e "$dir/config.sh" ]; then
    continue
  fi
  RUNNERS+=("$dir")
done

# Root steps run directly as root, or through passwordless sudo.
HAVE_ROOT=0
if [ "$(id -u)" -eq 0 ] || sudo -n true 2>/dev/null; then HAVE_ROOT=1; fi
as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi; }
# Deletes run as root when possible. As the plain user, a file of another
# owner stays, and the run goes on.
as_deleter() { if [ "$HAVE_ROOT" = 1 ]; then as_root "$@"; else "$@"; fi; }
# The runner user owns the runner versions, _work/_update, and ~/.cache. As
# that user, an rm that a swapped symlink leads out of the tree can delete
# only what a job can delete itself.
as_runner() { if [ "$(id -u)" -eq 0 ]; then runuser -u "$RUNNER_USER" -- "$@"; else "$@"; fi; }
NO_ROOT_LOGGED=0
no_root() {
  if [ "$NO_ROOT_LOGGED" = 0 ]; then
    log "runs as $(id -un) without root or passwordless sudo: skipped $1 and the files of other owners"
    NO_ROOT_LOGGED=1
  fi
}

FREED_KB=0
CUR_RUNNER=

human() { numfmt --to=iec --suffix=B "$(($1 * 1024))"; }

# Prints "<free KB> <mount point>" for the filesystem with the least free space.
# If df reports no filesystem, it prints nothing: a failed df is not a full disk.
lowest_free() {
  local -a paths=("$RUNNER_HOME")
  if [ -d "$DOCKER_ROOT" ]; then paths+=("$DOCKER_ROOT"); fi
  df -P -k "${paths[@]}" 2>/dev/null \
    | awk 'NR > 1 && $4 ~ /^[0-9]+$/ && (m == "" || $4 < m) {m = $4; p = $6} END {if (m != "") print m, p}'
}

# A runner runs a job while a Runner.Worker process runs from its bin folder.
# After a self-update, bin is a symlink to bin.<version>.
busy() {
  local d
  for d in "$1" "$(readlink -f -- "$1")"; do
    if pgrep -f "${d//./\\.}/bin[^/]*/Runner\\.Worker" >/dev/null; then return 0; fi
  done
  return 1
}

# Guard for every delete. A path must be strictly under one of the expected
# roots: the runner folder in work (CUR_RUNNER) or a folder in it, TMP_DIR,
# JOB_TMP_DIR, or ~/.cache. Directly in a runner folder only old runner versions qualify, and
# directly in _work only _update.
guard() {
  local root=$1 path=$2 rel name expect
  if [ -n "$CUR_RUNNER" ] && { [ "$root" = "$CUR_RUNNER" ] || [[ "$root" == "$CUR_RUNNER"/* ]]; }; then
    expect="$(readlink -f -- "$CUR_RUNNER")${root#"$CUR_RUNNER"}"
  elif [ "$root" = "$TMP_DIR" ]; then
    expect=$(readlink -f -- "$TMP_DIR")
  elif [ -n "$JOB_TMP_DIR" ] && [ "$root" = "$JOB_TMP_DIR" ]; then
    expect=$JOB_TMP_DIR
  elif [ "$root" = "$RUNNER_HOME/.cache" ]; then
    expect="$(readlink -f -- "$RUNNER_HOME")/.cache"
  else
    log "REFUSED: unexpected root '$root'"; return 1
  fi
  if ! safe_path "$root" || ! safe_path "$path"; then
    log "REFUSED: '$path' is not a plain absolute path"; return 1
  fi
  rel=${path#"$root"/}
  if [ "$rel" = "$path" ] || [ -z "$rel" ]; then
    log "REFUSED: '$path' is not under $root"; return 1
  fi
  # A symlink in the root could lead the delete out of the expected tree.
  if [ "$(readlink -f -- "$root")" != "$expect" ]; then
    log "REFUSED: $root holds a symlink"; return 1
  fi
  name=${path##*/}
  case "$name" in
    .runner|.credentials*|.env|.path|.service|svc.sh|config.sh|run.sh|env.sh|bin|externals|_work)
      log "REFUSED: protected file $path"; return 1 ;;
  esac
  if [ "$root" = "$CUR_RUNNER" ] && ! [[ "$rel" =~ ^(bin|externals)\.[0-9]+(\.[0-9]+)*$ ]]; then
    log "REFUSED: $path is not an old runner version"; return 1
  fi
  if [ "$root" = "$CUR_RUNNER/_work" ] && [ "$rel" != _update ]; then
    log "REFUSED: $path is not _work/_update"; return 1
  fi
}

# Every delete goes through here, in the dry run too. Only the last step differs.
note() {
  FREED_KB=$((FREED_KB + $1))
  if [ "$DRY_RUN" = 1 ]; then log "would $2 ($(human "$1"))"; else log "$2 ($(human "$1"))"; fi
}

remove_path() {
  local root=$1 path=$2 kb
  [ -e "$path" ] || return 0
  guard "$root" "$path" || return 0
  kb=$(du -sxk -- "$path" 2>/dev/null | awk '{print $1}') || true
  note "${kb:-0}" "remove $path"
  if [ "$DRY_RUN" = 0 ]; then
    as_runner rm -rf --one-file-system -- "$path" 2>/dev/null || log "could not remove all of $path"
  fi
}

# prune_files <root> <find tests...>: removes the files and links under <root>
# that match the tests, then the empty folders that match them.
prune_files() {
  local root=$1 size path kb=0 count=0
  shift
  if [ ! -d "$root" ] || [ -L "$root" ]; then return 0; fi
  guard "$root" "$root/x" || return 0
  while IFS=$'\t' read -r -d '' size path; do
    count=$((count + 1))
    kb=$((kb + size))
  done < <(find "$root" -xdev -mindepth 1 "$@" \( -type f -o -type l \) -printf '%k\t%p\0' 2>/dev/null)
  [ "$count" -gt 0 ] || return 0
  note "$kb" "remove $count files under $root"
  if [ "$DRY_RUN" = 0 ]; then
    # find -delete removes each entry relative to the folder that it opened. A
    # job that swaps a folder for a symlink cannot lead it out of <root>; an rm
    # of a listed path can.
    as_deleter find "$root" -xdev -mindepth 1 "$@" \( -type f -o -type l \) -delete 2>/dev/null \
      || log "could not remove some files under $root"
    as_deleter find "$root" -xdev -mindepth 1 -depth "$@" -type d -empty -delete 2>/dev/null || true
  fi
}

# Container jobs run as root and leave root-owned files in _work. The next
# checkout then fails with EACCES.
fix_owner() {
  local work=$1/_work count
  if [ ! -d "$work" ] || [ -L "$work" ]; then return 0; fi
  if [ "$HAVE_ROOT" = 0 ]; then no_root 'the ownership fix'; return 0; fi
  count=$(as_root find "$work" -xdev ! -user "$RUNNER_USER" -printf '.' 2>/dev/null | wc -c) || true
  [ "${count:-0}" -gt 0 ] || return 0
  if [ "$DRY_RUN" = 1 ]; then
    log "would give $count files under $work back to $RUNNER_USER"
  else
    # -execdir runs chown in the folder of the file, on ./<name>. With -exec, a
    # job that swaps a folder in the path for a symlink makes root chown a file
    # outside _work.
    if as_root find "$work" -xdev ! -user "$RUNNER_USER" -execdir chown -h "$RUNNER_USER:$RUNNER_GROUP" {} + 2>/dev/null; then
      log "gave $count files under $work back to $RUNNER_USER"
    else
      log "could not give all of $count files under $work back to $RUNNER_USER"
    fi
  fi
}

recently_changed() { [ -n "$(find "$1" -mmin -60 -print -quit 2>/dev/null)" ]; }

prune_update() {
  local update=$1/_work/_update
  [ -d "$update" ] || return 0
  if recently_changed "$update"; then
    log "$update changed in the last hour (a self-update can run); kept"
    return 0
  fi
  remove_path "$1/_work" "$update"
}

# The symlinks bin and externals point to the current version. Keep that one.
prune_versions() {
  local dir=$1 kind link target cand name
  for kind in bin externals; do
    link=$dir/$kind
    [ -L "$link" ] || continue
    target=$(readlink -- "$link")
    target=${target%/}
    target=${target##*/}
    if ! [[ "$target" =~ ^$kind\.[0-9]+(\.[0-9]+)*$ ]] || [ ! -d "$dir/$target" ] || \
       [ "$(readlink -f -- "$link")" != "$(readlink -f -- "$dir/$target")" ]; then
      log "$link points to an unexpected target; kept all $kind.* folders"
      continue
    fi
    if [ -n "$(find "$link" -maxdepth 0 -mmin -60)" ]; then
      log "$link changed in the last hour (a self-update can run); kept all $kind.* folders"
      continue
    fi
    for cand in "$dir/$kind".*; do
      name=${cand##*/}
      if [ -d "$cand" ] && [ ! -L "$cand" ] && [[ "$name" =~ ^$kind\.[0-9]+(\.[0-9]+)*$ ]] && \
         [ "$name" != "$target" ]; then
        remove_path "$dir" "$cand"
      fi
    done
  done
}

# Calls <function> <runner dir> for each runner that runs no job.
each_idle_runner() {
  local dir
  for dir in "${RUNNERS[@]}"; do
    if busy "$dir"; then
      log "$dir runs a job; skipped"
      continue
    fi
    CUR_RUNNER=$dir
    "$1" "$dir"
    CUR_RUNNER=
  done
}

docker_ready() {
  [ "$DOCKER_STEPS" = 1 ] && command -v docker >/dev/null && docker info >/dev/null 2>&1
}

docker_step() {
  local out
  if [ "$DRY_RUN" = 1 ]; then
    log "would run: docker $*"
    return 0
  fi
  if out=$(docker "$@" 2>&1); then
    log "docker $*: ${out##*$'\n'}"
  else
    log "docker $* failed: ${out##*$'\n'}"
  fi
}

docker_pass() {
  local level=$1 line
  if ! docker_ready; then
    log 'Docker is not available; skipped the Docker steps'
    return 0
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "Docker reclaimable space now (an upper bound of what the steps free):"
    docker system df --format '{{.Type}}: {{.Reclaimable}} of {{.Size}}' | while read -r line; do log "  $line"; done || true
  fi
  if [ "$level" = normal ]; then
    docker_step container prune -f --filter "until=$((IMAGE_MAX_AGE_DAYS * 24))h"
    docker_step image prune -af --filter "until=$((IMAGE_MAX_AGE_DAYS * 24))h"
    docker_step builder prune -f --filter "until=$((BUILD_CACHE_MAX_AGE_DAYS * 24))h"
    docker_step builder prune -f --keep-storage "${BUILD_CACHE_KEEP_GB}GB"
  else
    # until=1h keeps the containers that a job created a moment ago.
    docker_step container prune -f --filter until=1h
    docker_step image prune -af
    docker_step builder prune -af
    docker_step volume prune -f
  fi
}

go_cache() {
  local gocache=$RUNNER_HOME/.cache/go-build go_bin cand dir kb
  local -a found=() globs=()
  [ -d "$gocache" ] || return 0
  for dir in "${RUNNERS[@]}" ${TOOL_CACHE_DIR:+"$TOOL_CACHE_DIR"}; do
    case "$dir" in "$TOOL_CACHE_DIR") globs+=("$dir"/go/*/*/bin/go) ;; *) globs+=("$dir"/_work/_tool/go/*/*/bin/go) ;; esac
  done
  for cand in "${globs[@]}"; do
    if [ -x "$cand" ]; then found+=("$cand"); fi
  done
  if [ "${#found[@]}" -eq 0 ]; then
    remove_path "$RUNNER_HOME/.cache" "$gocache"
    return 0
  fi
  go_bin=$(printf '%s\n' "${found[@]}" | sort -V | tail -n 1)
  kb=$(du -sxk -- "$gocache" 2>/dev/null | awk '{print $1}') || true
  note "${kb:-0}" "clear the Go build cache $gocache with $go_bin clean -cache"
  [ "$DRY_RUN" = 0 ] || return 0
  if [ "$(id -u)" -eq 0 ]; then
    runuser -u "$RUNNER_USER" -- env HOME="$RUNNER_HOME" "$go_bin" clean -cache || log 'go clean -cache failed'
  elif [ "$(id -un)" = "$RUNNER_USER" ]; then
    env HOME="$RUNNER_HOME" "$go_bin" clean -cache || log 'go clean -cache failed'
  else
    log "runs as $(id -un), not as $RUNNER_USER: skipped go clean -cache"
  fi
}

normal_runner() {
  # First: prune_update removes _work/_update as the runner user.
  fix_owner "$1"
  prune_update "$1"
  prune_versions "$1"
  prune_files "$1/_diag" -mmin +$((DIAG_MAX_AGE_DAYS * 1440))
  prune_files "$1/_work/_temp" -mmin +$((TEMP_MAX_AGE_DAYS * 1440))
}

emergency_runner() {
  prune_files "$1/_diag" -mmin +1440
  prune_files "$1/_work/_temp" -mmin +60
}

# prune_tmp <minutes>: the old files of the runner user in the temporary folders.
prune_tmp() {
  local dir
  for dir in "$TMP_DIR" ${JOB_TMP_DIR:+"$JOB_TMP_DIR"}; do
    prune_files "$dir" ! -path "$dir/systemd-private-*" -user "$RUNNER_USER" -mmin +"$1"
  done
}

normal_pass() {
  log "-- normal pass: ${#RUNNERS[@]} runner folders from RUNNER_DIRS=$RUNNER_DIRS"
  each_idle_runner normal_runner
  prune_tmp $((TMP_MAX_AGE_DAYS * 1440))
  docker_pass normal
}

emergency_pass() {
  log '-- emergency pass'
  if [ "$DRY_RUN" = 0 ]; then touch "$STATE_DIR/last-emergency"; fi
  each_idle_runner emergency_runner
  prune_tmp 1440
  go_cache
  docker_pass emergency
}

notify() {
  local url body
  [ -r "$WEBHOOK_FILE" ] && [ -s "$WEBHOOK_FILE" ] || return 0
  url=$(tr -d '[:space:]' <"$WEBHOOK_FILE")
  body=$(jq -cn --arg m "$1" '{text: $m, content: $m}') || { log 'webhook post failed (jq)'; return 0; }
  if [ "$DRY_RUN" = 1 ]; then
    log "would post to the webhook: $1"
    return 0
  fi
  # The URL goes through stdin, so it does not show in the process list.
  curl -fsS -o /dev/null --max-time 15 -H 'Content-Type: application/json' -d "$body" -K - \
    <<<"url = \"$url\"" || log 'webhook post failed'
}

check() {
  local free_kb='' where='' free_gb flag=$STATE_DIR/disk-low host
  read -r free_kb where < <(lowest_free) || true
  if [ -z "$free_kb" ]; then log 'df failed: no disk check'; return 1; fi
  free_gb=$((free_kb / 1048576))
  host=$(hostname)
  if [ "$free_gb" -lt "$DISK_LOW_FREE_GB" ]; then
    log "WARNING: disk space low on $host: $free_gb GB free on $where, under DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB"
    if [ ! -e "$flag" ]; then
      notify "Runner box $host: disk space low, $free_gb GB free on $where (threshold $DISK_LOW_FREE_GB GB). The emergency cleanup starts."
      if [ "$DRY_RUN" = 0 ]; then touch "$flag"; fi
    fi
    if [ -n "$(find "$STATE_DIR/last-emergency" -mmin -"$EMERGENCY_COOLDOWN_MIN" 2>/dev/null)" ]; then
      log "an emergency cleanup ran in the last $EMERGENCY_COOLDOWN_MIN minutes; not started again"
    elif [ "$(id -u)" -ne 0 ]; then
      log "runs as $(id -un), not as root: did not start $SERVICE"
    elif [[ "$(systemctl show -p ActiveState --value "$SERVICE")" =~ ^(active|activating)$ ]]; then
      log "$SERVICE runs already"
    elif [ "$DRY_RUN" = 1 ]; then
      log "would start $SERVICE"
    else
      log "starting $SERVICE"
      systemctl start --no-block "$SERVICE"
    fi
  elif [ -e "$flag" ] && [ "$free_gb" -ge $((DISK_LOW_FREE_GB + RECOVER_MARGIN_GB)) ]; then
    log "disk space fine again on $host: $free_gb GB free on $where"
    notify "Runner box $host: disk space fine again, $free_gb GB free on $where."
    if [ "$DRY_RUN" = 0 ]; then rm -f "$flag"; fi
  fi
}

if [ "$DRY_RUN" = 0 ]; then mkdir -p "$STATE_DIR"; fi

case "$MODE" in
  check)
    check || exit 1
    exit 0
    ;;
  fix-owner)
    # The hook can give the resolved path. Map it to the listed runner folder.
    target=
    if [ -n "$FIX_DIR" ] && [ -d "$FIX_DIR" ]; then
      for dir in "${RUNNERS[@]}"; do
        if [ "$(readlink -f -- "$dir")" = "$(readlink -f -- "$FIX_DIR")" ]; then target=$dir; fi
      done
    fi
    [ -n "$target" ] || die "--fix-owner takes a runner folder from RUNNER_DIRS=$RUNNER_DIRS"
    fix_owner "$target"
    exit 0
    ;;
esac

if [ "$DRY_RUN" = 0 ]; then
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || { log 'another cleanup runs; exit'; exit 0; }
fi

before_kb='' where=''
read -r before_kb where < <(lowest_free) || true
[ -n "$before_kb" ] || die "df reports no free space for $RUNNER_HOME or $DOCKER_ROOT"
level=normal
if [ "$FORCE_EMERGENCY" = 1 ] || [ $((before_kb / 1048576)) -lt "$DISK_LOW_FREE_GB" ]; then level=emergency; fi
[ "$DRY_RUN" = 0 ] || log 'DRY RUN: nothing changes'
log "start: $(human "$before_kb") free on $where; level $level; DISK_LOW_FREE_GB=$DISK_LOW_FREE_GB BUILD_CACHE_KEEP_GB=$BUILD_CACHE_KEEP_GB"
if [ "$HAVE_ROOT" = 0 ]; then no_root 'the ownership fix'; fi

normal_pass
if [ "$level" = normal ] && [ "$DRY_RUN" = 0 ]; then
  read -r now_kb where < <(lowest_free) || true
  if [ -n "$now_kb" ] && [ $((now_kb / 1048576)) -lt "$DISK_LOW_FREE_GB" ]; then level=emergency; fi
fi
if [ "$level" = emergency ]; then emergency_pass; fi

read -r after_kb where < <(lowest_free) || true
after_kb=${after_kb:-0}
if [ "$DRY_RUN" = 1 ]; then
  log "done: would free $(human "$FREED_KB") outside Docker; $(human "$after_kb") free on $where"
else
  log "done: $(human "$before_kb") free before, $(human "$after_kb") free after on $where; removed $(human "$FREED_KB") outside Docker"
fi
