# Parameter sweep: maximum sending rate (ejfat-fs → LB → Perlmutter login node)

Date: 2026-12-03
Status: **approved 2026-12-03** (decisions below). Tooling T1–T3 done in `tests/lb_sweep/`,
tested against stubbed hosts. Waiting for host access to start T4.

## Goal

Find the `e2sar-root` sender settings that deliver the most GlueX data per second from one sender
host, **ejfat-fs**, through the EJFAT load balancer to a receiver, without losing batches. For
every limit we hit, find out which part is the bottleneck: reading ROOT files, the Segmenter send
pool, the sender NIC or CPU, the WAN/LB path, or the receiver.

The receiver starts as a single `e2sar-root --recv --nosave` process on one **Perlmutter login
node** (no Slurm). If the sweep shows that one receiver can't keep up (see "Escalation to Slurm"),
stop and switch to Slurm receivers before measuring further.

## Setup

| Role | Host | Software | Notes |
| --- | --- | --- | --- |
| Sender | ejfat-fs (SSH) | `podman`, image `docker.io/ibaldin/e2sar-utils:0.1.3a13` | GlueX 2017 corpus at `/nvme/haidis/gluex/eta3pi_trees/data2017` (`DATAVOL` in `scripts/start-gluex-sender.sh`) |
| Receiver | one Perlmutter login node (SSH) | `podman-hpc`, same image | Pinned to one node for the whole sweep (login15 to start): ssh to `perlmutter.nersc.gov`, then hop to `loginNN` inside NERSC (see "Reaching a pinned login node"); logs under `$SCRATCH/e2sar-sweep/` (not `/tmp`) |
| Load balancer | ESnet EJFAT LB | URI as in `scripts/start-gluex-sender.sh` | **LB 2 (testing)**; ours alone during the sweep |
| Driver | this laptop | bash + ssh, python3 for parsing | Runs each sweep point, collects logs into `tmp/sweep/<date>/` (untracked) |

The LB URI (it contains the instance token) is passed to the tools through an `EJFAT_URI`
environment variable read from a local untracked file. It is never written into committed files
or logs.

### Reaching a pinned login node (checked 2026-12-03)

- **Can't connect directly:** `loginNN.chn.perlmutter.nersc.gov` resolves to an internal
  address (login15 = 128.55.64.24), and ssh to it from outside NERSC hangs.
- **Front-end addresses aren't fixed:** each of the 15 `perlmutter.nersc.gov` addresses
  (128.55.126.0–14) lands on a different login node on each connection.
- **What works:** ssh to `perlmutter.nersc.gov`, then `-W loginNN:22` to the node's internal
  name. Inside NERSC, login-node-to-login-node ssh needs no extra keys. The connection uses
  `~/.ssh/nersc` with `IdentitiesOnly`, and `HostKeyAlias=loginNN.chn.perlmutter.nersc.gov`
  keeps one known_hosts entry for the node. With ControlMaster, the jump happens once per run.
  Four connections in a row all reached login15. In `sweep.conf` this is `RECV_HOST`,
  `RECV_SSH_OPTS` and `RECV_PROXY`.
