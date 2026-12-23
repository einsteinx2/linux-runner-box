#!/bin/bash
# storage-target.sh  (run as root on the NAS)
#
# Creates a ZFS volume for one runner host and exports it over NVMe/TCP. Only
# the storage address of that runner host can reach it.
#
# Usage: storage-target.sh <host.conf>            print each step, change nothing
#        storage-target.sh <host.conf> --apply    do it
#        storage-target.sh <host.conf> --status   show the export and its connections
#        storage-target.sh <host.conf> --remove   stop the export; the volume and its data stay
#
# --apply is safe to run again. It changes only these things on the NAS:
#   - the ZFS volume STORAGE_ZVOL. It never destroys or shrinks a volume, and it
#     refuses a volume that it did not create for this runner host.
#   - /etc/runner-storage/<name>.conf
#   - /usr/local/sbin/runner-storage-target, a copy of this script
#   - /etc/systemd/system/runner-storage-target@.service, enabled for <name>
#   - the nftables table "inet runner_storage_<name>". It filters only the
#     network card STORAGE_TARGET_IFACE and the exported port. Your other rules
#     stay as they are.
#   - /etc/systemd/system/nftables.service.d/runner-storage.conf, which loads the
#     tables of all exports again each time nftables.service deletes them
#
# The volume gets sync=disabled: after a power failure it can lose the last few
# seconds of writes. Use it only for data that can be rebuilt.
#
# The systemd unit calls this script with --start, --stop, and --firewall.
set -euo pipefail

NVMET=/sys/kernel/config/nvmet
PORT=4420
SELF=/usr/local/sbin/runner-storage-target
UNIT_FILE=/etc/systemd/system/runner-storage-target@.service

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '/^# Usage/,/^#$/s/^# \{0,1\}//p' "$0"; exit 2; }

[ $# -ge 1 ] || usage
CONF=$1
MODE=${2:---dry-run}
case "$MODE" in --dry-run|--apply|--status|--remove|--start|--stop|--firewall) ;; *) usage ;; esac
[ "$(id -u)" -eq 0 ] || die 'run this script as root'
[ -r "$CONF" ] || die "cannot read $CONF"
# shellcheck source=/dev/null
source "$CONF"

for v in STORAGE_NAME STORAGE_ZVOL STORAGE_SIZE STORAGE_TARGET_ADDR STORAGE_CLIENT_ADDR STORAGE_TARGET_IFACE; do
  [ -n "${!v:-}" ] || die "$v is not set in $CONF"
