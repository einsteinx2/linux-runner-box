#!/bin/bash
# provision-host.sh  (run on your own machine, macOS or Linux)
#
# Sets up a new Debian 13 machine as a runner host over SSH, from one settings
# file (copy hosts/example.conf to hosts/<name>.conf).
#
# Usage: provision-host.sh hosts/<name>.conf [all|check|copy|storage|runners]
#   all      copy, storage (only if STORAGE_NAME is set), runners, check
#   check    show the state of the host, change nothing
#   copy     copy this repository and the settings to ~/linux-runner-box on the host
#   runners  copy, then run setup-runner-linux.sh on the host. It asks for the tokens.
#   storage  copy, then connect a volume of a NAS (see nas-storage/README.md)
#
# Each step is safe to run again.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
usage() { sed -n '/^# Usage/,/^#$/s/^# \{0,1\}//p' "$0" >&2; exit 2; }
[ $# -ge 1 ] && [ $# -le 2 ] || usage
CONF=$1
STEP=${2:-all}
case "$STEP" in all|check|copy|storage|runners) ;; *) usage ;; esac
[ -r "$CONF" ] || { echo "Cannot read $CONF" >&2; exit 1; }
STORAGE_NAME='' SSH_HOST=''
# shellcheck source=/dev/null
source "$CONF"
[[ "$SSH_HOST" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]] || { echo "Set SSH_HOST=user@address in $CONF" >&2; exit 1; }

REMOTE_DIR=linux-runner-box
# With a terminal, sudo and the scripts can ask for a password or a token.
tty_flag=-T
if [ -t 0 ]; then tty_flag=-t; fi
# shellcheck disable=SC2029  # REMOTE_DIR must expand here.
remote() { ssh "$tty_flag" "$SSH_HOST" "$1"; }

copy() {
  echo "== Copy to $SSH_HOST:$REMOTE_DIR =="
  local nas=''
  if [ -n "$STORAGE_NAME" ]; then nas='nas-storage'; fi
  # The two options stop the tar of macOS from adding ._ files and attributes.
  (cd "$HERE" && COPYFILE_DISABLE=1 tar --no-xattrs -cf - ./*.sh ./*.service ./*.timer README.md LICENSE hosts/example.conf ${nas:+"$nas"}) \
    | ssh -T "$SSH_HOST" "mkdir -p $REMOTE_DIR && tar xf - -C $REMOTE_DIR"
  ssh -T "$SSH_HOST" "cat >$REMOTE_DIR/runner.conf" <"$CONF"
}
storage() {
  [ -n "$STORAGE_NAME" ] || { echo "STORAGE_NAME is not set in $CONF" >&2; exit 1; }
  echo '== Storage volume =='
  remote "$REMOTE_DIR/nas-storage/setup-storage-volume.sh"
}
runners() {
  echo '== Runners =='
  remote "$REMOTE_DIR/setup-runner-linux.sh"
}
check() {
  # shellcheck disable=SC2016  # The host expands these.
  ssh -T "$SSH_HOST" 'bash -s' <<'EOF'
. /etc/os-release; echo "$PRETTY_NAME, kernel $(uname -r), $(nproc) CPUs, $(free -g | awk '/^Mem:/ {print $2}') GB memory"
echo; ip -br -4 addr
echo; df -h -x tmpfs -x devtmpfs -x overlay -x efivarfs
echo; systemctl --no-pager --no-legend --plain list-units 'actions.runner.*' runner-storage-connect.service docker.service 'github-runner-*.timer'
echo; echo "Failed units:"; systemctl --no-pager --no-legend --plain --failed
if sudo -n true 2>/dev/null; then echo "sudo: no password needed"; else echo "sudo: needs a password"; fi
EOF
}

case "$STEP" in
  all) copy; if [ -n "$STORAGE_NAME" ]; then storage; fi; runners; check ;;
  storage|runners) copy; "$STEP" ;;
  *) "$STEP" ;;
esac