- **login15 (read-only peek):** 244 CPUs, `net.core.rmem_max` = `wmem_max` = 2147483647 (far
  above the 3 MB E2SAR needs, so the planned blocker doesn't apply), `podman-hpc` at
  `/usr/bin/podman-hpc`, `$SCRATCH` = `/pscratch/sd/b/<user>`.

### What `e2sar-root` 0.1.3a13 gives us to measure

- **Sender:**
  - `[Send]` lines every `--report-interval` s: interval goodput, average goodput,
    `in flight k/K` and the send error count.
  - Final statistics: `Total batches submitted/sent`, `Total payload sent (MB)`,
    `Goodput (Gbps)`, `Estimated effective throughput`, `Send errors` and the last errno.
  - Banner: send sockets, optimizations, in-flight limit.
  - Child lines: `Batches read`.
- **Receiver:**
  - Progress line every 5 s: cumulative `Batches received`, `Total MB`, `DataID mismatches`.
  - On SIGINT: `Batches received`, `Average rate`, and the Reassembler counters
    (`Total packets`, `Batch success`, `Batch loss`, `Enqueue loss`, `Data errors`), plus the
    lost-batch list with the number of fragments received for each.
  - The receiver deregisters from the LB on SIGINT. Every receiver stop must use SIGINT.

## Parameters

| Parameter | Side | Values swept | Fixed at otherwise |
| --- | --- | --- | --- |
| `--parallel P` (files read at a time) | sender | 1, 2, 4, 8, 16 (≤ cores − 2) | from phase results |
| `--repeat N` (copies of each batch) | sender | 1, 2, 4, 8, 16, 32 | from phase results |
| `--numsocks S` (send threads) | sender | 4, 8, 16, 32, 64 | default `max(4, P × N)` |
| `--bufsize-mb B` (batch size) | sender | 1, 2, 5, 10 | 1 (as in the start scripts) |
| `--rate R` (Gbps) | sender | unlimited, plus ramps in phase 2 | unlimited (`-1`) |
| sendmmsg | sender | on, off (`--no-sendmmsg`) | on |
| `--max-inflight K` | sender | default, 2 × default | default |
| `--recv-threads T` | receiver | 1, 2, 4, 8 (16 if needed) | best from phase 2 |
| `--mtu` | sender | — | 9000 |
| `--event-timeout` | receiver | raised only if partial-fragment loss appears | 500 ms |
| `--dataid` | both | — | 1 |

A full factorial grid (~1,600 points) isn't practical. The sweep goes in phases: each phase varies
one or two parameters around the best result of the previous phase. A phase stops early when the
goodput gain from one step to the next is under 10% twice in a row.

## Measurement procedure (one sweep point)

`tests/lb_sweep/run_point.sh` (task T2) runs one point (usage in `tests/lb_sweep/README.md`):

1. **Clean state.** No `e2sar-*` containers or start-script loops on either host
   (`/tmp/e2sar-loop-running-*` and `/tmp/e2sar-multi-loop-running-*` absent on ejfat-fs).
   `lbadm --status` shows no registered workers. Record the load average on both hosts.
2. **Counters before.** Snapshot `/proc/net/snmp` (UDP line) on both hosts.
3. **Start the receiver** on the login node:
   `podman-hpc run --rm -d --network=host --stop-signal=SIGINT --stop-timeout=15 --name e2sar-sweep-recv <image> e2sar-root --recv -u $EJFAT_URI --withcp --dataid D --nosave --recv-threads T [--recv-ip IP]`,
   with its log saved to the run directory.
4. **Wait until it's ready.** The log shows `Reassembler started successfully`, `lbadm --status`
   lists the worker, and then wait another 3 s (about 2 LB epochs).
5. **Start the samplers** (`tests/lb_sweep/sample_host.sh`, 1 s) on both hosts. They record CPU
   (total and per CPU), NIC bytes, packets and drops, UDP counters, and per-thread CPU of every
   `e2sar-root` process. All of it comes from `/proc`. The reader children are separate
   processes, so their CPU can be told apart from the parent's send threads.
6. **Run the sender** on ejfat-fs in the foreground:
   `podman run --rm --network=host -v $DATAVOL:/data:ro <image> e2sar-root --gluex -s -t myTree -u $EJFAT_URI --withcp --mtu 9000 --dataid D --rate R --bufsize-mb B --parallel P --repeat N [--numsocks S] [--max-inflight K] [--no-sendmmsg] --report-interval 2 <file list>`.
7. **Drain.** After the sender exits, poll the receiver log until `Batches received` stops
   changing for 10 s, or reaches the sender's `Total batches sent`.
8. **Stop the receiver** with `podman-hpc stop e2sar-sweep-recv` (SIGINT), so it prints its final
   statistics. Check with `lbadm --status` that it deregistered.
9. **Collect.** Stop the samplers, snapshot the UDP counters again, and copy all logs to
   `tmp/sweep/<date>/<run-id>/`. Record the parameters in `params.env`.
10. **Parse.** `tests/lb_sweep/parse_runs.py` (task T3) appends one row to `results.csv`.

**Run size:** each run reads a fixed, sorted list of the first F files from the corpus. F is a
multiple of P, so every round is full. F is chosen so the run lasts 60–180 s at the expected rate
G: F ≈ (G × 120 s ÷ 8) ÷ (M × N), where M is the event data per file in GB (measured in phase 0;
0.277 GB for `030735`). Example: G = 4 Gbps, N = 4, M = 0.3 → F ≈ 50 files. For rate-limited
runs, aim for about 90 s.

### Metrics per run (`results.csv` columns)

| Metric | How it's computed |
| --- | --- |
| Sender steady goodput (Gbps) | Median of the `[Send]` interval goodput values, excluding the first and last two intervals (ramp-up and drain) |
| Sender average goodput (Gbps) | Final `Goodput (Gbps)` |
| Batches sent / received | Sender `Total batches sent`; receiver final `Batches received` |
| Loss | 1 − received ÷ sent, plus `Batch loss`, `Enqueue loss`, and the lost-batch list (fragments received) |
| Delivered goodput (Gbps) | Steady sender goodput × received ÷ sent |
| Sender CPU | Busy cores (from `/proc/stat`), split into the e2sar-root parent (send and pipe-reader threads) vs reader children (per-thread `/proc/<pid>/task/*/stat`) |
| Sender NIC tx (Gbps) | Interface byte delta per second, median over the steady window |
| In flight | Share of `[Send]` lines with `in flight` = K (send-bound) vs ≤ 1 (read-bound) |
| Receiver CPU | Busy cores, the receiver process's cores, and the busiest thread's % (per-thread `/proc` sampling) |
| Receiver NIC rx (Gbps) | Same as the sender, on the receiver interface |
| UDP errors | Deltas of `RcvbufErrors` and `InErrors` (receiver) and `SndbufErrors` (sender) |
| Data ID mismatches | Receiver final count. Must be 0, otherwise other traffic is on the LB |

### Reading the results: bottleneck signals

| Signal | Likely limit | Next knob |
| --- | --- | --- |
| `in flight` near 0, reader children at ~100% CPU each | Reading ROOT files | Raise P (or N, which costs no reads) |
| `in flight` pinned at K, send threads busy, cores left | Send pool | Raise S |
| `in flight` pinned at K, all sender cores busy | Sender CPU | Lower P, use N for more copies; try sendmmsg on/off |
| Sender NIC tx ≈ link speed | Sender NIC | Done on the send side |
| `Send errors` > 0 or `SndbufErrors` rising | Sender socket buffers or NIC queue | Lower S or rate; check `wmem_max` |
| Receiver `RcvbufErrors` rising, a receive thread at 100% | Receive threads | Raise T |
| `Enqueue loss` > 0 | Receiver's single consume loop in `e2sar-root` | Single-receiver limit (see escalation) |
| `Batch loss` with most fragments received, no receiver UDP errors | Loss in the WAN or LB path | Rate-limit; note it as a path limit |
| Receiver rx rate flat while sender goodput rises | Receiver node or its NIC | Escalation |

## Phases

### Phase 0: Pre-flight (no traffic)

- [ ] **ejfat-fs:**
  - Hardware: `hostname`, `lscpu` (cores, NUMA), `free -g`, `uptime`.
  - Network: the interface toward the LB data address (`ip route get <LB data IP>`), its MTU
    (must be 9000), and its link speed (`/sys/class/net/<if>/speed`).
  - `sysctl net.core.wmem_max` must be ≥ 3145728.
  - Image: `podman pull docker.io/ibaldin/e2sar-utils:0.1.3a13`.
  - Corpus: file count and total size in the data directory, plus the sorted file list.
  - Tools: whether `sysstat` (`mpstat`, `sar`, `pidstat`) is there. The samplers don't need it.
- [ ] **Login node:**
  - Hardware: `hostname` (pin this node for every session), cores, memory.
  - Per-user limits: the login node's per-user CPU and memory limits (cgroup
    `cpu.max`/`memory.max` for the user slice, and NERSC's login-node policy).
  - `sysctl net.core.rmem_max` must be ≥ 3145728. E2SAR 0.4 refuses to start below that.
    `e2sar-root` has no option to lower the 3 MB receive buffer, and login-node sysctls can't
    be changed, so if it is too low, **stop and report**.
  - Network: the data-facing interface and IP, and its link speed.
  - Image: `podman-hpc pull docker.io/ibaldin/e2sar-utils:0.1.3a13`.
  - Create the working directory `$SCRATCH/e2sar-sweep/`.
- [ ] **LB:** `lbadm --status` on the chosen LB. It must be valid, with no registered workers.
  Note the registered senders.
- [ ] **Read rate on ejfat-fs:** read-only `e2sar-root --gluex` on 2 files, cold and then warm.
  This gives the per-reader rate on this host (the Mac gave about 1.0–1.16 Gbps). Also record the
  event bytes per file (`Physics events read` × 152).
- [ ] **Warm the page cache:** read the largest file set the sweep will use (`cat files >
  /dev/null`), and check that it fits in free RAM. Otherwise runs will mix cold and warm reads.

### Phase 1: End-to-end smoke test

- [ ] P=1, N=1, B=1, T=1, `--rate 0.5`, 4 files. Pass: received = sent, `Batch loss` 0,
  `Data ID mismatches` 0, the worker deregistered afterwards. This also checks the tooling.
- [ ] The same with the rate unlimited: this is the single-reader baseline.

### Phase 2: Receiver capacity (is one login node enough?)

- [ ] **2a. Probe:** P=2, N=8, S default (16), B=1, unlimited rate, T=4. This gives an upper
  estimate of the sender's rate, G_probe, and shows whether the receiver keeps up at that rate.
- [ ] **2b. Rate ramp** for T ∈ {1, 4}: `--rate` 1, 1.5, 2, 3, 4.5, 7, 10, … up to G_probe
  (steps of ×1.5). Stop after two consecutive steps with loss > 0.01%. R_rx(T) is the highest
  rate with no loss.
- [ ] **2c.** If R_rx(4) < G_probe: try T = 8 (and 16) at the first rate that lost data.
- [ ] **Gate:** choose T* = the smallest T whose R_rx is at or above G_probe. If no T reaches
  it and the signals point at the receiver, go to **Escalation to Slurm**.

### Phase 3: Reader scaling

- [ ] N=1, B=1, S default, unlimited rate, T=T*: P ∈ {1, 2, 4, 8, 16}, capped at cores − 2.
  Expect goodput to grow linearly with P until the sender CPU or NIC runs out. Record Gbps per
  reader core.

### Phase 4: Copy fan-out

- [ ] P=1, B=1, S default (`max(4, N)`), unlimited rate: N ∈ {1, 2, 4, 8, 16, 32}. This measures
  the wire rate the sender can reach without extra reading. Mark N_knee, where goodput stops
  growing.

### Phase 5: Send threads

- [ ] P=1, N ∈ {N_knee, 2 × N_knee}: S ∈ {4, 8, 16, 32, 64}. This shows whether the default
  `max(4, P × N)` is too low or too high. It sets the S rule for phase 6.

### Phase 6: Combined grid

- [ ] P ∈ {1, 2, 4} × N ∈ {2, 4, 8, 16}, with S from phase 5. That is 12 runs. Skip any point
  whose expected rate is clearly above the NIC rate or R_rx(T*).

### Phase 7: Batch size

- [ ] Best config from phase 6, B ∈ {1, 2, 5, 10} MB. A larger B means fewer events per second
  and less overhead per event, but each lost fragment loses a larger batch. Watch `Batch loss`.

### Phase 8: Toggles

- [ ] At the best config: `--no-sendmmsg`, and `--max-inflight` at 2 × default (only if
  `in flight` stays at K).

### Phase 9: Confirmation

- [ ] The best config 3 times (report the mean and spread), plus one 10-minute run for
  stability.
- [ ] One run through `scripts/start-gluex-sender.sh` (or the multidata script) with the matching
  options, to check that the production script reaches the same rate. Stop it after one pass
  with its stop file.

**Estimated run count and time:** about 65 runs (phase 2 ≈ 20, phases 3–6 ≈ 33, the rest ≈ 12)
at about 3 min each, including receiver start and stop: 3–4 hours of traffic. Phases 0–2 can be a
separate session, so the escalation decision comes before the long sender sweep.

## The sweet spot: how it's chosen

1. Keep the runs with **delivered loss ≤ 0.01%** during the sweep, and **0 lost batches** in
   the phase 9 confirmation runs.
2. Among those, the maximum delivered goodput is G_max.
3. The **sweet spot** is the config within 5% of G_max that uses the fewest sender cores
   (then the least memory, then the lowest P × N). Report it with its Gbps per sender core
   and the limit that stops it going higher.
4. Recommended start-script settings (`--parallel`, `--repeat`, `--numsocks`, `--eventsize`)
   follow from it.

## Escalation to Slurm (single receiver not enough)

Stop the sender sweep and report when, at a rate the sender can produce:

- loss > 0.01% persists **and** raising T to 8 gains less than 10% R_rx, **or**
- receiver `RcvbufErrors` or `Enqueue loss` grow while the receiver threads are at 100% CPU,
  **or** the receiver hits its login-node per-user CPU or memory limit, **or**
- receiver rx Gbps stays flat while the sender's goodput rises.

Then propose a Slurm plan: several compute nodes, each running `e2sar-root --recv --nosave` with
the same data ID, so the LB spreads the load across workers. Re-run phase 2 against it before
continuing with phases 3–9.

## Safety and stop conditions

- Run only on the LB we agree on, and only while no one else is using it. If `DataID mismatches`
  is above 0, or `lbadm --status` shows other workers, pause.
- Always stop receivers with SIGINT (`podman-hpc stop` with `--stop-signal=SIGINT`), and check
  they deregistered. A dead worker that stays registered keeps getting LB slots, and that shows
  up as loss in later runs.
- The login node is shared. Keep the receiver running only during a run, and stay within the
  per-user limits. Abort a run if the node becomes unresponsive.
- If a host is misconfigured (sysctl, MTU, missing tools), stop and report with the fix. Don't
  work around it.
- Abort the sweep if sender `Send errors` grow quickly, or the LB reservation fails.

## Tasks

### T1. Host sampler: `tests/lb_sweep/sample_host.sh`

- [x] Every 1 s, from `/proc`:
  - Host counters: total and per-CPU busy jiffies, interface bytes, packets and drops, and UDP
    `InDatagrams`, `NoPorts`, `InErrors`, `OutDatagrams`, `RcvbufErrors`, `SndbufErrors`.
  - Per-thread `utime`/`stime` of `e2sar-root` processes, optionally only those owned by one
    uid (for the shared login node).
  - Bash only, no `sysstat`. Stopped with SIGTERM.
- [x] Tested in a Linux container (`ibaldin/e2sar-utils:0.1.3a13`), with a busy fake
  `e2sar-root` parent and child plus UDP traffic. The per-thread rows tell the parent from the
  child (`ppid`).

### T2. Sweep point runner: `tests/lb_sweep/run_point.sh`

- [x] The 10-step procedure. Options for every swept parameter, the file count, the run ID,
  the phase label, the drain quiet time, `--dry-run`, and `--conf`. Hosts, image, paths and
  interfaces come from `sweep.conf` (template: `sweep.conf.example`; git-ignored).
- [x] The LB URI is read from a local file and passed to each remote command on stdin. The
  containers get it with `-e EJFAT_URI`, so it never appears on a command line or in a log.
- [x] One SSH ControlMaster connection per host for the whole run. The receiver connection jumps
  through the Perlmutter round-robin to the pinned node (`RECV_PROXY`), so every command
  reaches that node. Per-host extra ssh options come from `RECV_SSH_OPTS` and
  `SENDER_SSH_OPTS`.
- [x] The receiver log is captured with `podman-hpc logs -f` into `$SCRATCH`, because `--rm`
  deletes the container's log when it exits.
- [x] On any failure or Ctrl+C: stop the receiver with SIGINT, kill the samplers, remove the
  sender container, and write `failure.txt`. The runner refuses to start if an `e2sar`
  container, a start-script loop, or a registered LB worker is already present.
- [x] Tested with stub `ssh`/`podman`/`podman-hpc` that simulate both hosts:
  - a normal run
  - refusal when a worker is already registered
  - a sender that fails (corpus too small): the receiver is still stopped and deregistered
  - refusal when the run directory exists
  - bad arguments
  - no token in any log or remote command line

### T3. Parser: `tests/lb_sweep/parse_runs.py`

- [x] Run directory → one `results.csv` row:
  - All the metrics above, from the logs and the samples.
  - `status` (`ok`/`loss`/`incomplete`/`failed`).
  - `limit_hint`, a mechanical reading of the bottleneck table.
- [x] `--append` (re-parsing replaces a run's row), `--show` and `--table` (markdown, per
  phase).

### T4. Execute

- [ ] Phases 0–2. Report: per-reader rate on ejfat-fs, G_probe, R_rx(T), T*, and the
  escalation decision.
- [ ] Phases 3–9 (if no escalation). Record the results tables and the sweet spot here.
- [ ] Update `scripts/README.md` and the start-script defaults with the recommended settings, if
  they change (needs a follow-up approval).

## Decisions (user, 2026-12-03)

1. **LB:** LB 2 (testing), ours alone for the sweep window.
2. **Data ID:** 1.
3. **Loss threshold:** ≤ 0.01% during the sweep, 0 lost batches in the confirmation runs.
4. **NERSC working directory:** `$SCRATCH/e2sar-sweep/`.
5. **ejfat-fs:** not shared during the sweep. Corpus: `/nvme/haidis/gluex/eta3pi_trees/data2017`.
6. **Traffic volume:** running near the NIC line rate on the ESnet path is OK. Approaching the line
   rate is the stretch goal.
7. **Tooling:** commit it under `tests/lb_sweep/`.

## Findings during execution

### Phase 0 (2026-12-03)
- **ejfat-fs:**
  - Hardware: 2× EPYC 7763 (128 cores, 2 NUMA nodes, fixed 2.45 GHz, no boost), 1 TB RAM.
  - NIC: `enp1s0f1np1` mlx5, 100 GbE, MTU 9000, NUMA node 0, route to the LB data address.
  - `wmem_max` 128 MB. Login shell tcsh. `/tmp` is mounted **noexec**, so samplers run as
    `bash sample_host.sh`.
  - Corpus: 350 files, 148 GB. The image digest matches the registry (`e36f7a7e…`).
- **One reader on ejfat-fs: about 0.35 Gbps.** The same GlueX file `030735` (identical
  sha256) reads in 6.0 s here versus 2.4 s on the Mac. Repeated reads aren't faster, so it's
  CPU-bound. Even 16 readers give at most about 5.6 Gbps; `--repeat` is the lever.
- **Receiver: login26.**
  - login15's `/images` (podman-hpc local storage) was 100% full, so podman-hpc failed. Across
    13 login nodes, usage ranged from 57% to 99%.
  - login26: 244 CPUs, but the per-user cgroup caps it at **32 cores**. `rmem_max` is 2 GB.
    `hsnb0` (400 Gb, MTU 9000) is on the route to the LB.
  - The image was pulled there and moved to `$SCRATCH`.
  - podman-hpc needs `--` between the image and the command, otherwise it parses the
    command's options as its own.
- **LB 2 (lb/334):** valid until 2027-02-24, no workers. ejfat-fs (129.57.177.19) is a
  registered sender. The control-plane certificate is InCommon RSA Server CA 2 /
  USERTrust (not eMudhra) and verifies from login26.
- **Tooling fixes:**
  - Remote commands are sent base64-encoded to `bash`, because tcsh can't parse bash quoting.
  - Short ControlPath (`/tmp/e2s.*`): macOS `$TMPDIR` made the socket path too long.
  - The sender uses the user's own ssh config (ProxyJump `login.jlab.org` plus a shared
    ControlMaster), because ejfat-fs accepts only passwords. The receiver jump retries the
    connection.
  - The `mapfile` bash-4 feature was replaced so the simulated hosts (bash 3.2) still work.

