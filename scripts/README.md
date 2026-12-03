# scripts/

Operational helper scripts for running GlueX data senders and analysing
output from the HAIDIS/ERSAP shared-memory pipeline.

---

## start-gluex-sender.sh

Continuously sends all GlueX ROOT files in a data volume to an EJFAT load
balancer using a Podman container.  The loop restarts `e2sar-root` after each
run and exits only when a stop-file is created (or `stop-gluex-sender.sh` is
called).

**Usage:**

```bash
./start-gluex-sender.sh [--lbid 1|2] [--parallel P] [--repeat N] [--numsocks N] [--eventsize MB]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--lbid N` | `1` | Load balancer to use. `1` = production/stable, `2` = testing only. Both sender and receiver must target the same LB. |
| `--parallel P` | `1` | Number of files read at a time (`e2sar-root --parallel`), one child process per file. Values of 5–10 improve throughput significantly. |
| `--repeat N` | — | Send N copies of the dataset under the same data ID (`e2sar-root --repeat N`): each file is read once and every batch is sent N times by one `e2sar-root` process, so event numbers never collide. Can be combined with `--parallel`. |
| `--numsocks N` | `max(4, P × N)` | Segmenter send sockets/threads (`e2sar-root --numsocks`). Passed only when given; otherwise `e2sar-root` uses `max(4, P × N)`. |
| `--eventsize MB` | `1` | EJFAT event (batch) size in MB (`--bufsize-mb` in `e2sar-root`). |

**Stop gracefully:**

```bash
touch /tmp/stop-e2sar-loop-<lbid>   # e.g. /tmp/stop-e2sar-loop-1
```

The loop checks for this file after each `e2sar-root` run and exits cleanly
when it is present.  For an immediate kill, use `stop-gluex-sender.sh`.

**Notes:**

- Requires Podman and the `docker.io/ibaldin/e2sar-utils` image. The tag is pinned by
  `E2SAR_ROOT_VER` in the script (currently `0.1.3a14`), the same in
  `start-gluex-multidata-sender.sh`.
- Data volume is hard-coded to `/nvme/haidis/gluex/eta3pi_trees/data2017`
  inside the container (mounted from the host path in the script).
- A singleton file `/tmp/e2sar-loop-running-<lbid>` prevents two instances
  from running against the same LB simultaneously.
- `e2sar-root` uses the `sendmmsg` send optimization by default (one syscall
  per EJFAT event instead of one per frame).
- `--repeat` and `--numsocks` need image `0.1.3a12` or later; older images reject
  them as unknown options. Using `--repeat` together with `--parallel` needs
  `0.1.3a13` or later, because `0.1.3a12` rejects the combination. Keep
  `E2SAR_ROOT_VER` at a tag that supports them.
- From `0.1.3a13`, `e2sar-root` prints a `[Send] ... goodput ... Gbps` line every
  5 seconds, and its memory stays bounded by its in-flight limit (see the main
  README).
- Images built on E2SAR 0.4 refuse to open send sockets when the kernel caps
  the 3 MB send buffer (`Unable to open data socket: System socket buffer set
  too low`). On the sender host, check `sysctl net.core.wmem_max`. It must be
  at least 3145728, e.g. `sudo sysctl -w net.core.wmem_max=16777216`, and
  persisted in `/etc/sysctl.d/`. Receivers need the same for
  `net.core.rmem_max`.

---

## start-gluex-multidata-sender.sh

Like `start-gluex-sender.sh`, but drives several `(data-path, data-id)` feeds
from one invocation, either all at once or one after another. See
[`specs/multidata_scripts.md`](../specs/multidata_scripts.md) for the design.

**Usage:**

```bash
./start-gluex-multidata-sender.sh -f /path/a:1 [-f /path/b:2 ...] --at-once|--sequential \
    [--lbid 1|2] [--parallel P] [--repeat N] [--numsocks N] [--eventsize MB] [--mtu N] [--rate R]
```