done
STORAGE_VOLBLOCKSIZE=${STORAGE_VOLBLOCKSIZE:-16K}
STORAGE_USE_SPECIAL=${STORAGE_USE_SPECIAL:-no}
ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
[[ "$STORAGE_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || die 'STORAGE_NAME: use lowercase letters, digits, and "-"'
[[ "$STORAGE_ZVOL" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]*(/[a-zA-Z0-9][a-zA-Z0-9_.:-]*)+$ ]] || die 'STORAGE_ZVOL must be <pool>/<name>'
[[ "$STORAGE_SIZE" =~ ^[1-9][0-9]*[GT]$ ]] || die 'STORAGE_SIZE must be a number and G or T, for example 300G'
[[ "$STORAGE_VOLBLOCKSIZE" =~ ^(4|8|16|32|64|128)K$ ]] || die 'STORAGE_VOLBLOCKSIZE must be 4K to 128K'
[[ "$STORAGE_USE_SPECIAL" =~ ^(yes|no)$ ]] || die 'STORAGE_USE_SPECIAL must be yes or no'
[[ "$STORAGE_TARGET_ADDR" =~ $ipv4 ]] || die 'STORAGE_TARGET_ADDR must be an IPv4 address'
[[ "$STORAGE_CLIENT_ADDR" =~ $ipv4 ]] || die 'STORAGE_CLIENT_ADDR must be an IPv4 address'
[[ "$STORAGE_TARGET_IFACE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || die 'STORAGE_TARGET_IFACE is not a network card name'

# setup-storage-volume.sh makes the same names and the same UUID.
NQN="nqn.2014-08.org.nvmexpress:runner-storage:$STORAGE_NAME"
HOST_NQN="$NQN:host"
VOLUME_UUID=$(printf '%s' "$NQN" | sha256sum | sed -E 's/^(.{8})(.{4}).(.{3}).(.{3})(.{12}).*/\1-\2-5\3-8\4-\5/')
SERIAL=${VOLUME_UUID//-/}
SERIAL=${SERIAL:0:20}
TABLE="runner_storage_${STORAGE_NAME//-/_}"
UNIT="runner-storage-target@$STORAGE_NAME.service"
NFTABLES_DROP_IN=/etc/systemd/system/nftables.service.d/runner-storage.conf
ZVOL_DEV="/dev/zvol/$STORAGE_ZVOL"
OWNER_PROPERTY=runner-storage:host   # marks the volume with the runner host that it belongs to
SUBSYS="$NVMET/subsystems/$NQN"

firewall_rules() {
  # The empty "table" line makes the delete work when the table does not exist.
  cat <<EOF
table inet $TABLE
delete table inet $TABLE
table inet $TABLE {
  chain input {
    type filter hook input priority filter - 10; policy accept;
    # Linux answers on each card for all of its addresses.
    iifname != "$STORAGE_TARGET_IFACE" ip daddr $STORAGE_TARGET_ADDR tcp dport $PORT counter drop
    iifname != "$STORAGE_TARGET_IFACE" accept
    ip saddr $STORAGE_CLIENT_ADDR ip daddr $STORAGE_TARGET_ADDR tcp dport $PORT accept
    ip saddr $STORAGE_CLIENT_ADDR ip daddr $STORAGE_TARGET_ADDR icmp type echo-request accept
    counter drop
  }
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    iifname "$STORAGE_TARGET_IFACE" counter drop
    oifname "$STORAGE_TARGET_IFACE" counter drop
  }
}
EOF
}

unit_file() {
  cat <<EOF
[Unit]
Description=Export the storage volume of runner host %i over NVMe/TCP
After=zfs-volumes.target zfs-mount.service nftables.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SELF /etc/runner-storage/%i.conf --start
ExecReload=$SELF /etc/runner-storage/%i.conf --firewall
ExecStop=$SELF /etc/runner-storage/%i.conf --stop
TimeoutStartSec=5min
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
}

# A start, a reload, and a stop of nftables.service delete the rules of the
# exports, which keep running. "-": a failure here must not stop nftables.
# --firewall stops an export that does not get its rules.
nftables_drop_in() {
  local load="-/bin/sh -c 'for c in /etc/runner-storage/*.conf; do [ ! -e \"\$\$c\" ] || $SELF \"\$\$c\" --firewall; done'"
  cat <<EOF
[Service]
ExecStartPost=$load
ExecReload=$load
ExecStopPost=$load
EOF
}

has_address() { grep -qF " $STORAGE_TARGET_ADDR/" <<<"$(ip -4 -o addr show dev "$STORAGE_TARGET_IFACE" 2>/dev/null)"; }

# Two hosts that mount one volume destroy its data.
check_owner() {
  local owner
  owner=$(zfs get -H -s local -o value "$OWNER_PROPERTY" "$STORAGE_ZVOL")
  [ "$owner" = "$STORAGE_NAME" ] || die "$STORAGE_ZVOL exists and belongs to ${owner:-something else}, not to the runner host $STORAGE_NAME. Choose another STORAGE_ZVOL. Only if nothing else uses this volume: zfs set $OWNER_PROPERTY=$STORAGE_NAME $STORAGE_ZVOL"
}

# The export must not start on another card or without its firewall rules.
start() {
  local i port='' p ns="$SUBSYS/namespaces/1"
  firewall_rules | nft -f -
  for ((i = 0; i < 60; i++)); do
    if [ -b "$ZVOL_DEV" ] && has_address; then break; fi
    sleep 1
  done
  [ -b "$ZVOL_DEV" ] || die "$ZVOL_DEV does not exist"
  check_owner
  has_address || die "$STORAGE_TARGET_IFACE does not have the address $STORAGE_TARGET_ADDR"
  modprobe nvmet
  modprobe nvmet-tcp
  mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config

  mkdir -p "$NVMET/hosts/$HOST_NQN" "$SUBSYS"
  echo 0 >"$SUBSYS/attr_allow_any_host"
  echo "$SERIAL" >"$SUBSYS/attr_serial"
  echo runner-storage >"$SUBSYS/attr_model"
  [ -e "$SUBSYS/allowed_hosts/$HOST_NQN" ] || ln -s "$NVMET/hosts/$HOST_NQN" "$SUBSYS/allowed_hosts/$HOST_NQN"
  mkdir -p "$ns"
  if [ "$(cat "$ns/enable")" = 0 ]; then
    echo "$ZVOL_DEV" >"$ns/device_path"
    echo "$VOLUME_UUID" >"$ns/device_uuid"
    echo 1 >"$ns/enable"
  fi

  # Each runner host has its own storage address on the NAS, so its own port.
  for p in "$NVMET"/ports/*/; do
    if [ -d "$p" ] && [ "$(cat "${p}addr_traddr")" = "$STORAGE_TARGET_ADDR" ] && [ "$(cat "${p}addr_trsvcid")" = "$PORT" ]; then
      port=${p%/}
    fi
  done
  if [ -z "$port" ]; then
    i=1
    while [ -e "$NVMET/ports/$i" ]; do i=$((i + 1)); done
    port="$NVMET/ports/$i"
    mkdir "$port"
    echo tcp >"$port/addr_trtype"
    echo ipv4 >"$port/addr_adrfam"
    echo "$STORAGE_TARGET_ADDR" >"$port/addr_traddr"
    echo "$PORT" >"$port/addr_trsvcid"
  fi
  [ -e "$port/subsystems/$NQN" ] || ln -s "$SUBSYS" "$port/subsystems/$NQN"
  echo "exported $ZVOL_DEV as $NQN on $STORAGE_TARGET_ADDR:$PORT"
}

# The firewall rules stay loaded, so a stopped export never opens the card.
stop() {
  local p
  [ -d "$SUBSYS" ] || { echo 'not exported'; return 0; }
  for p in "$NVMET"/ports/*/; do
    [ -e "${p}subsystems/$NQN" ] || continue
    rm "${p}subsystems/$NQN"
    if [ -z "$(ls -A "${p}subsystems")" ]; then rmdir "$p"; fi
  done
  if [ -d "$SUBSYS/namespaces/1" ]; then
    echo 0 >"$SUBSYS/namespaces/1/enable"
    rmdir "$SUBSYS/namespaces/1"
  fi
  rm -f "$SUBSYS/allowed_hosts/$HOST_NQN"
  rmdir "$SUBSYS" "$NVMET/hosts/$HOST_NQN"
  echo "stopped the export of $ZVOL_DEV"
}

run() {
  printf '+'; printf ' %q' "$@"; echo
  if [ "$MODE" = --apply ]; then "$@"; fi
}
write_file() { # <path> <mode>, the text on stdin
  local text
  text=$(cat)
  echo "+ write $1:"
  printf '%s\n' "$text" | sed 's/^/    /'
  if [ "$MODE" = --apply ]; then
    install -d -m 755 "$(dirname "$1")"
    printf '%s\n' "$text" >"$1.new"
    chmod "$2" "$1.new"
    mv "$1.new" "$1"
  fi
}
# A problem stops --apply. The dry run lists all the problems and goes on.
problem() { if [ "$MODE" = --apply ]; then die "$*"; else echo "PROBLEM: $*"; fi; }

to_bytes() { numfmt --from=iec "$1"; }

plan() {
  local cmd size type block pool devices options saved="/etc/runner-storage/$STORAGE_NAME.conf"
  [ "$MODE" = --apply ] || echo 'DRY RUN: nothing changes. Run it again with --apply.'
  for cmd in zfs nft modprobe ip; do
    command -v "$cmd" >/dev/null || problem "$cmd is not installed"
  done
  modinfo nvmet-tcp >/dev/null 2>&1 || problem "the kernel $(uname -r) has no module nvmet-tcp"
  has_address || problem "$STORAGE_TARGET_IFACE does not have the address $STORAGE_TARGET_ADDR (see \"The storage network\" in nas-storage/README.md)"

  if [ "$STORAGE_USE_SPECIAL" = yes ]; then
    pool=${STORAGE_ZVOL%%/*}
    # feature@allocation_classes is also active for a pool that has only dedup devices.
    if ! devices=$(zpool status "$pool" 2>&1); then
      problem "cannot read the devices of the pool $pool: $devices"
    elif ! grep -qE $'^\tspecial[[:space:]]*$' <<<"$devices"; then
      problem "STORAGE_USE_SPECIAL=yes, but the pool $pool has no special devices"
    fi
    # A kernel with built-in ZFS uses /sys/fs. grep -q succeeds on a match, also if the other file is missing.
    grep -qw volume /sys/{module,fs}/zfs/properties.dataset/special_small_blocks/datasets 2>/dev/null \
      || problem 'STORAGE_USE_SPECIAL=yes needs OpenZFS 2.4: the loaded ZFS module does not support special_small_blocks for volumes'
  fi

  # The runner host sees the same disk name after a change of the volume, so a
  # mounted filesystem would go on with the data of another volume.
  if [ -e "$saved" ] && ! grep -qxF "$(printf 'STORAGE_ZVOL=%q' "$STORAGE_ZVOL")" "$saved"; then
    die "$STORAGE_NAME uses another volume: $(grep '^STORAGE_ZVOL=' "$saved"). To change it, shut down the runner host, run --remove, then --apply."
  fi
  if type=$(zfs get -H -o value type "$STORAGE_ZVOL" 2>/dev/null); then
    [ "$type" = volume ] || die "$STORAGE_ZVOL exists and is a $type, not a volume"
    check_owner
    # First, because a zfs command before 2.4 refuses it. Then nothing has changed yet.
    block=$(zfs get -Hp -o value volblocksize "$STORAGE_ZVOL")
    # Only a local value counts: an inherited one changes with the parent dataset.
    if [ "$STORAGE_USE_SPECIAL" = yes ] && [ "$(zfs get -Hp -s local -o value special_small_blocks "$STORAGE_ZVOL")" != "$block" ]; then
      run zfs set special_small_blocks="$block" "$STORAGE_ZVOL"
      echo '  Only new writes go to the special devices. The data that is there now does not move.'
    fi
    size=$(zfs get -Hp -o value volsize "$STORAGE_ZVOL")
    if [ "$size" -lt "$(to_bytes "$STORAGE_SIZE")" ]; then
      run zfs set volsize="$STORAGE_SIZE" "$STORAGE_ZVOL"
      echo '  Then run on the runner host: sudo xfs_growfs <DATA_DIR>'
    elif [ "$size" -gt "$(to_bytes "$STORAGE_SIZE")" ]; then
      echo "NOTE: $STORAGE_ZVOL is larger than STORAGE_SIZE. This script does not shrink it."
    fi
    if [ "$(zfs get -H -o value sync "$STORAGE_ZVOL")" != disabled ]; then
      run zfs set sync=disabled "$STORAGE_ZVOL"
    fi
  else
    zfs list "${STORAGE_ZVOL%/*}" >/dev/null 2>&1 || problem "the dataset ${STORAGE_ZVOL%/*} does not exist"
    options=(-o compression=lz4 -o sync=disabled -o com.sun:auto-snapshot=false -o "$OWNER_PROPERTY=$STORAGE_NAME")
    # Each block of the volume is "small" with this limit, so all of them go to the special devices.
    if [ "$STORAGE_USE_SPECIAL" = yes ]; then options+=(-o "special_small_blocks=$STORAGE_VOLBLOCKSIZE"); fi
    run zfs create -s -V "$STORAGE_SIZE" -b "$STORAGE_VOLBLOCKSIZE" "${options[@]}" "$STORAGE_ZVOL"
  fi

  {
    echo '# Written by storage-target.sh.'
    for cmd in STORAGE_NAME STORAGE_ZVOL STORAGE_SIZE STORAGE_VOLBLOCKSIZE STORAGE_USE_SPECIAL STORAGE_TARGET_ADDR STORAGE_CLIENT_ADDR STORAGE_TARGET_IFACE; do
      printf '%s=%q\n' "$cmd" "${!cmd}"
    done
  } | write_file "$saved" 644
  if [ "$(readlink -f "$0")" != "$SELF" ]; then run install -m 755 "$0" "$SELF"; fi
  unit_file | write_file "$UNIT_FILE" 644
  nftables_drop_in | write_file "$NFTABLES_DROP_IN" 644
  echo '  The unit loads these firewall rules:'
  firewall_rules | sed 's/^/    /'
  run systemctl daemon-reload
  run systemctl enable "$UNIT"
  run systemctl restart "$UNIT"
  if [ "$MODE" = --apply ]; then echo; status; fi
}

status() {
  systemctl --no-pager --lines=5 status "$UNIT" || true
  echo
  zfs get -o property,value volsize,used,volblocksize,special_small_blocks,compressratio,sync "$STORAGE_ZVOL" || true
  echo
  nft list table inet "$TABLE" || true
  echo
  echo "Connections to port $PORT:"
  ss -tnH "sport = :$PORT"
}

case "$MODE" in
  --dry-run|--apply) plan ;;
  --status) status ;;
  --start) start ;;
  --stop) stop ;;
  --firewall)
    # The restart stops the export. It starts only after its rules load, and systemd tries again.
    if ! firewall_rules | nft -f -; then
      systemctl --no-block try-restart "$UNIT"
      die "the firewall rules of $STORAGE_NAME did not load, so its export stops until they do"
    fi
    ;;
  --remove)
    systemctl disable --now "$UNIT"
    nft delete table inet "$TABLE" 2>/dev/null || true
    rm -f "/etc/runner-storage/$STORAGE_NAME.conf"
    if ! ls /etc/runner-storage/*.conf >/dev/null 2>&1; then
      rm -f "$NFTABLES_DROP_IN"
      systemctl daemon-reload
    fi
    echo "The volume $STORAGE_ZVOL and its data are still there."
    echo "NOTE: the firewall rules of $STORAGE_TARGET_IFACE are gone. Remove that network card from the NAS if nothing uses it."
    ;;
esac