### E2SAR receive thread spins (upstream bug)

`Reassembler::RecvThreadState::_threadBody()` (`src/e2sarDPReassembler.cpp`, in rc1 and
`main` 71de1c2) calls `select(..., &sleep_tv)` with a `timeval` member that is set once, in
the constructor (10 ms). Linux decrements the timeout in place, so after the first timeout
`sleep_tv` is 0 and `select()` returns immediately from then on. The receive thread then
busy-polls.

Phase 1: one receive thread at 99% CPU (30% user, 67% sys) for the whole run, at only
about 5k packets/s (0.37 Gbps). CPU% of receive threads is therefore no signal of receiver
load. Use loss, `RcvbufErrors` and `Enqueue loss` instead.

Fix: reset `sleep_tv` before each `select()` (or use a local `timeval`). This isn't a
blocker for the sweep, but it costs one core per receive thread. Report it upstream.

### E2SAR Segmenter dispatcher also spins (upstream)

`Segmenter::SendThreadState::_threadBody()` loops `while(!threadsStop) { while(eventQueue.pop(item)) {...} }`
with no wait when the queue is empty (the condition-variable wait is commented out). The
dispatcher therefore uses one full core (99% user) whenever the sender is up, even at
0.37 Gbps. In the sender's per-thread CPU it shows as a parent thread at 100%. Subtract it
when you compare sender CPU between runs; it doesn't grow with load.

