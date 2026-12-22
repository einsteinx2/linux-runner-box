#!/bin/bash
# setup-storage-volume.sh  (run on the runner host, as a user with sudo)
#
# Connects the volume that storage-target.sh exports on the NAS over NVMe/TCP,
# formats it as XFS if it is empty, and mounts it at DATA_DIR. Run it before
# setup-runner-linux.sh. Safe to run again: it never formats a volume that
# holds data.
#
# It reads runner.conf in the folder above (see example.conf in this folder).
#
# At boot, runner-storage-connect.service tries to connect until the NAS
# answers. The mount, Docker, and the runners wait for it. SSH does not wait.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }

CONF="${HERE%/*}/runner.conf"
[ -r "$CONF" ] || die "$CONF is missing (see README.md)"
# shellcheck source=/dev/null
source "$CONF"
for v in DATA_DIR STORAGE_NAME STORAGE_TARGET_ADDR STORAGE_CLIENT_ADDR; do
  [ -n "${!v:-}" ] || die "$v is not set in runner.conf"
done
STORAGE_PREFIX_LEN=${STORAGE_PREFIX_LEN:-30}
STORAGE_CLIENT_IFACE=${STORAGE_CLIENT_IFACE:-}
ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
[[ "$DATA_DIR" =~ ^(/[a-zA-Z0-9_-]+)+$ ]] || die 'DATA_DIR must be an absolute path of letters, digits, "_", and "-"'
[[ "$STORAGE_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || die 'STORAGE_NAME: use lowercase letters, digits, and "-"'
[[ "$STORAGE_TARGET_ADDR" =~ $ipv4 ]] || die 'STORAGE_TARGET_ADDR must be an IPv4 address'
[[ "$STORAGE_CLIENT_ADDR" =~ $ipv4 ]] || die 'STORAGE_CLIENT_ADDR must be an IPv4 address'
[[ "$STORAGE_PREFIX_LEN" =~ ^[0-9]+$ ]] || die 'STORAGE_PREFIX_LEN must be a number'
[ "$(id -u)" -ne 0 ] || die 'run as your SSH user with sudo, not as root'

# storage-target.sh makes the same names and the same UUID.
NQN="nqn.2014-08.org.nvmexpress:runner-storage:$STORAGE_NAME"
VOLUME_UUID=$(printf '%s' "$NQN" | sha256sum | sed -E 's/^(.{8})(.{4}).(.{3}).(.{3})(.{12}).*/\1-\2-5\3-8\4-\5/')
DEVICE="/dev/disk/by-id/nvme-uuid.$VOLUME_UUID"
CONNECT_UNIT=runner-storage-connect.service

echo '== Checks =='
# The checks of an earlier setup come before the first change.
if [ -r /etc/runner-storage.conf ]; then
  # shellcheck source=/dev/null
  old=$(source /etc/runner-storage.conf && echo "$NQN at $TARGET_ADDR")
  [ "$old" = "$NQN at $STORAGE_TARGET_ADDR" ] || die "this host is set up for $old. To change that, stop the runners and Docker, unmount $DATA_DIR, run \"sudo systemctl disable --now $CONNECT_UNIT\", and remove /etc/runner-storage.conf."
fi
# The only line for DATA_DIR is the one of this script, and that line is for no other folder.
other=$(awk -v d="$DATA_DIR" -v o=",x-systemd.requires=$CONNECT_UNIT," \
  '$1 !~ /^#/ && ($2 == d) != (index("," $4 ",", o) > 0)' /etc/fstab)
[ -z "$other" ] || die "/etc/fstab has a line that conflicts with the storage volume at $DATA_DIR: $other"
if mountpoint -q "$DATA_DIR"; then
  [ "$(findmnt -no SOURCE "$DATA_DIR")" = "$(readlink -f "$DEVICE")" ] || die "another disk is mounted at $DATA_DIR"
elif [ -n "$(sudo ls -A "$DATA_DIR" 2>/dev/null)" ]; then
  die "$DATA_DIR on the system disk is not empty. The mount would hide its files."
fi

echo '== Packages =='
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nvme-cli xfsprogs iproute2 iputils-ping

echo '== Storage network =='
has_address() { grep -qF " $STORAGE_CLIENT_ADDR/" <<<"$(ip -4 -o addr show)"; }
if has_address; then
  echo "$STORAGE_CLIENT_ADDR is configured already"
else
  if [ -z "$STORAGE_CLIENT_IFACE" ]; then
    # The storage card is the one network card that has no IPv4 address.
    mapfile -t free < <(
      for path in /sys/class/net/*; do
        name=${path##*/}
        [ -e "$path/device" ] || continue
        [ -n "$(ip -4 -o addr show dev "$name")" ] || echo "$name"
      done
    )
    [ "${#free[@]}" -eq 1 ] || die "found ${#free[@]} network cards with no IPv4 address (${free[*]:-none}); set STORAGE_CLIENT_IFACE in runner.conf"
    STORAGE_CLIENT_IFACE=${free[0]}
  fi
  # ifup is in /usr/sbin, which is not in the PATH of a normal user.
  sudo sh -c 'command -v ifup' >/dev/null || die "ifupdown is not installed: give $STORAGE_CLIENT_IFACE the address $STORAGE_CLIENT_ADDR/$STORAGE_PREFIX_LEN yourself, with no gateway, then run this script again"
  grep -qE '^[[:space:]]*source(-directory)?[[:space:]]+/etc/network/interfaces\.d' /etc/network/interfaces \
    || die '/etc/network/interfaces does not include /etc/network/interfaces.d'
  # No gateway: this network leads only to the NAS.
  sudo tee /etc/network/interfaces.d/runner-storage >/dev/null <<EOF
auto $STORAGE_CLIENT_IFACE
iface $STORAGE_CLIENT_IFACE inet static
    address $STORAGE_CLIENT_ADDR/$STORAGE_PREFIX_LEN
EOF
  sudo ifup "$STORAGE_CLIENT_IFACE"
  has_address || die "ifup did not set $STORAGE_CLIENT_ADDR on $STORAGE_CLIENT_IFACE"
  echo "$STORAGE_CLIENT_IFACE has $STORAGE_CLIENT_ADDR/$STORAGE_PREFIX_LEN"
fi
ping -c 1 -W 3 "$STORAGE_TARGET_ADDR" >/dev/null \
  || die "$STORAGE_TARGET_ADDR does not answer. Check the storage network and storage-target.sh on the NAS."

echo '== Connection =='
sudo install -m 755 "$HERE/runner-storage-connect.sh" /usr/local/sbin/runner-storage-connect
first_setup=0
[ -e /etc/runner-storage.conf ] || first_setup=1
config=$(mktemp)
printf 'TARGET_ADDR=%q\nNQN=%q\nDEVICE=%q\n' "$STORAGE_TARGET_ADDR" "$NQN" "$DEVICE" >"$config"
sudo install -m 644 "$config" /etc/runner-storage.conf
rm -f "$config"
sudo install -m 644 "$HERE/$CONNECT_UNIT" "/etc/systemd/system/$CONNECT_UNIT"
sudo systemctl daemon-reload
# The unit would wait forever for a wrong setting. Try the connection first.
if ! sudo timeout 60 /usr/local/sbin/runner-storage-connect connect; then
  if [ "$first_setup" = 1 ]; then sudo rm -f /etc/runner-storage.conf; fi
  die "cannot connect to $STORAGE_TARGET_ADDR. Check: storage-target.sh <host.conf> --status on the NAS."
fi
sudo systemctl enable --now "$CONNECT_UNIT"

echo '== Filesystem =='
# blkid exits with 2 if it finds nothing. Each other failure must stop the script.
rc=0
found=$(sudo blkid -p -o export "$DEVICE") || rc=$?
fs_type=$(sed -n 's/^TYPE=//p' <<<"$found")
if [ "$rc" = 2 ] && [ -z "$found" ]; then
  # blkid knows many formats, but not all. Only zeros prove an empty volume.
  echo "reading all of $DEVICE to make sure that it is empty (a few minutes for a large volume)"
  if ! sudo cmp -s -n "$(sudo blockdev --getsize64 "$DEVICE")" "$DEVICE" /dev/zero; then
    die "$DEVICE holds data of an unknown type, or a read failed. This script does not format it."
  fi
  # 4 KiB sectors: XFS cannot use the 16 KiB blocks of the ZFS volume as its sector size.
  sudo mkfs.xfs -L runners -s size=4096 -m reflink=1 "$DEVICE"
elif [ "$rc" != 0 ]; then
  die "blkid failed on $DEVICE (exit code $rc)"
elif [ "$fs_type" != xfs ]; then
  die "$DEVICE holds ${fs_type:-a partition table or another signature}, not XFS. This script does not format it."
fi
fs_uuid=$(sudo blkid -p -s UUID -o value "$DEVICE")
[ -n "$fs_uuid" ] || die "no filesystem UUID on $DEVICE"

echo '== Mount =='
# nofail: SSH logins do not wait for the volume at boot. Docker and the runners
# do wait: setup-runner-linux.sh makes them need this mount.
# device-timeout=0: wait as long as the NAS needs to start.
options="noatime,nofail,_netdev,x-systemd.requires=$CONNECT_UNIT,x-systemd.device-timeout=0"
line="UUID=$fs_uuid $DATA_DIR xfs $options 0 0"
if ! grep -qxF "$line" /etc/fstab; then
  # Write the whole new file first. mv then replaces /etc/fstab in one step.
  fstab=$(mktemp)
  awk -v d="$DATA_DIR" '$1 ~ /^#/ || $2 != d' /etc/fstab >"$fstab"
  echo "$line" >>"$fstab"
  sudo cp /etc/fstab /etc/fstab.bak
  sudo install -m 644 "$fstab" /etc/fstab.new
  sudo mv /etc/fstab.new /etc/fstab
  rm -f "$fstab"
fi
if ! mountpoint -q "$DATA_DIR"; then
  sudo mkdir -p "$DATA_DIR"
  # Nothing can write to the system disk by mistake while the volume is not mounted.
  sudo chattr +i "$DATA_DIR"
fi
sudo systemctl daemon-reload
sudo systemctl start "$(systemd-escape -p --suffix=mount "$DATA_DIR")"
[ "$(findmnt -no UUID "$DATA_DIR")" = "$fs_uuid" ] || die "$DATA_DIR is not mounted from $DEVICE"
# A weekly TRIM gives the space of deleted files back to the ZFS pool.
sudo systemctl enable --now fstrim.timer

echo
df -h "$DATA_DIR"
echo "Done. The volume is mounted at $DATA_DIR."
