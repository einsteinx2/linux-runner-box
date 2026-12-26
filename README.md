# linux-runner-box

Turns a Debian 13 machine (bare metal, VM, or VPS; x86_64 or arm64) into an always-on host for several GitHub Actions self-hosted runners. The setup script installs a common build toolchain and Docker, registers the runners as systemd services, and installs a watchdog that polls GitHub every two minutes with a read-only token and restarts any runner GitHub reports as offline — the state a runner gets stuck in after a network outage, where the process is alive but never reconnects. No `gh` CLI and no account sign-in on the machine; the only credentials it holds are the runners' own registration and a fine-grained PAT that can only list runners.

The runners are persistent, not ephemeral: they favor fast jobs and warm caches over a clean environment per job. Use them for private repositories you trust.

## What gets installed

- Packages: `git`, `git-lfs`, `curl`, `jq`, `tar`, `gzip`, `unzip`, `zip`, `zstd`, `xz-utils`, `build-essential`, `pkg-config`, `python3`, `python3-venv`, `docker.io`, `docker-cli`, `docker-buildx`, plus anything in `EXTRA_APT_PACKAGES`.
- `uv` in `/usr/local/bin` (Debian 13 does not package it).
- Go, Node, and Python toolchains come from `actions/setup-go`, `actions/setup-node`, and `uv` in the workflows. Each runner keeps its own tool cache under `_work/_tool`, so a toolchain downloads once per runner.
- A daily disk cleanup, a disk check in the watchdog, two job hooks, and a size limit for the Docker build cache. See [Disk space](#disk-space).
- The runner user joins the `docker` group, so jobs can use `container:` and `services:`.

To add a tool, add its package to `EXTRA_APT_PACKAGES` and rerun the script.

## Caches

All runners run as one user and share one `$HOME`, so the Go build and module caches, the npm cache, and the uv cache are shared. Each tool locks its own cache, so concurrent jobs are safe.

The script also creates `CACHE_DIR` (default `/var/cache/github-runners`), owned by the runner user, and exports it to every job as `RUNNER_SHARED_CACHE` through each runner's `.env`. Workflows can keep their own entries there (for example, prebuilt `node_modules` keyed by lockfile). A workflow owns its entries and their pruning; the box never deletes anything there.

Container jobs run as root, so files they write into the workspace or a bind-mounted cache are root-owned. The job-started hook gives the files under `_work` back to the runner user before the checkout (see [Disk space](#disk-space)). Files in a bind-mounted cache outside `_work`, for example in `CACHE_DIR`, stay root-owned: a job that writes there from a container must chown them itself.

The cleanup trims the Go build cache only in an emergency pass. Nothing trims `~/go/pkg/mod`, `~/.npm`, `~/.cache/uv`, or `CACHE_DIR`. Clear them by hand when disk space matters.

## Setup

To set up a new machine over SSH from your own machine in one command, see [A new host in one command](#a-new-host-in-one-command). To do it on the machine itself:

1. Install Debian 13 with a normal user that has sudo, and enable SSH. For a VM, enable autostart in the hypervisor.
2. Clone this repo onto the machine and copy `hosts/example.conf` to `runner.conf` next to `setup-runner-linux.sh`. Set `RUNNER_URL`, `SCOPE`, `RUNNER_COUNT` (or [groups](#runner-groups)), `RUNNER_PREFIX`, and `LABELS`. You can also set each other variable from the top of `setup-runner-linux.sh`, for example the disk settings of [Disk space](#disk-space). git ignores `runner.conf`.
3. From another machine, create a fine-grained PAT with only **Self-hosted runners: Read-only** (org runners) or **Administration: Read-only** (repo runners).
4. From another machine, get a runner registration token from *Settings → Actions → Runners → New self-hosted runner*. It is valid for one hour and registers all runners.
5. On the machine, run `./setup-runner-linux.sh` as the normal user and paste the two tokens when prompted (or pass `REG_TOKEN=... WATCHDOG_TOKEN=...`). A rerun keeps the registered runners 1 to `RUNNER_COUNT` and the stored PAT.
6. Verify with `systemctl list-units 'actions.runner.*'` and `journalctl -t github-runner-watchdog -f`.

A rerun of the script on a machine that it set up before is also the upgrade path. It installs the new parts and adds the hook lines to each runner's `.env`. It restarts a runner only when its `.env` changed and it runs no job; for a busy runner, it waits until the job ends.

In an earlier version, you edited the settings at the top of `setup-runner-linux.sh`. Before you upgrade such a machine, copy each value that you changed to `runner.conf`. `RUNNER_PREFIX` and `LABELS` have no default now: if you did not set them, copy them from the old version of the script, so that the runners keep their names.

## A new host in one command

`provision-host.sh` runs on your own machine (macOS or Linux). It copies this repository and one settings file to the new host and runs the setup there over SSH.

1. Install Debian 13 with only the SSH server. Add an SSH user with your key and sudo.
2. Copy `hosts/example.conf` to `hosts/<name>.conf` and edit it. git ignores it.
3. Run `./provision-host.sh hosts/<name>.conf`. The setup asks for the registration token and the watchdog token.

To run one step only, add its name: `check`, `copy`, or `runners`. The step `runners` copies the repository and the settings first. Each step is safe to run again. For the next host, copy the settings file and change the address, the names, and the count.

## Disk space

A full disk stops every job on the box in seconds. The setup script installs four parts against it.

### The daily cleanup

`github-runner-cleanup.timer` runs `/usr/local/sbin/github-runner-cleanup` as root once a day at about 04:30. The script removes only data that comes back by itself. It skips each runner that runs a job (a `Runner.Worker` process runs from `<runner folder>/bin*/`). It never touches the registration files of a runner (`.runner`, `.credentials*`, `.env`, `.path`, `.service`, `svc.sh`, `config.sh`), the current runner version, `_work/_tool`, or `CACHE_DIR`.

The normal pass removes:

- `_work/_update` of each runner (about 680 MB each), if nothing in it changed in the last hour. A runner self-update leaves it.
- The `bin.<version>` and `externals.<version>` folders that the symlinks `bin` and `externals` do not point to (about 600 MB each). If the symlinks are not there, or changed in the last hour, the script keeps all versions.
- Files in `_diag` older than 7 days, and files in `_work/_temp` older than 2 days.
- Files of the runner user in `/tmp`, and in `DATA_DIR/tmp` if you use a [data disk](#a-data-disk), older than 2 days.
- Docker: stopped containers and unused images older than 3 days (Docker counts the age of an image from its build, not from its last use, so an unused pulled image goes at the next run if its build is older), build cache records not used for 7 days, and the build cache above `BUILD_CACHE_KEEP_GB`. Docker never removes an image that a container uses.
- It also gives the files of other owners under each idle runner's `_work` back to the runner user.

If free space is under `DISK_LOW_FREE_GB`, before or after the normal pass, the emergency pass follows. It also removes:

- Files in `_diag` older than 1 day, files in `_work/_temp` older than 1 hour, and files of the runner user in `/tmp` older than 1 day.
- The Go build cache (`go clean -cache`, with the newest `go` from the tool caches).
- Docker: all stopped containers older than 1 hour, all unused images, all build cache, and unused anonymous volumes.

The ages are variables at the top of `runner-cleanup.sh`. Every delete checks that its path is a plain absolute path under the expected folder, with no symlink on the way. A job can change the files under `_work` while the cleanup runs, so the root steps do not act on a stored path: files go with `find -delete` and ownership with `find -execdir chown -h`, which work relative to the folder that `find` opened. The runner versions, `_work/_update`, and the Go build cache go as the runner user.

To see what a run would do, without a change:

```sh
sudo github-runner-cleanup --dry-run               # the normal pass
sudo github-runner-cleanup --dry-run --emergency   # also the emergency pass
```

To see the last runs: `journalctl -t github-runner-cleanup`. Each run logs the free space before and after.

The script also works on a machine that this repository did not set up, as the plain runner user. Give the runner folders in `RUNNER_DIRS` (folders or glob patterns; a folder counts only if it holds `config.sh`). Without root or passwordless sudo, the script skips the ownership fix and the files of other owners, with one log line:

```sh
RUNNER_DIRS='/opt/github-runners/*' ./runner-cleanup.sh --dry-run
```

### The disk check and the notification

The watchdog runs `github-runner-cleanup --check` every two minutes, before it asks GitHub. If free space on the filesystem of the runner home or of the Docker root is under `DISK_LOW_FREE_GB`, it writes a `WARNING: disk space low` line to the journal and starts the cleanup service. The check stops after 60 seconds at most, and a failed check does not stop the restarts of the watchdog. It starts the service again only 15 minutes after the last emergency pass.

To get a message when the disk passes the threshold, give a webhook URL to the setup script: `DISK_WEBHOOK_URL=... ./setup-runner-linux.sh`. The script stores it root-owned in `/var/lib/github-runner-watchdog/disk-webhook` (mode 600). The check posts one message when free space gets low and one when it is fine again (2 GB above the threshold). The body is JSON with the text in both `text` and `content`, which Slack and Discord webhooks accept. To stop the messages, remove the file.

### The job hooks

Each runner's `.env` sets `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `ACTIONS_RUNNER_HOOK_JOB_COMPLETED`. A sudoers rule (`/etc/sudoers.d/github-runner-cleanup`) lets the hooks run two root commands, and no others: `systemctl start github-runner-cleanup.service` and `github-runner-cleanup --fix-owner <folder>`. The script refuses any argument after the folder, and it accepts only a folder of `RUNNER_DIRS`.

- Before each job, and so before its checkout, the job-started hook gives the files of other owners under the runner's `_work` back to the runner user. It does this only if the last job did not end cleanly (the job-completed hook left no marker) or a quick test finds such a file in the top four levels of `_work`.
- If free space is under `DISK_MIN_FREE_GB`, the hook runs the emergency cleanup once and waits for it, at most 10 minutes. If space stays under the minimum, the job fails at once with `Disk full on runner <name>: <N> GB free`. When space is fine, the disk test costs one `df`.
- Only a full disk fails a job. If the hook itself fails (no config file, a missing command, a failed `df`), the job runs on.

### The Docker build cache limit

The build cache was the largest single item on the runner boxes. The setup script merges these keys into `/etc/docker/daemon.json` and keeps the other keys:

```json
{ "builder": { "gc": { "enabled": true, "defaultKeepStorage": "<BUILD_CACHE_KEEP_GB>GB" } } }
```

With them, BuildKit in the Docker daemon (Docker 26 in Debian 13) deletes old cache records itself when the cache passes the size. Docker 28 and later read `defaultKeepStorage` as the older name of `defaultReservedSpace`. The setup script restarts Docker only when the file changed and no runner runs a job. Otherwise it prints a warning: rerun the script later, or run `sudo systemctl restart docker` when no job runs. The limit covers the default builder only. A `docker-container` builder that a workflow creates (for example with `docker/setup-buildx-action`) keeps its own cache.

### Settings

Set these in `runner.conf`. The defaults are at the top of `setup-runner-linux.sh`. `auto` sizes a value from the disk; or give a number of GB.

| Variable | Default | Meaning |
|---|---|---|
| `DISK_LOW_FREE_GB` | `auto`: 15% of the disk, 5 to 20 GB | Under this: warning, notification, emergency pass |
| `DISK_MIN_FREE_GB` | `auto`: 4% of the disk, 2 to 5 GB | Under this: a job fails at its start, after one emergency pass |
| `BUILD_CACHE_KEEP_GB` | `auto`: 10% of the Docker disk, 2 to 20 GB | The kept size of the Docker build cache |
| `TOOL_CACHE_DIR` | empty | One tool cache for all runners (see below) |

The setup script writes the values to `/etc/github-runner-disk.conf`. On a 126 GB disk, `auto` gives 18, 5, and 12 GB. On a 60 GB disk, it gives 9, 2, and 6 GB.

### Disk size

Measured on a box with 20 runners, each runner folder uses about 3.5 GB: the runner itself, `_work/_tool` (about 0.8 GB), the checkouts, and after a self-update `_work/_update` and the old version until the next cleanup. The per-runner tool cache `_work/_tool` is the largest fixed cost. The shared caches (Go build and module caches, `CACHE_DIR`, project caches, `/tmp`) used about 20 GB.

```
disk >= 10 GB (system) + N x 3.5 GB + shared caches + BUILD_CACHE_KEEP_GB + 5 GB (images) + DISK_LOW_FREE_GB
```

- 20 runners with 20 GB of shared caches and `auto` values: 10 + 70 + 20 + 15 + 5 + 20 = 140 GB, so give it 150 GB. A 126 GB disk is too small for this load.
- The minimum for N runners, with the smallest settings (`BUILD_CACHE_KEEP_GB=2`, `DISK_LOW_FREE_GB=5`) and the shared caches that your workflows need: 22 GB + N x 3.5 GB + shared caches. With 20 GB of shared caches, a 60 GB disk holds about 5 runners.

On a small disk:

- Lower `BUILD_CACHE_KEEP_GB` first (2 to 5 GB). It was the largest item on both boxes.
- Lower the ages at the top of `runner-cleanup.sh`: for example `DIAG_MAX_AGE_DAYS=2`, `TEMP_MAX_AGE_DAYS=1`, `IMAGE_MAX_AGE_DAYS=1`, `BUILD_CACHE_MAX_AGE_DAYS=2`.
- Run fewer runners. Each runner costs about 3.5 GB.

### One tool cache for all runners

`TOOL_CACHE_DIR` makes all runners share one tool cache (`RUNNER_TOOL_CACHE` in each `.env`). On a box with 20 runners, this saves about 15 GB. It is off by default, because it is not safe with concurrent jobs: `@actions/tool-cache`, which `actions/setup-go` and `actions/setup-node` use, has no lock. When two jobs install the same version at the same time, one job deletes the folder that the other job fills or uses. If the workflows pin few versions and the cache is warm, the risk is small. Turn it on only if you accept it. The old `_work/_tool` folders stay; remove them by hand.

## Optional settings

Both settings are off by default.

### A separate runner user

By default, the runners belong to the user that runs the setup. `RUNNER_USER=<name>` gives them a user of their own, which the setup creates. The jobs then do not run as your SSH user. It is not a security boundary: a job that can use Docker can become root on the host.

### A data disk

By default, everything is on the system disk. `DATA_DIR=<folder>` puts all runner data on another disk, which the host must mount at that folder at boot. It also needs a separate `RUNNER_USER`.

| Data | Path |
|---|---|
| Home of `RUNNER_USER`: the runners, `_work`, and the Go, npm, and uv caches | `DATA_DIR/<RUNNER_USER>` |
| Docker images, containers, and build cache | `DATA_DIR/docker` |
| Shared cache; `CACHE_DIR` is a link to it | `DATA_DIR/cache` |
| `TMPDIR` of the jobs (Debian 13 keeps `/tmp` in memory) | `DATA_DIR/tmp` |

Docker and the runners start only while the disk is mounted.

The disk can also be a ZFS volume on a NAS: see [nas-storage](nas-storage/README.md).

### Changing these settings later

The setup does not move runner data, so it refuses to change `DATA_DIR` or `RUNNER_USER` on a host that it set up before. To change them:

1. Remove each runner in its folder: `sudo ./svc.sh stop`, `sudo ./svc.sh uninstall`, and `./config.sh remove` as the runner user.
2. Delete `/etc/github-runner-disk.conf`. If the host used a `DATA_DIR`, also delete `/etc/systemd/system/docker.service.d/data-volume.conf` and the link `CACHE_DIR`, and remove `data-root` from `/etc/docker/daemon.json`. Then run `sudo systemctl daemon-reload` and restart Docker.
3. In the settings file, set the new `DATA_DIR` and a new `RUNNER_USER`, because the old one keeps its home. If `CACHE_DIR` or `TOOL_CACHE_DIR` is a folder on the old disk, change it too. Mount the new disk.
4. If the place of the shared cache changes, move the cache (`sudo mv -T <old folder> <new folder>`) or delete it. Its folder is `DATA_DIR/cache`, or `CACHE_DIR` on a host with no `DATA_DIR`.
5. Run the setup again. It gives the caches to the new user before it starts the runners.

## Runner groups

By default, all runners of a host have the labels of `LABELS`. To give some runners other labels, replace `RUNNER_COUNT` with one `GROUP` line for each group: `GROUP=<name>:<count>:<labels>`. The lines have the format of the macOS version of this repository.

```sh
RUNNER_PREFIX=box-
LABELS=self-hosted,Linux,X64
GROUP=:10:build
GROUP=light:5:light
```

- Each runner gets the labels of `LABELS` and the labels of its group. A label that only some runners must have goes into the group, not into `LABELS`.
- The runners of group `G` are `<prefix>G-1`, `<prefix>G-2`, and so on, in `actions-runner-G-1`, `actions-runner-G-2`, and so on. The example gives `box-1` to `box-10` with `self-hosted,Linux,X64,build`, and `box-light-1` to `box-light-5` with `self-hosted,Linux,X64,light`.
- One group can have no name. Its runners have the names and the folders of `RUNNER_COUNT`, so a host that you set up before keeps its runners when you add a group. The script refuses to drop all of them. If you want that, run it with `REMOVE_UNNAMED=yes`.
- The script removes a runner of a named group only if it set up that runner itself (the file `.runner-box-id` in its folder).
- A name starts with a lower-case letter, and then has only lower-case letters, digits, and `-`. The labels can be empty. Write no space in the line.
- No other host may have a prefix that starts with `<prefix>G-`: its runners would have the same names. GitHub refuses a new runner of a group if it knows the name already. To replace the old one, for example after you lost the disk, run the script with `REPLACE_NAMED=yes`.
- The script does not change the labels of a runner that is registered already. Change them on GitHub, or remove the runner and run the script again.

A group is useful for small jobs that mostly wait: they do not take the place of a build job, and each one costs little memory.

## Changing the number of runners

With `GROUP` lines, change the counts in the settings file and run `./setup-runner-linux.sh` again: it adds the missing runners and removes those that no group wants. The rest of this section is for `RUNNER_COUNT`.

Run `./setup-runner-linux.sh <count>` on the machine, or edit `RUNNER_COUNT` in `runner.conf` and run the script again. The script keeps runners 1 to `<count>`, adds the missing runners, and removes the runners with a higher number.

- To add runners, the script asks for a registration token (or pass `REG_TOKEN=...`).
- To remove runners, the script asks for a removal token (or pass `REMOVE_TOKEN=...`). This is not the registration token. Get it from the *Remove* dialog of a runner on GitHub. It is valid for one hour and removes all the extra runners.
- The script refuses to remove a runner that is in the middle of a job. Wait for the job to finish, then run the script again.

The argument is not saved. A later run without the argument uses `RUNNER_COUNT` from `runner.conf`, so edit that file to make the count permanent. `provision-host.sh` replaces `runner.conf` on the host with your `hosts/<name>.conf`, so change the count there too.