### Phase 1 (2026-12-03): smoke test and single-reader baseline

| Run | Rate | Files | Batches sent / received | Loss | Steady goodput | Sender tx | Receiver rx | Sender CPU (cores) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `p1-smoke-r0.5` | 0.5 Gbps | 4 (2.1 GB) | 925 / 925 | 0 | 0.37 Gbps | n/a (sampler didn't run) | 0.45 Gbps | n/a |
| `p1-base-unl` | unlimited | 4 | 925 / 925 | 0 | 0.365 Gbps | 0.39 Gbps | 0.44 Gbps | 2.3: 1.0 dispatcher spin, about 1 reader at 96–98%, rest send threads |

- **The path works end to end:**
  - LB 2 delivered every batch to login26.
  - `Batch loss` 0, `Enqueue loss` 0, `DataID mismatches` 0, no UDP buffer errors on
    either side.
  - The worker deregistered after each run.
- **Single-reader baseline, about 0.37 Gbps.** It equals the read rate measured in phase 0,
  and `in flight` stayed at 0–1 of 8 throughout. So the rate limit of 0.5 never applied: the
  reader is the limit. (`rcv_rx` is higher than goodput because it counts LB/RE/UDP/IP
  headers and the 1 s window edges.)
- The sender sampler didn't run in the smoke run (noexec `/tmp`). Fixed before the baseline.

### Phase 2 (2026-12-03): receiver capacity

All runs: P=2, N=8 (16 send sockets, K=4), B=1 MB, MTU 9000, data ID 1, LB 2 → login26.

| Run | Rate cap | T | Sent | Received | Loss | Steady goodput | Receiver rx | Receiver pkts/s | Receiver `RcvbufErrors` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `p2a-probe-P2N8-T4` | none | 4 | 26,912 | 24,293 | **9.7%** | 4.35 | 4.52 (median), 6.5 (peak) | 85.5k peak | 75,988 (every second) |
| `p2b-T1-r1` | 1 | 1 | 12,888 | 12,888 | 0 | 1.00 | 1.07 | 15.9k | 0 |
| `p2b-T1-r1.5` | 1.5 | 1 | 17,352 | 17,351 | 0.006% | 1.50 | 1.57 | 20.9k | 4 |
| `p2b-T1-r2` | 2 | 1 | 23,368 | 23,368 | 0 | 2.00 | 2.08 | 27.5k | 0 |
| `p2b-T1-r3` | 3 | 1 | 35,544 | 35,532 | **0.034%** | 3.00 | 3.08 | 43.7k | 277 |
| `p2b-T1-r4.5` | 4.5 | 1 | 51,624 | 51,612 | **0.023%** | 3.91 | 4.48 | 57.3k | 469 |
| `p2b-T4-r1` | 1 | 4 | 12,888 | 12,888 | 0 | 1.00 | 1.07 | 16.5k | 0 |
| `p2b-T4-r1.5` | 1.5 | 4 | 17,352 | 17,351 | 0.006% | 1.50 | 1.57 | 22.9k | 0 |
| `p2b-T4-r2` | 2 | 4 | 23,368 | 23,368 | 0 | 2.00 | 2.08 | 30.3k | 0 |
| `p2b-T4-r3` | 3 | 4 | 35,544 | 35,544 | 0 | 3.00 | 3.07 | 43.6k | 0 |
| `p2b-T4-r4.5` | 4.5 | 4 | 51,624 | 51,624 | **0** | 4.01 | 4.51 | 57.9k | 0 |
| `p2c-probe-P2N8-T8` | none | 8 | 26,912 | 26,554 | **1.3%** | 4.37 | 4.85 (median), 6.4 (peak) | 88.9k peak | 30 of 35 s had drops (max 1,161/s) |

Rates in Gbps. Goodput counts payload only; receiver rx is NIC bytes, including headers.

**Reading the results**
- **R_rx(1) ≈ 2 Gbps** (no loss at 2; 0.03% at 3 and 4.5, all from socket-buffer
  drops). **R_rx(4) ≥ 4.5 Gbps cap** (0 loss, 0 drops at a steady 4.5 Gbps wire rate).
- The one 1.5 Gbps loss in each series (1 batch) had all 115–116 fragments
  received, so it was a reassembly timing loss, not a drop. It's below the 0.01% threshold.
- **The unlimited probes lose data because of bursts, not average rate.** With the cap,
  the sender's 1 s wire rate is flat (4.53 median, 4.55 max Gbps), and 4 receive threads take
  it with no drops. Without the cap, the sender bursts to 6.4–6.6 Gbps (about 85–89k packets/s)
  for seconds at a time. That overruns the 3 MB per-socket receive buffers: drops occur in
  every second at T=4 and in most seconds at T=8. The average rate is about the same
  (4.3–4.4 Gbps). The bursts come from P=2 readers feeding 16 send threads with no pacing.
  The phase-0 read rate (0.35 Gbps per reader × 2 × 8 copies ≈ 5.6 Gbps) matches the bursts.
- **T=8 reduces the loss but doesn't remove it:** 9.7% → 1.3% at the same offered load.
  E2SAR's receive threads busy-poll (see "receive thread spins"), and the 3 MB per-socket
  buffers can't be enlarged from `e2sar-root`, so more threads are a weak lever. One
  receiver on login26 is **not** limited by its CPU: about 4 cores for the receiver, and
  the per-user cap is 32.
- In capped runs, the goodput lines alternate between about 3.0 and 4.5 Gbps per 2 s interval.
  The rate limiter paces per event, so these are reporting-window effects. The sender NIC
  rate is steady.

**Gate decision.** G_probe ≈ 4.4 Gbps average (6.5 Gbps bursts). R_rx(4) ≥ 4.5 Gbps when
paced, but no T we tried absorbs the unpaced bursts. Under the escalation rule (T 4 → 8 gains
some, but loss stays > 0.01% at a rate the sender can produce), this would **escalate to
Slurm**. However, the loss comes from bursts into fixed 3 MB socket buffers while the CPU sits
idle, which points at receiver settings rather than one node's capacity. See the decision
request to the user below.

### Phase 2d plan (user chose "fix the receiver first", 2026-12-03)

`e2sar-root` 0.1.3a14 adds three receiver options:
- `--recv-bufsize-mb N`: SO_RCVBUF per port, checked against `net.core.rmem_max` before
  LB registration.
- `--recvmmsg`: E2SAR batched receive.
- `--recv-batch N`: packets per `recvmmsg` call.

Phase 2d repeats the unpaced probe (P=2, N=8, 16 files, unlimited rate) on login26 with:

| Run | T | `--recv-bufsize-mb` | `--recvmmsg` | Tests |
| --- | --- | --- | --- | --- |
| `p2d-T4-b64` | 4 | 64 | no | buffer alone |
| `p2d-T4-b64-mm` | 4 | 64 | yes | buffer + batched receive |
| `p2d-T4-b256-mm` | 4 | 256 | yes | larger buffer, only if `p2d-T4-b64-mm` still loses |
| `p2d-T8-b64-mm` | 8 | 64 | yes | more threads, only if needed |

Pass: loss ≤ 0.01% and no `RcvbufErrors` growth. If the buffer + recvmmsg runs pass, phase 2's
gate becomes "one login node is enough", with those receiver options as the default for phases
3–9 (via `RECV_EXTRA_OPTS` in `sweep.conf`). Otherwise, escalate to Slurm.

### Phase 2d results (2026-12-03, image 0.1.3a14)

Same unpaced load as phase 2a: P=2, N=8, 16 files, no rate cap, about 4.4 Gbps average,
bursts to 6.5 Gbps / 89k packets/s.

| Run | T | Buffer | recvmmsg | Sent / received | Loss | Receiver `RcvbufErrors` | Steady goodput | Receive threads (user/sys %) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `p2a-probe-P2N8-T4` (phase 2) | 4 | 3 MB | no | 26,912 / 24,293 | 9.7% | 75,988 | 4.35 | about 32/67 each |
| `p2c-probe-P2N8-T8` (phase 2) | 8 | 3 MB | no | 26,912 / 26,554 | 1.3% | 9,633 | 4.37 | — |
| `p2d-T4-b64` | 4 | 64 MB | no | 26,912 / 26,912 | **0** | **0** | 4.25 | 31/68 each |
| `p2d-T4-b64-mm` | 4 | 64 MB | yes (100) | 26,912 / 26,912 | **0** | **0** | 4.35 | 31/68 each |

- **The 64 MB socket buffer alone removes the loss.** The bursts are the same as in phase 2a
  (6.46 Gbps / 89.5k pkt/s peak), and there were 0 drops in all 36 seconds.
- **recvmmsg made no measurable difference** at this load. Loss and CPU are the same,
  because the receive threads spin regardless (E2SAR `select()` timeout bug).
  It does no harm, so it stays on as the receiver default.
- `p2d-T4-b256-mm` and `p2d-T8-b64-mm` are not needed: the first combination passed.

**Gate decision (revised):** one login node (login26, T=4, `--recv-bufsize-mb 64 --recvmmsg`)
receives everything this sender produced so far, unpaced, with no loss. No escalation to Slurm.
Phases 3–9 use these receiver settings (`RECV_EXTRA_OPTS="--recv-bufsize-mb 64 --recvmmsg"`,
T=4). Watch `RcvbufErrors` and receiver rx as the sender rate rises. If loss reappears above
about 6.5 Gbps bursts, re-check with T=8 or a bigger buffer before escalating.

**Production note:** receivers fed by an unpaced sender should run with a larger
`--recv-bufsize-mb` (64 here). The `start-gluex-receiver.sh` script passes it after `--`.

### Phase 3 results (2026-12-03): reader scaling

N=1, unlimited rate, B=1 MB, T=4 with `--recv-bufsize-mb 64 --recvmmsg`. Runs shortened to
about 45 s of expected data (steady-state measurement, agreed with the user). The ZFS ARC on
ejfat-fs (541 GB) holds the whole corpus (148 GB on disk), so all reads were warm.

| Run | P | Files | Sent = received | Loss | Steady goodput | Sender tx | Sender CPU (cores) | Reader cores (median / max) | `in flight` ≤ 1 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `p3-P1` | 1 | 10 | 2,048 | 0 | 0.38 | 0.39 | 2.3 | 1.0 / 1.0 | 100% |
| `p3-P2` | 2 | 24 | 4,443 | 0 | 0.53 | 0.56 | 2.9 | 1.0 / 2.0 | 97% |
| `p3-P4` | 4 | 44 | 8,258 | 0 | 0.94 | 0.95 | 4.0 | 2.0 / 3.9 | 94% |
| `p3-P8` | 8 | 104 | 17,039 | 0 | 1.62 | 1.81 | 6.4 | 4.0 / 7.8 | 90% |
| `p3-P16` | 16 | 192 | 31,921 | 0 | 3.67 | 3.68 | 11.7 | 7.9 / 14.3 | 70% |

Rates in Gbps. There was no loss and no buffer error anywhere (one stray `RcvbufErrors` at P=4).

**Finding: the round scheduling wastes about half of the readers.**
- `e2sar-root --parallel P` forks P readers, waits for all P to finish, then forks the next P
  (`bin/e2sar_root.cpp`, the rounds loop). Corpus files differ in size by up to 4× (206–885 MB in
  the first 8 files), so each round lasts as long as its largest file. Readers that finish
  early sit idle.
- In the samples, P readers are alive at all times, but the median reader CPU is only P/2
  cores. For example, in `p3-P4` round 1 the four readers used 98%, 64%, 56% and 38% of the
  round's 6.4 s.
- A model using the actual file sizes and a 0.36 Gbps per-reader rate reproduces the measured
  rates:

  | P | Model, rounds (as now) | Model, work queue | Measured |
  | --- | --- | --- | --- |
  | 2 | 0.55 | 0.68 | 0.53 |
  | 4 | 0.93 | 1.35 | 0.94 |
  | 8 | 1.71 | 2.73 | 1.62 |
  | 16 | 3.51 | 5.41 | 3.67 |

- Replacing the rounds with a **work queue** would give about +45% at P=4 and about +60% at P=8–16
  on this corpus, for the same CPU. A work queue starts the next file as soon as any reader is
  free, keeping at most P children alive.
- Otherwise, scaling is linear in useful reader-cores, at about 0.36 Gbps each. Sender CPU at
  P=16 is 11.7 cores (8 readers busy, 1 dispatcher spinning, the rest send threads) of 128.
  The 100 GbE NIC was at 3.7%.
- `in flight` stayed low (70–100% of samples at ≤ 1): reading limits the sender, not sending.

### Scheduling fix (0.1.3a15, commit d3ecf86)

The rounds of `--parallel` are replaced by a work queue: up to P files are in progress, and the
next file starts as soon as any reader finishes. Loopback tests passed (6 configurations,
including 5 files at P=2 and 7 files at P=3). Phase 3 is rerun with 0.1.3a15 as `p3b-P*` to
measure the gain against `p3-P*`.

### Phase 3b results (2026-12-03, 0.1.3a15 work queue)

Same setup as phase 3 (N=1, unlimited, T=4 with 64 MB + recvmmsg). File counts were sized
for the modelled rates (10, 22, 44, 104, 192 files; about 45 s each).

| P | Before (`p3`, rounds) | After (`p3b`, work queue) | Gain | Model (queue) | Loss | Sender CPU before → after (cores) |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 0.38 | 0.38 | — | 0.36 | 0 | 2.3 → 2.3 |
| 2 | 0.53 | **0.74** | +40% | 0.68 | 0 | 2.9 → 3.3 |
| 4 | 0.94 | **1.47** | +56% | 1.35 | 0 | 4.0 → 5.4 |
| 8 | 1.62 | **2.90** | +79% | 2.73 | 0 | 6.4 → 9.7 |
| 16 | 3.67 | **5.64** | +54% | 5.41 | 0 | 11.7 → 17.9 |

Rates are steady goodput in Gbps. There was no loss and no `RcvbufErrors` in any run.

- **The fix delivers the modelled gain:** measured rates are within about 5–10% of the
  work-queue model, and slightly above it (the model's 0.36 Gbps per reader is conservative).
- **Readers now stay busy:** at P=8, 98 reader processes ran, each at 96–97% CPU (median);
  before, it was about P/2.
- **Remaining gap from P × 0.36:**
  - The sampled busy-reader cores at P=8/16 are 4.7/9.1, short of 8/16.
  - The cause is short-lived readers on small files (median life 2.5 s, some under 1 s),
    plus a few hundred ms of fork/ROOT-open overhead per file.
  - The overhead matters less on bigger files.
- **Scaling is now about 0.35 Gbps per busy reader, linear through P=16.** The sender used 17.9
  of 128 cores at 5.6 Gbps. The 100 GbE NIC was at 5.6%. `in flight` was ≤ 1 for 72–100% of
  samples, so reading is still the limit, not sending.
- **The receiver kept up with no loss at 5.64 Gbps** (T=4, 64 MB buffers).

### Phase 4 results (2026-12-03): copy fan-out

P=1, 10 files (2.1 GB of event data read once), N copies, numsocks default `max(4, N)`, K=4,
unlimited rate. Receiver on login26: T=4, 64 MB buffers, recvmmsg.

| N | Send sockets | Sent | Received | Steady goodput | Sender tx | Receiver rx (pkts/s) | Sender CPU (cores) | Parent (send) cores |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 (`p3b-P1`) | 4 | 2,048 | 2,048 | 0.38 | 0.38 | 0.43 (6.6k) | 2.3 | 1.06 |
| 2 | 4 | 4,096 | 4,096 | 0.77 | 0.78 | 0.80 (12k) | 2.4 | 1.11 |
| 4 | 4 | 8,192 | 8,192 | 1.54 | 1.57 | 1.59 (22k) | 2.6 | 1.26 |
| 8 | 8 | 16,384 | 16,384 | 2.97 | 3.07 | 3.09 (43k) | 3.0 | 1.60 |
| 16 | 16 | 32,768 | 32,768 | 6.11 | 6.19 | 6.25 (85k) | 3.9 | 2.24 |
| 32 | 32 | 65,536 | 65,535 | **11.81** | 12.22 | 12.36 (166k) | 6.3 | 3.47 |

Rates in Gbps.

- **Rate grows linearly with N up to 32, still limited by the one reader.** Goodput = N × 0.37,
  `in flight` was ≤ 1 for 100% of samples, and the reader stayed at about 0.7 cores the whole
  way. The send side never limited, and N_knee was not reached by N=32.
- **The send side is cheap:** 12.2 Gbps on the wire for 3.5 parent cores (one of them the idle
  dispatcher spin) plus 0.7 reader cores, 6.3 cores in total, with no `Send errors` and no
  `SndbufErrors`. That's about 2 Gbps per send core.
- **One receiver handled 12.4 Gbps** (166k pkts/s, peak 12.9 Gbps / 179k pkts/s) with
  T=4 and 64 MB buffers. It lost 1 of 65,536 batches (0.0015%, under the 0.01% threshold).
  That batch arrived with 89 of about 115 fragments, while `RcvbufErrors`, NIC `rx_drop` and UDP
  `InErrors` were all 0 on both hosts. So the 26 missing fragments were lost **between the
  hosts** (the ESnet/LB path), not in either host. Receiver CPU was about 4 cores (4 spinning
  receive threads) of the 32-core cap.
- **Next:** extend the fan-out to N=64 (and 128) to find where the send side or receiver gives
  out. Phase 5 then varies send threads at that knee.

**N=64 (`p4-N64`): the receiver gives out first.**

| N | Send sockets | Sent | Received | Loss | Steady goodput | Sender tx | Receiver rx (pkts/s) | Receiver `RcvbufErrors` | Sender CPU (parent / reader) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 64 | 64 | 131,072 | 130,272 | **0.61%** | **24.42** | 24.9 | 24.8 (336k, peak 356k) | 49,078 (18 of 33 s) | 11.6 (7.7 / 0.64) |

- **The sender is still read-limited and healthy at 24.4 Gbps.** Goodput = 64 × 0.38, `in flight`
  ≤ 1 throughout, and there were no `Send errors`, `SndbufErrors` or `tx_drop`. 7.7 parent cores
  carried 24.9 Gbps (about 3.2 Gbps per core). The send side still hasn't saturated: N_knee is
  above 64 for the sender alone.
- **The receiver is the limit at about 24–25 Gbps / 340–350k pkts/s with T=4:**
  - Drops came in bursts, in 18 of 33 seconds, up to 10k/s. All 728 lost batches arrived
    partially (median 60 of about 115 fragments).
  - The 4 receive threads ran at about 23% user / 76% sys each. They are saturated (kernel time
    dominates), unlike the about 30/68 split at low rates, where they only spin.
  - Each thread carries about 85–90k pkts/s, which matches the 3 MB-buffer phase-2 ceiling
    per thread. The 64 MB buffer helps only with bursts, not the sustained rate.
- This hits the escalation rule (loss > 0.01% at a rate the sender can produce). Per the
  user's instruction, the sweep **stopped here for a decision**. N=128 was not run. The levers
  are T=8 (more receive threads and ports on login26: 4 of the 32-core cap are in use), or
  Slurm receivers.

**N=64 with T=8 (`p4-N64-T8`, user chose "try T=8 first"):**

| T | Sent | Received | Loss | Steady goodput | Receiver rx (median / max) | `RcvbufErrors` | Receiver cores | Receive threads (u/s %) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 4 (`p4-N64`) | 131,072 | 130,272 | 0.61% | 24.42 | 24.7 / 25.9 | 49,078 | 3.9 | about 23/76 each, saturated |
| 8 | 131,072 | 131,058 | **0.011%** | 22.81 | 23.5 / 25.4 | **0** | 8.1 | about 28/71 each |

- **T=8 removes the receiver bottleneck:** 0 `RcvbufErrors`, 0 UDP `InErrors`, 0 NIC drops at
  23.5 Gbps / 320k pkts/s. Receiver CPU is 8.1 of the 32-core cap.
- **The remaining 14 lost batches (0.011%) are path loss, not receiver loss.** They arrived
  partially (median 99 of about 115 fragments), with no drop counter rising on either host. It's
  the same signature as the single loss at N=32, at about the same rate per packet sent
  (1 in 65k batches at 12 Gbps; 14 in 131k at 23.5 Gbps). It sits right at the 0.01% threshold.
- Goodput is slightly lower (22.8 vs 24.4) only because of read-rate variance in this run.
  `in flight` was still ≤ 1, so it was read-limited.

**Loss threshold (user decision, 2026-12-03): 0.02%,** with loss attributed by `parse_runs.py`:
- `host_drops` sums the drop counters on both hosts: receiver `RcvbufErrors`/`InErrors`/`rx_drop`/
  `Enqueue loss`, sender `SndbufErrors`/`tx_drop`.
- `path_loss_batches` counts lost batches when `host_drops` is 0.
- Receiver health is judged by `host_drops`, not by the loss fraction.

**N=128 with T=16 (`p4-N128-T16`): about 45 Gbps from one reader; now the path loses packets.**

| N | T | Send sockets | Sent | Received | Batch loss | Steady goodput | Sender tx (pkts/s) | E2SAR packets sent → received (missing) | Host drops | Sender CPU (parent) | Receiver cores |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 32 | 4 | 32 | 65,536 | 65,535 | 0.0015% | 11.81 | 12.2 (165k) | 7,721,312 → 7,721,283 (29, 0.0004%) | 0 | 6.3 (3.5) | 4.1 |
| 64 | 8 | 64 | 131,072 | 131,058 | 0.011% | 22.81 | 23.5 (320k) | 15,442,624 → 15,442,252 (372, 0.002%) | 0 | 8.6 (5.2) | 8.1 |
| 128 | 16 | 128 | 262,144 | 260,650 | **0.57%** | **44.55** | 45.5 (629k) | 30,885,248 → 30,837,844 (**47,404, 0.15%**) | **0** | 19.1 (12.9) | 16.0 |

Packet counts are E2SAR's own: the sender's `Total UDP packets sent` and the receiver's
`Total packets`. An earlier version of this table used the hosts' general network counters,
which include unrelated traffic and overstated the loss at 12–24 Gbps (0.003–0.006%).

- **The sender delivered 45.5 Gbps on the wire from a single reader** (0.5 cores), with 12.9
  parent cores for 128 send threads, and no `Send errors`, `SndbufErrors` or `tx_drop`.
  `in flight` was ≤ 1 throughout, so it was still read-limited. E2SAR's 128-socket cap is
  reached, so N=128 is the end of the fan-out with P=1.
- **The receiver (T=16, 64 MB, recvmmsg) took 46 Gbps / 631k pkts/s with zero host drops**:
  no `RcvbufErrors`, `InErrors` or `rx_drop`, and no `Enqueue loss`. It used 16 cores of the 32-core cap.
- **The path carried 45 Gbps, with packet loss rising with rate.** 0.15% of packets never
  reached login26, against 0.0004–0.002% at 12–24 Gbps. Neither host's counters account for
  them, so they were dropped between the hosts (ESnet path, LB FPGA, or the NERSC ingress). The
  other 99.85% arrived, and 44.3 Gbps of complete batches were delivered.
  - Each lost batch was missing about 30 of its ~117 packets, so 0.15% packet loss becomes
    0.57% batch loss. That clustering suggests short bursts of drops rather than random single
    losses (an inference).
  - The losses are spread evenly over the run (117–206 per 10% of the run), so this is sustained,
    not a start-up burst.
- **24 Gbps of goodput (N=64, T=8: 0.011% batch loss) is the highest rate measured within the
  0.02% threshold, not the path's capacity.** The sender, the receiver and the path all carried
  45 Gbps. Only the loss rate rises. No runs were made between 24 and 45 Gbps, so where loss
  crosses 0.02% is unknown; a run at N=96 (about 34 Gbps, T=12) would narrow it.
- **Where the packets are lost is not settled.** The user pointed to E2SAR
  [#207](https://github.com/JeffersonLab/E2SAR/issues/207) (duplicate fragments in the
  Reassembler); [#203](https://github.com/JeffersonLab/E2SAR/issues/203) (hidden `ENOBUFS` send
  drops) is also relevant.
  - **Against #207:** the receiver got *fewer* datagrams than were sent, by exactly the fragments
    missing from the lost batches, and no lost batch reported 118 or more fragments.
  - **Against #203** (the user's preferred explanation), using the issue's own test:
    - Δ`SndbufErrors` is 0 in every run, and 0 since boot (48 days).
    - E2SAR's sent count ≈ Δ`OutDatagrams`, and NIC `tx_packets` matches.
    - qdisc `dropped 0`; NIC `tx_queue_dropped`, `tx_discards_phy` and `tx_errors_phy` are 0.
    - ejfat-fs **received** no pause frames (`rx_pause_ctrl_phy 0`), so the issue's trigger
      (a paused link) didn't occur. It did **send** 6,569 pause frames since boot, but that's
      inbound congestion, not sampled per run.
  - **Not excluded:** ejfat-fs's NIC shows link-level pause frames since boot (not sampled per
    run), and the receiver's Slingshot NIC counters weren't read.
  - Analysis in `docs/sending-rate-sweep-report.md` section 1.4.1.
- **Follow-up (`p4-N128-T16-nic2`), with per-second `ethtool -S` on ejfat-fs and on login26's
  Slingshot NICs:**
  - 95,701 packets missing (0.31%).
  - On the sender, E2SAR `msgCnt` = `OutDatagrams` = NIC `tx_packets_phy`, within other traffic.
    `SndbufErrors`, pause (rx and tx), `tx_queue_dropped`, `tx_discards_phy` and `tx_errors_phy`
    were all 0 during the run.
  - On the receiver, the Slingshot NICs recorded 32 `rx_pkt_drop_rmu_norsp` and 0 bad frames.
    The kernel and E2SAR showed no drops.
  - **#203 and #207 are ruled out; the loss is between the NICs** (ESnet path, LB 2, NERSC
    border or Slingshot fabric).
  - The loss varies between identical runs (0.15%, 0.18%, 0.31%), consistent with contention on
    a shared path.
  - Tooling note: `remote.sh <host> 'cmd'` runs ssh with `-n`, so a script piped in is lost.
    Pass scripts base64-encoded inside the command, or use `remote.sh <host> < script` with no
    command.

## Results

(To be filled in during T4.)
