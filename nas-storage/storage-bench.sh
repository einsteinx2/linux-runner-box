#!/bin/bash
# storage-bench.sh  (run on the runner host, as a user with sudo)
#
# Compares the speed of folders on different disks, for example the data volume
# and the system disk. Run it when no job runs. It takes about one minute for
# each folder and removes its files at the end.
#
# Usage: storage-bench.sh [folder...]     default: DATA_DIR of runner.conf, and /var/tmp
#
# The fio tests use direct I/O, so they skip the page cache of this machine. A
# NAS can still answer reads from its own memory. The small-file test does what
# a job does with node_modules: it writes, copies, reads, and deletes many files.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR=''
# shellcheck source=/dev/null
if [ -r "${HERE%/*}/runner.conf" ]; then source "${HERE%/*}/runner.conf"; fi
if [ $# -eq 0 ]; then set -- ${DATA_DIR:+"$DATA_DIR"} /var/tmp; fi
SECONDS_PER_TEST=${SECONDS_PER_TEST:-8}
SIZE=${SIZE:-2G}
FILES=${FILES:-20000}
[[ "$FILES" =~ ^[1-9][0-9]*$ && $((FILES % 500)) -eq 0 ]] || { echo 'FILES must be a multiple of 500' >&2; exit 1; }

if ! command -v fio >/dev/null || ! command -v jq >/dev/null; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends fio jq
fi

work=
trap 'if [ -n "$work" ]; then sudo rm -rf -- "$work"; fi' EXIT

fio_test() { # <title> <fio options...>
  local title=$1
  shift
  sudo fio --name=t --filename="$work/fio" --size="$SIZE" --ioengine=libaio --direct=1 \
    --time_based --runtime="$SECONDS_PER_TEST" --group_reporting --output-format=json "$@" \
    | jq -r --arg t "$title" '.jobs[0] | [.read, .write] | max_by(.io_bytes)
      | "  \($t): \(.iops | round) IOPS, \(.bw_bytes / 1000000 | round) MB/s, mean \(.clat_ns.mean / 1000 | round) us, p99 \(.clat_ns.percentile["99.000000"] / 1000 | round) us"'
}
timed() { # <title> <command...>
  local title=$1 start end
  shift
  sync
  echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
  start=$(date +%s%N)
  "$@"
  sync -f "$work"
  end=$(date +%s%N)
  echo "  $title: $(((end - start) / 1000000)) ms"
}
write_files() {
  # split makes 4 KiB files, 500 in each folder.
  local i
  for ((i = 0; i < FILES / 500; i++)); do
    mkdir -p "$work/files/$i"
    head -c $((500 * 4096)) /dev/urandom | split -a 4 -b 4096 - "$work/files/$i/f"
  done
}
read_files() { find "$work/files" -type f -exec cat {} + >/dev/null; }

for folder in "$@"; do
  [ -d "$folder" ] || { echo "$folder is not a folder" >&2; exit 1; }
  work=$(sudo mktemp -d "$folder/storage-bench.XXXXXX")
  sudo chown "$(id -u):$(id -g)" "$work"
  echo "$folder ($(findmnt -no FSTYPE,SOURCE -T "$folder" | tr -s ' '))"
  fio_test 'sequential write 1 MiB' --rw=write --bs=1M --iodepth=16
  fio_test 'sequential read 1 MiB' --rw=read --bs=1M --iodepth=16
  fio_test 'random write 4 KiB, depth 32' --rw=randwrite --bs=4k --iodepth=32
  fio_test 'random read 4 KiB, depth 32' --rw=randread --bs=4k --iodepth=32
  fio_test 'random write 4 KiB with fsync, depth 1' --rw=randwrite --bs=4k --iodepth=1 --fsync=1
  sudo rm -f "$work/fio"
  timed "write $FILES files of 4 KiB" write_files
  timed 'copy them with cp --reflink=auto' cp -a --reflink=auto "$work/files" "$work/copy"
  timed 'read them' read_files
  timed 'delete both copies' rm -rf "$work/files" "$work/copy"
  sudo rm -rf -- "$work"
  work=
  echo
done
