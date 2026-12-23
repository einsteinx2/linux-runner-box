# Runner data on a NAS over NVMe/TCP

This folder is optional. It is for a runner host with a small system disk and a Linux NAS with ZFS. The NAS exports a ZFS volume over NVMe/TCP, and the runner host mounts it as its [data disk](../README.md#a-data-disk). A host that uses its own disks needs nothing from this folder.

NVMe/TCP gives the host a block device, so Docker can use it. NFS cannot hold the Docker data. The volume has XFS, because XFS copies files with reflinks: `cp --reflink=auto` from the shared cache shares the data blocks and does not write them again.

One volume belongs to one host. Never export a volume to two hosts: XFS is not a cluster filesystem, and two hosts that mount it destroy the data.

| File | Runs on | Purpose |
|---|---|---|
| `example.conf` | | The settings to add to the settings file of the host |
| `storage-target.sh` | NAS | Creates the volume, exports it, and loads the firewall rules |
| `setup-storage-volume.sh` | runner host | Connects, formats, and mounts the volume |
| `runner-storage-connect.sh`, `.service` | runner host | Connect the volume at boot |
| `storage-bench.sh` | runner host | Compares the speed of the volume and the system disk |

## Setup

1. Add the lines of `example.conf` to the settings file of the host, and change the values.
2. Make the [storage network](#the-storage-network).
3. Run `storage-target.sh` on [the NAS](#the-nas).
4. On your own machine, run `./provision-host.sh hosts/<name>.conf`. If `STORAGE_NAME` is set, it connects the volume before it sets up the runners. Its step `storage` does only that part: use it to mount the volume when you [move a host that is set up already](../README.md#changing-these-settings-later).

   To do it on the runner host itself, run `./nas-storage/setup-storage-volume.sh`, then `./setup-runner-linux.sh`.

## The storage network

NVMe/TCP has no encryption here, so use a private network between the NAS and the runner host. If both are VMs on one server, connect them with a virtual switch that has no physical port. The storage traffic then stays inside the server. In Proxmox, that is a Linux bridge with no ports, no address, and no gateway.

1. Give the NAS and the runner host a second network card on that network. For VMs, use VirtIO cards.
2. Choose two private addresses that your other networks do not use, for `STORAGE_TARGET_ADDR` and `STORAGE_CLIENT_ADDR`.
3. On the NAS, give the new card its address. With ifupdown, write `/etc/network/interfaces.d/runner-storage` and run `sudo ifup <card>`:

   ```
   auto <card>
   iface <card> inet static
       address <STORAGE_TARGET_ADDR>/30
   ```

   Set no gateway. The setup script gives the card of the runner host its address.
4. Give each further runner host a network, a pair of addresses, and a volume of its own.

## The NAS

`storage-target.sh` creates the volume, exports it, and loads firewall rules for the storage card. The rules let the runner host reach only port 4420 of the storage address. They drop all other traffic from the storage card, and they forward nothing from or to it. They also drop connections to port 4420 of the storage address that arrive on another card. Copy `storage-target.sh` and the settings file to the NAS, then:

```sh
sudo ./storage-target.sh <name>.conf            # print each step, change nothing
sudo ./storage-target.sh <name>.conf --apply
sudo ./storage-target.sh <name>.conf --status
```

The NAS needs ZFS, nftables, and a kernel with the module `nvmet-tcp`. The kernel of Debian has it.

- The volume is sparse: it uses only the space that holds data. A weekly TRIM on the runner host gives the space of deleted files back.
- If the pool has hard disks and [special devices](https://openzfs.github.io/openzfs-docs/man/v2.4/7/zpoolconcepts.7.html#Special_Allocation_Class) (SSDs), set `STORAGE_USE_SPECIAL=yes`. The data of the volume then goes to the SSDs, because hard disks are slow for many small files. This needs OpenZFS 2.4. By default, ZFS keeps 25% of the special devices for metadata: when the other 75% is full, new data goes to the hard disks. The SSDs also hold the metadata of the whole pool, so check their free space (`zpool list -v`) and their wear first. With `no`, the script does not touch `special_small_blocks`: a new volume inherits it from its parent dataset, and an existing volume keeps its value. To stop, set `no` and run `sudo zfs set special_small_blocks=0 <STORAGE_ZVOL>`; this changes only new writes.
- The volume gets `sync=disabled`. After a power failure, it can lose the last few seconds of writes. If the filesystem is damaged, see [A damaged filesystem](#a-damaged-filesystem).
- `--apply` marks a new volume with the ZFS property `runner-storage:host`. It refuses an existing volume that does not belong to this host. It also refuses to give a host another volume while the old export exists: shut down the runner host, run `--remove`, then run `--apply`.
- To make the volume larger, raise `STORAGE_SIZE`, run `--apply` again, and run `sudo xfs_growfs <DATA_DIR>` on the runner host. XFS cannot shrink.
- `--apply` on a running export interrupts the storage for about 10 seconds. Running jobs wait, and the connection comes back.
- A start, a reload, or a stop of `nftables.service` deletes the rules of the storage card and then loads them again. The export keeps running, so for a moment nothing filters its port and the storage card. If the rules do not load, the export stops, and systemd tries again every 10 seconds until they do. `systemctl status runner-storage-target@<name>` shows the error. If you run `nft -f /etc/nftables.conf` by hand and that file has `flush ruleset`, the rules are gone. Then run `sudo systemctl reload runner-storage-target@<name>`.

## The runner host

`setup-storage-volume.sh` connects the volume, formats it if it is empty, and mounts it. It never formats a volume that holds data: before the first format, it reads the whole volume and stops if it finds anything but zeros. At boot, `runner-storage-connect.service` tries until the NAS answers. SSH does not wait for it. If you restart both machines, the start order does not matter. For a clean shutdown, stop the runner host before the NAS.

The service also limits a request to 1 MiB. The NVMe/TCP target of Linux rejects a request over 4 MiB, but it does not announce that limit. Without the limit, large writes to a ZFS volume fail with `I/O Error (sct 0x0 / sc 0xf)`.

## A damaged filesystem

If `xfs_repair` cannot repair the filesystem, format the volume again. This deletes the runners, the Docker data, and the caches. On the runner host:

```sh
sudo systemctl stop 'github-runner-*'     # the watchdog starts stopped runners again
sudo systemctl stop 'actions.runner.*' docker.socket docker.service
sudo umount <DATA_DIR> && . /etc/runner-storage.conf && sudo mkfs.xfs -f -L runners -s size=4096 "$DEVICE"
```

Then run `setup-storage-volume.sh` and `setup-runner-linux.sh` again (or `provision-host.sh`), with a new registration token. The runners replace their old registrations on GitHub, and the setup starts the watchdog again.

## Stop using the volume

1. Delete the `STORAGE_` lines from the settings file of the host. `provision-host.sh` connects the volume as long as `STORAGE_NAME` is set. Keep the copy of the file on the NAS for the last step.
2. Move the runners to another disk: see [Changing these settings later](../README.md#changing-these-settings-later). Delete `DATA_DIR` for the system disk, or set it to the new disk.
3. Unmount the volume and delete its line in `/etc/fstab`.
4. Run `sudo systemctl disable --now runner-storage-connect` and delete `/etc/runner-storage.conf`.
5. On the NAS, run `sudo ./storage-target.sh <name>.conf --remove`. The volume and its data stay.