| Option | Default | Description |
|--------|---------|-------------|
| `-f <path>:<dataid>` | — | Data directory and data ID for one feed (repeatable, at least one required). |
| `--at-once` / `--sequential` | — | Run all feeds concurrently, or one at a time in order (exactly one required). |
| `--lbid N` | `1` | Load balancer to use. `1` = production/stable, `2` = testing only. |
| `--parallel P` | `1` | Files read at a time within each feed (`e2sar-root --parallel`). |
| `--repeat N` | — | Send N copies of each feed under its own data ID (`e2sar-root --repeat`); each file is read once. Can be combined with `--parallel`. |
| `--numsocks N` | `max(4, P × N)` | Segmenter send sockets/threads per feed. Passed only when given. |
| `--eventsize MB` | `1` | EJFAT event (batch) size in MB. |
| `--mtu N` | `9000` | MTU in bytes. |
| `--rate R` | `-1.0` | Send rate in Gbps per feed (`-1.0` = unlimited). |

With `--at-once`, host load is roughly (#feeds) × P file readers and
(#feeds) × numsocks send threads.

Do **not** repeat the same data ID across `-f` feeds to multiply load: each
feed is a separate `e2sar-root` process whose event numbers start at 0, so
copies with the same data ID collide at the reassembler. Use `--repeat N`
instead.

**Stop gracefully:** `touch /tmp/stop-e2sar-multi-loop-<lbid>`.
**Stop urgently:** `./stop-gluex-multidata-sender.sh [--lbid 1|2]` (stops all
`e2sar-root-multi-<lbid>-*` containers).

---

## stop-gluex-sender.sh

Stops a sender loop started by `start-gluex-sender.sh`.

**Usage:**

```bash
./stop-gluex-sender.sh [--lbid 1|2]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--lbid N` | `1` | Which sender instance to stop (must match the `--lbid` used at start). |

The script:
1. Creates the stop-file so the loop exits after the current run.
2. Sends `SIGKILL` to the `start-gluex-sender.sh` process (PID stored in the
   singleton file).
3. Stops or kills the Podman container (`e2sar-root-<lbid>`).
4. Removes the singleton and stop files.

---

## start-gluex-receiver.sh

Runs a simple `e2sar-root --recv` worker in a Podman container, on the same LB
URIs and image as the sender scripts. It registers with the LB and receives
batches for **one** data ID. By default it only counts them. It runs in the
foreground until stopped. Use it to check that a sender's data actually arrives,
without the ERSAP pipeline.

**Usage:**

```bash
./start-gluex-receiver.sh [--lbid 1|2] [--dataid N] [--recv-ip IP] [--recv-port N] \
    [--save DIR] [-- extra e2sar-root options]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--lbid N` | `1` | Load balancer to use. `1` = production/stable, `2` = testing only. Must match the sender. |
| `--dataid N` | `1` | Data ID to accept; must match the sender (the sender scripts use `1`). Batches with any other data ID are counted as mismatches and dropped. |
| `--recv-ip IP` | auto | IP address to receive on. |
| `--recv-port N` | `19522` | UDP port to receive on. Give each receiver on the same host its own port. |
| `--save DIR` | — | Write every batch to `DIR/event_<num>.dat`. Without it the receiver runs with `--nosave` and only counts. Each file is one batch (`--eventsize` MB), so this fills disks fast. |
| `-- ...` | — | Everything after `--` is passed to `e2sar-root`, e.g. `-- --event-timeout 1000 --novalidate`, or receive tuning from 0.1.3a14: `-- --recv-threads 4 --recv-bufsize-mb 64 --recvmmsg`. |

For several data IDs (e.g. `start-gluex-multidata-sender.sh` feeds), run one
receiver per data ID, each with its own `--recv-port`.

**Stop:** Ctrl+C, or `./stop-gluex-receiver.sh` from another shell. Either way
the receiver gets `SIGINT`, prints its final statistics (batches received, batch
loss, lost-event list) and deregisters the worker from the LB.

**Notes:**

- Container name: `e2sar-recv-<lbid>-<dataid>-<port>`; Podman refuses to start a
  second receiver with the same LB, data ID and port.
- The container is started with `--stop-signal SIGINT`, so a plain
  `podman stop` also shuts it down cleanly. `e2sar-root` only deregisters
  from the LB on `SIGINT`.
- The receiving host needs `net.core.rmem_max >= 3145728`: E2SAR 0.4 refuses to
  open receive sockets with a smaller buffer.

---

## stop-gluex-receiver.sh

Stops receivers started by `start-gluex-receiver.sh`.

**Usage:**

```bash
./stop-gluex-receiver.sh [--lbid 1|2] [--dataid N] [--timeout SEC]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--lbid N` | `1` | LB whose receivers to stop. |
| `--dataid N` | all | Only stop receivers for this data ID. |
| `--timeout SEC` | `15` | How long to wait for a clean exit before killing the container. |

Sends `SIGINT` to every matching `e2sar-recv-<lbid>-…` container and waits for it
to exit. A receiver that hasn't exited after the timeout is killed. The script
says so and exits with status 1, because that worker may still be registered
with the LB.

---

## gluex-reader.py

Reads (x, y) event pairs produced by ERSAP from a POSIX shared-memory segment
and either saves them to a CSV file or accumulates per-axis histograms.
Emits the same log signals as SAGIPS so the HAIDIS monitor script works
unchanged.

**Usage:**

```bash
python gluex-reader.py \
    --shmem-name <NAME> \
    --sem-name <NAME> \
    --sem-ack-name <NAME> \
    (--save FILE | --histogram) \
    [OPTIONS]
```

**Required arguments:**

| Argument | Description |
|----------|-------------|
| `--shmem-name NAME` | POSIX shared memory segment name (e.g. `haidis_shmem`) |
| `--sem-name NAME` | Data-ready semaphore name (e.g. `haidis_sem`) |
| `--sem-ack-name NAME` | Acknowledgment semaphore name (e.g. `haidis_sem_ack`) |
| `--save FILE` or `--histogram` | Output mode — exactly one required |

**Optional arguments:**

| Option | Default | Description |
|--------|---------|-------------|
| `--shmem-size BYTES` | `10485760` (10 MB) | Shared memory segment size |
| `--iterations N` | run until `SIGTERM` | Stop after N batches and emit `HAIDIS TRAINING COMPLETE` |
| `--bins N` | `50` | Histogram bins per axis (`--histogram` only) |
| `--out-stats FILE` | — | Save histogram edges and counts as `.npz` (`--histogram` only) |
| `--plot FILE` | — | Save a two-panel histogram PNG (`--histogram` only) |
| `--flush-every N` | `10` | Re-save plot/stats every N batches; `0` = only on exit |
| `--filter-abs-max X` | — | Discard events where `abs(x) > X` or `abs(y) > X` |

**Examples:**

```bash
# Save raw pairs to CSV
python gluex-reader.py \
    --shmem-name haidis_shmem --sem-name haidis_sem \
    --sem-ack-name haidis_sem_ack \
    --save output.csv

# Accumulate histograms and save a plot every 20 batches
python gluex-reader.py \
    --shmem-name haidis_shmem --sem-name haidis_sem \
    --sem-ack-name haidis_sem_ack \
    --histogram --bins 100 --plot rates.png --flush-every 20

# Run for exactly 50 batches
python gluex-reader.py \
    --shmem-name haidis_shmem --sem-name haidis_sem \
    --sem-ack-name haidis_sem_ack \
    --histogram --iterations 50
```

**Dependencies:** `numpy`, `matplotlib`, `shmem_reader` (ERSAP Python binding).

---

## plot_rate.py

Plots instantaneous throughput (pairs/s) and cumulative pair counts from one
or more `gluex-reader.py` log files on a dual-y-axis chart.  Useful for
comparing runs with different `--bufsize` or `--parallel` settings.

**Usage:**

```bash
python plot_rate.py run1.log run2.log \
    [--label "batch=1MB" "batch=4MB"] \
    [--output out.png] \
    [--title "My comparison"]
```

| Option | Default | Description |
|--------|---------|-------------|
| `LOG ...` | — | One or more log files produced by `gluex-reader.py` |
| `--label LABEL` | filename stems | Series label; repeat once per log file |
| `--output FILE` | `rate_comparison.png` | Output PNG path |
| `--title TEXT` | `gluex-reader throughput comparison` | Chart title |

**Log format expected:**

Each log file must contain lines of the form emitted by `gluex-reader.py`:

```
Iteration N | R pairs/s | T total | elapsed=E.EEs | ts=U.UUU
```

**Example:**

```bash
# Compare two batch sizes
python plot_rate.py batch1mb.log batch4mb.log \
    --label "bufsize=1MB" "bufsize=4MB" \
    --output comparison.png
```

**Dependencies:** `matplotlib`.
