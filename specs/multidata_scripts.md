# Multi-data GlueX Sender Scripts

## Overview

`start-gluex-multidata-sender.sh` and `stop-gluex-multidata-sender.sh` extend the single-sender
pair to drive multiple `(data-path, data-id)` feeds from one invocation. Two dispatch modes are
supported: **at-once** (all feeds run in parallel) and **sequential** (feeds run one at a time
in the order specified).

## Usage

### Start script

```
start-gluex-multidata-sender.sh \
  -f /path/to/data/1:1 \
  -f /path/to/data/2:2 \
  -f /path/to/data/3:3 \
  --at-once|--sequential \
  [--lbid 1|2]          # 1 = production (default), 2 = testing
  [--parallel P]         # files read at a time within each dataset, default 1
  [--repeat N]           # send every batch N times; each file read once (combines with --parallel)
  [--numsocks N]         # Segmenter send threads per feed, default max(4, P x N)
  [--eventsize MB]       # batch size in MB, default 1
  [--mtu N]              # default 9000
  [--rate R]             # send rate in Gbps, default -1.0 (unlimited)
```

- `-f` may be repeated any number of times; each value is `<path>:<dataid>`.
- `--at-once` and `--sequential` are mutually exclusive; exactly one is required.
- `--parallel` is always passed to `e2sar-root` (default 1), and `--repeat` is added when
  given (the two combine from image `0.1.3a13`). `--numsocks` is passed only when given.
- All other options have the same semantics as `start-gluex-sender.sh`.
- With `--at-once`, host load is roughly (#feeds) × P file readers and (#feeds) × numsocks
  send threads.
- To multiply load under a single data ID use `--repeat N`, not repeated `-f path:sameid`:
  separate feeds are separate `e2sar-root` processes whose event numbers all start at 0, so
  they collide on `(eventNum, dataId)` at the reassembler.

To stop gracefully: `touch /tmp/stop-e2sar-multi-loop-<lbid>`.  
For urgent shutdown: `./stop-gluex-multidata-sender.sh [--lbid 1|2]`.

### Stop script

```
stop-gluex-multidata-sender.sh [--lbid 1|2]   # default 1
```

## Internal Design

### Naming

| Resource | Pattern |
|---|---|
| Container name | `e2sar-root-multi-<lbid>-<index>` |
| Singleton file | `/tmp/e2sar-multi-loop-running-<lbid>` |
| Loop/stop file | `/tmp/stop-e2sar-multi-loop-<lbid>` |

Using the prefix `e2sar-root-multi` (vs `e2sar-root` for single-sender) ensures the two stop
scripts never interfere with each other.

Container index is the 0-based position of the `-f` argument, not the data ID, so duplicate
data IDs across feeds are safe.

### At-once mode

All feeds are launched in background within each loop iteration; the loop waits for all to
exit before checking the stop file and starting the next iteration.

### Sequential mode

Feeds run one at a time in order. The stop file is checked between each feed, so the script
exits cleanly without starting the next feed once a stop is requested.

### Stop script behaviour

1. `touch` the loop file.
2. `kill -9` the PID stored in the singleton file.
3. `podman ps --format '{{.Names}}'` filtered by `^e2sar-root-multi-<lbid>-` to discover all
   running containers for this LBID, then `podman stop --time 10` / `podman kill` each.
4. Remove singleton and loop files.
