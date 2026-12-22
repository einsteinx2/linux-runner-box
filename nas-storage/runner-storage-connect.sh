#!/bin/bash
# runner-storage-connect.sh
#
# Connects the storage volume of the runner host over NVMe/TCP. It tries again
# until the NAS answers, so the start order of the two machines does not matter.
#
# Installed by setup-storage-volume.sh as /usr/local/sbin/runner-storage-connect
# and run as root by runner-storage-connect.service.
#
# Usage: runner-storage-connect connect|disconnect
set -euo pipefail

# shellcheck source=/dev/null
source /etc/runner-storage.conf   # TARGET_ADDR, NQN, DEVICE

# The NVMe/TCP target of the Linux kernel rejects a request over 4 MiB, but it
# announces no limit. A ZFS volume announces an optimal size of 32 MiB, so
# without this limit the kernel merges large writes into requests that fail.
# The limit stays over a reconnect. nvme<X>c<Z>n<Y> is the path below the disk.
limit_request_size() {
  local disk queue
  disk=$(basename "$(readlink -f "$DEVICE")")
  [[ "$disk" =~ ^nvme([0-9]+)n([0-9]+)$ ]] || { echo "$DEVICE is $disk, not an NVMe disk" >&2; return 1; }
  for queue in "/sys/block/$disk/queue" "/sys/block/nvme${BASH_REMATCH[1]}c"*"n${BASH_REMATCH[2]}/queue"; do
    [ -d "$queue" ] || continue
    echo 1024 >"$queue/max_sectors_kb"
  done
}

connected() { grep -qxF "$NQN" /sys/class/nvme/nvme*/subsysnqn 2>/dev/null; }

case "${1:-}" in
  connect)
    modprobe nvme-tcp
    for ((tries = 0; ; tries++)); do
      state="connected to $TARGET_ADDR, but $DEVICE is not there yet"
      # ctrl-loss-tmo=-1: after a lost connection, the kernel tries to connect
      # again without a limit. The default gives up after 10 minutes.
      if ! connected && ! error=$(nvme connect -t tcp -a "$TARGET_ADDR" -s 4420 -n "$NQN" --hostnqn="$NQN:host" --ctrl-loss-tmo=-1 2>&1); then
        state="the NAS at $TARGET_ADDR does not accept the connection yet: ${error//$'\n'/ }"
      fi
      # udev makes the device link a moment after the connection.
      for ((i = 0; i < 10; i++)); do
        if connected && [ -b "$DEVICE" ]; then
          limit_request_size
          echo "connected: $DEVICE"
          exit 0
        fi
        sleep 0.5
      done
      # One log line a minute, not one for each try.
      if [ $((tries % 12)) -eq 0 ]; then echo "$state"; fi
    done
    ;;
  disconnect)
    if connected; then nvme disconnect -n "$NQN"; fi
    ;;
  *) echo 'Usage: runner-storage-connect connect|disconnect' >&2; exit 2 ;;
esac
