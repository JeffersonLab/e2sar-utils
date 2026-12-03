# Sending-rate sweep: results and recommended settings

Date: 2026-12-03
Path: ejfat-fs (JLab sender) → ESnet EJFAT load balancer, LB 2 (`lb/334`) → one Perlmutter login
node (login26) as receiver.
Software: `e2sar-utils` images 0.1.3a13–0.1.3a15, all built on E2SAR 0.4.0rc1.
Plan and raw notes: [`specs/12-03-26-parameter-sweep-test.md`](../specs/12-03-26-parameter-sweep-test.md).
Tooling: [`tests/lb_sweep/`](../tests/lb_sweep/README.md).
Per-run data is in `tmp/sweep/`, which is untracked.

## Summary

- **One sender produced 45.5 Gbps on the wire** (44.6 Gbps of payload) from a single GlueX
  reader, sending each batch 128 times. It used 19 of ejfat-fs's 128 cores, with no send errors.
- **One receiver took 46 Gbps (631k packets/s) with zero host drops.** It needed 16 receive
  threads, a 64 MB socket buffer per port, and batched receive, on a login node limited to
  32 cores per user.
- **The full 45 Gbps was carried end to end, but packet loss rises with rate.**
  - At 45 Gbps, 99.69–99.85% of packets arrived (three runs), and 44.3 Gbps of complete batches
    were delivered in the first. The rest (0.15–0.31%) went missing; at 12–24 Gbps only
    0.0004–0.002% did.
  - Lost packets cluster within batches (about 30 of a batch's 118 packets each time), so
    0.15% packet loss became 0.57% batch loss.
  - **The loss happens in the network between the two hosts, not in either host or in the
    software** (section 1.4.1). An instrumented rerun showed every packet leaving ejfat-fs's NIC,
    and no drop counter on either host accounting for the missing ones. The loss varied between
    identical runs (0.15–0.31% of packets).
  - **24 Gbps is the highest rate measured within the 0.02% batch-loss threshold, not a
    capacity limit.** No runs were made between 24 and 45 Gbps, so where the loss crosses that
    threshold is unknown.
- **Two code fixes came out of the sweep:**
  - **Receive buffer (0.1.3a14):** the 3 MB default receive buffer overflowed on unpaced
    bursts and lost up to 9.7% of batches. A larger buffer removed the loss completely.
  - **Reader scheduling (0.1.3a15):** `--parallel` ran files in rounds and left about half the
    readers idle. A work queue gave +40–79% more data from the same readers.
- **Reading ROOT files limits the sender, not sending.** One reader on ejfat-fs yields about
  0.36 Gbps of event data. Reaching 24 Gbps therefore needs about 64 readers' worth of data:
  64 readers, or fewer readers with each batch sent several times (`--repeat`).

## 1. Results

Rates are in Gbps. **Goodput** is event payload actually sent, the steady-state median of the
sender's `[Send]` lines. **Wire** is NIC bytes, which include headers. **Loss** is batches sent
but not received.

### 1.1 Single reader, one copy (phase 1)

| Run | Rate cap | Files | Batches sent / received | Loss | Goodput |
| --- | --- | --- | --- | --- | --- |
| Smoke test | 0.5 | 4 | 925 / 925 | 0 | 0.37 |
| Baseline | none | 4 | 925 / 925 | 0 | 0.365 |

One reader on ejfat-fs produces **about 0.36 Gbps**. It is CPU-bound: EPYC 7763 at a fixed
2.45 GHz, with the files in memory. The same file reads 2.5× faster on an Apple M2 Max.

### 1.2 Receiver capacity (phase 2)

Sender: 2 readers, 8 copies each, 1 MB batches.

| Rate cap | 1 receive thread | 4 receive threads | 8 receive threads |
| --- | --- | --- | --- |
| 1 | 0 | 0 | — |
| 1.5 | 0.006% (1 batch) | 0.006% (1 batch) | — |
| 2 | 0 | 0 | — |
| 3 | 0.034% | 0 | — |
| 4.5 | 0.023% | **0** | — |
| none (4.4 average, 6.5 bursts), 3 MB buffer | — | **9.7%** | 1.3% |
| none, **64 MB buffer** | — | **0** | — |
| none, 64 MB buffer + recvmmsg | — | **0** | — |

All of the loss came from UDP receive-buffer overflows (`RcvbufErrors`) on the receiver. An
unpaced sender bursts at about 85–90k packets/s, which overruns E2SAR's 3 MB default buffer.
Raising it to 64 MB removed every drop. Batched receive (`recvmmsg`) made no measurable
difference at this rate.

### 1.3 Reader scaling (phase 3): files read at a time

Each batch is sent once, with no rate cap. Receiver: 4 threads, 64 MB buffer.

| Files read at a time | Before the fix (rounds) | After the fix (work queue) | Gain | Sender CPU after (cores) | Loss |
| --- | --- | --- | --- | --- | --- |
| 1 | 0.38 | 0.38 | — | 2.3 | 0 |
| 2 | 0.53 | 0.74 | +40% | 3.3 | 0 |
| 4 | 0.94 | 1.47 | +56% | 5.4 | 0 |
| 8 | 1.62 | 2.90 | +79% | 9.7 | 0 |
| 16 | 3.67 | **5.64** | +54% | 17.9 | 0 |

**Why rounds were slow:** with rounds, every group of files waited for its largest file, and the
corpus files differ in size by up to 4×. The work queue (0.1.3a15) starts the next file as soon
as any reader finishes.

**What limits it now:** each busy reader produces about 0.35 Gbps and runs at about 96% CPU.
The remaining gap from the ideal comes from small files and from the cost of starting each file.

### 1.4 Copy fan-out (phase 4): one reader, each batch sent N times

| Copies (N) | Send threads | Receive threads | Goodput | Wire, sender (packets/s) | Batches sent | Batch loss | Packets lost between hosts | Host drops | Sender CPU (send part) | Receiver CPU |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 4 | 4 | 0.38 | 0.38 (5k) | 2,048 | 0 | — | 0 | 2.3 (1.1) | 4.0 |
| 2 | 4 | 4 | 0.77 | 0.78 (10k) | 4,096 | 0 | — | 0 | 2.4 (1.1) | — |
| 4 | 4 | 4 | 1.54 | 1.57 (21k) | 8,192 | 0 | — | 0 | 2.6 (1.3) | — |
| 8 | 8 | 4 | 2.97 | 3.07 (41k) | 16,384 | 0 | — | 0 | 3.0 (1.6) | — |
| 16 | 16 | 4 | 6.11 | 6.19 (84k) | 32,768 | 0 | — | 0 | 3.9 (2.2) | — |
| 32 | 32 | 4 | 11.81 | 12.2 (165k) | 65,536 | 0.0015% | 0.0004% | 0 | 6.3 (3.5) | 4.1 |
| 64 | 64 | 4 | 24.42 | 24.9 (334k) | 131,072 | **0.61%** | — | **49,078** | 11.6 (7.7) | 3.9 (saturated) |
| 64 | 64 | **8** | 22.81 | 23.5 (320k) | 131,072 | **0.011%** | 0.002% | **0** | 8.6 (5.2) | 8.1 |
| 128 | 128 | **16** | **44.55** | **45.5 (629k)** | 262,144 | 0.57% | **0.15%** | **0** | 19.1 (12.9) | 16.0 |

- **Copies scale linearly:** each copy adds about 0.37 Gbps for almost no extra CPU (about
  3 Gbps per sending core). Sending never became the bottleneck; even at N=128 the sender
  was still waiting on the reader. 128 is E2SAR's maximum number of send threads, so N=128 is
  the end of the fan-out with one reader.
- **Each receive thread handles about 85–90k packets/s.** At 64 copies, 4 threads saturated
  (about 76% of their time in the kernel) and dropped packets. With 8 threads there were no
  drops at 23.5 Gbps, and with 16 threads none at 46 Gbps.
- **45 Gbps was carried end to end; packet loss rises with rate:**
  - At 45 Gbps, 47,404 of 30.9 million packets (0.15%) that E2SAR counted as sent were not
    counted by the receiver. The other 99.85% arrived, and 44.3 Gbps of complete batches were
    delivered.
  - At 12 and 24 Gbps only 29 and 372 packets went missing (0.0004% and 0.002%).
  - The losses were spread evenly through the run, and each lost batch was missing about 30 of
    its 118 packets. That clustering suggests short bursts of drops (for example, a queue
    overflowing briefly) rather than random single-packet loss. This is an inference.
  - An instrumented rerun located the loss between the two NICs (section 1.4.1).
- Packet counts in this table are E2SAR's own: the sender's `Total UDP packets sent` and the
  receiver's `Total packets`. The hosts' general network counters include other traffic and
  overstate the loss at low rates.

### 1.4.1 Where the missing packets went

Every lost batch was missing some of its packets: none arrived complete and was then lost. The
question is where those packets disappeared. Packet counts at each stage, from E2SAR's own
statistics and the hosts' counters (deltas over each run):

| Stage | 12 Gbps (N=32) | 24 Gbps (N=64, T=8) | 45 Gbps (N=128, T=16) |
| --- | --- | --- | --- |
| Sender: E2SAR packets sent | 7,721,312 | 15,442,624 | 30,885,248 |
| Sender: kernel UDP packets out (all UDP on the host) | 7,721,378 | 15,442,681 | 30,885,305 |
| Sender: kernel UDP send errors | 0 | 0 | 0 |
| Sender: NIC packets transmitted / dropped | 7,721,958 / 0 | 15,442,991 / 0 | 30,885,611 / 0 |
| Receiver: NIC packets dropped | 0 | 0 | 0 |
| Receiver: kernel UDP packets in (all UDP on the host) | 7,721,483 | 15,442,477 | 30,838,171 |
| Receiver: kernel UDP buffer / other errors | 0 / 0 | 0 / 0 | 0 / 0 |
| Receiver: E2SAR packets received | 7,721,283 | 15,442,252 | 30,837,844 |
| **Missing (E2SAR sent − E2SAR received)** | **29** | **372** | **47,404** |
| Packets missing from the batches the receiver reported as lost | 29 | 372 | 47,839 |

- **The sending host put every packet on the wire.** E2SAR's count, the kernel's UDP count and
  the NIC's transmit count agree (the small excess is other traffic), with no send errors.
- **The receiving host never saw the missing packets.** Its kernel's UDP count is short by the
  same amount, and none of its drop counters rose.
- **Every missing packet belongs to a lost batch.** The shortfall matches the packets missing
  from the lost batches, exactly at 12 and 24 Gbps and within 1% at 45 Gbps.

**Instrumented rerun (`p4-N128-T16-nic2`).** Same configuration as the 45 Gbps run, with every
NIC counter on both hosts sampled once a second (`tests/lb_sweep/nic_sampler.sh`):

| Stage | Packets |
| --- | --- |
| Sender: E2SAR packets sent | 30,885,248 |
| Sender: kernel UDP packets out / send errors | 30,885,302 / **0** |
| Sender NIC: put on the wire | 30,885,896 (includes about 600 other frames) |
| Sender NIC: flow-control pause frames received / sent; transmit drops, discards, errors | **0 / 0; 0, 0, 0** (no change during the run) |
| Receiver Slingshot NICs (hsn0 + hsn1): receive drops / bad frames | **32 / 0** |
| Receiver: kernel UDP packets in / buffer errors / other errors; NIC drops | 30,789,770 / **0 / 0; 0** |
| Receiver: E2SAR packets received | 30,789,547 |
| **Missing** | **95,701 (0.31%)**, in 2,533 incomplete batches (0.97%) |

- **Every packet left the sender.** The NIC's on-wire count matches E2SAR's count, and no pause,
  drop, discard or error counter moved during the run. Nothing downstream asked the sender to
  slow down.
- **The receiving NICs don't account for the loss.** login26's Slingshot interfaces recorded 32
  receive drops and no bad frames, against 95,701 missing packets.
  - Their total receive count can't narrow it further: login26 is a shared login node, and its
    other traffic on those interfaces varied between 2k and 33k frames/s during the idle parts of
    the run, more than the gap.
  - With a median background subtracted, most of the gap appears to be before the receiving
    NICs, but that estimate is too noisy to rely on.
- **The loss varies between identical runs:** 47,404 (0.15%), 54,713 (0.18%) and 95,701 (0.31%)
  packets at the same configuration. That's typical of contention on a shared network path.

**Conclusion:** the packets left ejfat-fs and never reached login26's Linux stack, and no
counter on either host records dropping them. The loss happens in the network between the two
NICs: the ESnet path, the load balancer (LB 2), NERSC's border, or the Slingshot fabric before
login26's interfaces. Host-side data can't separate those. Next steps:
- Ask ESnet for LB 2 data-plane drop counters, and NERSC for the gateway and fabric counters,
  for the run windows (2026-12-03, about 20:50–20:53 UTC and 22:00–22:03 UTC).
- Repeat at the same rate with receivers on compute nodes (Slurm) instead of a shared login
  node, to see whether the loss follows the login node's path.
- Find the rate where loss crosses 0.02% (one run at about 34 Gbps).

### 1.5 Highest measured rates

| Goal | Configuration | Goodput sent (delivered as complete batches) | Batch loss (packet loss) |
| --- | --- | --- | --- |
| Highest rate within the 0.02% loss threshold | 1 reader × 64 copies, 64 send threads, receiver with 8 threads and a 64 MB buffer | **22.8–24.4** (22.8) | 0.011% (0.002%) |
| Highest rate measured | 1 reader × 128 copies, 128 send threads, receiver with 16 threads and a 64 MB buffer | **44.6** (44.3) | 0.57% (0.15%) |
| One copy of the data, maximum | 16 readers × 1 copy | 5.6 (5.6) | 0 |

- **Loss threshold:** raised from 0.01% to 0.02% during the sweep (user decision), because about
  0.01% of batches are lost at 24 Gbps with no host drop counter rising (section 1.4.1).
- **Untested range:** no runs were made between 24 and 45 Gbps, so the rate at which the loss
  crosses 0.02% is unknown. One run at about 34 Gbps (96 copies, 12 receive threads) would
  narrow it down.
- **Whether 0.57% is acceptable** depends on the application: E2SAR discards a batch that is
  missing any packet.

### 1.6 Issues found

| Issue | Where | Effect | Status |
| --- | --- | --- | --- |
| 3 MB receive buffer overflows on unpaced bursts | E2SAR default `rcvSocketBufSize` | Up to 9.7% batch loss at about 4.4 Gbps | Fixed in e2sar-root 0.1.3a14 (`--recv-bufsize-mb`) |
| `--parallel` rounds left about half the readers idle | e2sar-root | 35–45% lower send rate | Fixed in 0.1.3a15 (work queue) |
| Receive thread busy-polls: the `select()` timeout is never reset | E2SAR Reassembler (0.3.2, 0.4.0rc1 and main) | Each receive thread uses a full core at any rate | Not fixed. Report upstream |
| Segmenter dispatcher busy-polls when its queue is empty | E2SAR Segmenter | One sender core at 100% while sending | Not fixed. Report upstream |
| Packet loss between sender and receiver rises with rate | In the network between the two hosts: ESnet path, LB 2, NERSC border or Slingshot fabric (section 1.4.1) | 0.002% of packets at 24 Gbps, 0.15–0.31% at 45 Gbps | Ask ESnet and NERSC for counters over the run windows |
| login15 `/images` was 100% full, so podman-hpc failed there | NERSC login node | Use another login node | Report to NERSC if it persists |

## 2. Does the pipeline need E2SAR 0.4.0rc1? (5–20 receiver nodes)

### 2.1 What the production pipeline runs

- **Receivers:** the HAIDIS Slurm job (`sbatch/haidis_slurm.sh`) runs ERSAP containers. Their
  default E2SAR image is `docker.io/ibaldin/e2sar:0.3.1`, and you believe it's 0.3.2.
  ERSAP receives through the Java bindings (`e2sar-java`, JNI). Those bindings expose the
  socket buffer (`rcvSocketBufSize`), the port range (`portRange`) and the number of receive
  threads, but **not** E2SAR 0.4's batched-receive setting (`rcvIovecSize`).
- **Sender:** the sender (`e2sar-root`) is already on 0.4.0rc1. The wire format is the same in
  both versions (identical LB and RE header versions), so a 0.4 sender works with 0.3.x
  receivers.

### 2.2 What 0.4.0rc1 changes on the receive side

| Change in 0.4.0rc1 | Effect on receive throughput |
| --- | --- |
| Batched receive (`recvmmsg`, many packets per system call) | Our sweep saw no measurable gain: loss and CPU were the same at 4.4 Gbps on one node, because receive threads busy-poll either way. At most a modest per-thread gain. |
| Socket-buffer size check (fails instead of silently getting less) | Doesn't change throughput, but prevents silently undersized buffers, which matters most for the setting we found. On 0.3.x a too-small kernel limit gives a smaller buffer without warning. |
| Port ranges in the EJFAT URI; `withLBHeader` removed; send-queue size configurable | Not throughput-related for receivers |
| Both versions still have the receive-thread busy-poll bug | No difference |

### 2.3 Answer

**Upgrading to 0.4.0rc1 is not what unlocks the maximum rate. The receive socket buffer is.**

- **Per-node load is low with 5–20 nodes.** The load balancer spreads events across workers.
  At 24 Gbps (the highest rate within the loss threshold), each node gets 4.8 Gbps with 5 nodes
  and 1.2 Gbps with 20. At 45 Gbps (the highest rate measured) it's 9 Gbps and 2.3 Gbps.
  - Our single node handled 46 Gbps with 16 threads.
  - 4 threads handled 4.4 Gbps unpaced, but only with a 64 MB buffer.
- **The danger is bursts, not average rate.** A fan-out sender sends in bursts. With E2SAR's
  3 MB default buffer, 4.4 Gbps of bursty traffic lost **9.7%** of batches on one node. Five
  nodes each seeing about 4.8 Gbps are in exactly that range.
- **What matters, by importance:**
  1. **Receive socket buffer, large and actually granted.** Set `rcvSocketBufSize` to 64 MB
     (it's settable from Java in 0.3.x) and make sure `net.core.rmem_max` allows it. On
     Perlmutter compute nodes this has to be checked. On 0.3.x a lower limit silently caps
     the buffer; 0.4 would fail loudly instead. **This alone decides whether the workers lose
     data at these rates.**
  2. **Receive threads per node:** enough so that per-node packets/s ÷ threads stays below
     about 85k. At 64 MB, 4 threads handle about 340k packets/s, roughly 24 Gbps per node.
     5–20 nodes at 4 threads each can take well over the 45 Gbps measured.
  3. **Upgrading to 0.4.0rc1:** recommended for correctness (the buffer check) and for being
     on the maintained line, but **not required for throughput**.
     - Batched receive would also need new e2sar-java bindings (`rcvIovecSize`) and an
       optimization-selection call.
     - It showed no gain in our runs.
     - The upgrade has breaking changes: URI format, `withLBHeader`, and a buffer check
       that fails on hosts with small socket limits.
- **How to confirm:** check 0.3.x receivers by watching UDP `RcvbufErrors` on each worker
  (`nstat -az UdpRcvbufErrors` or `/proc/net/snmp`) during a run. If it rises, the buffer is too
  small whatever the version is.
- **What limits the pipeline at the top rates is packet loss before the receivers, not the
  receivers themselves.** At 45 Gbps, 0.15% of packets (0.57% of batches) never reached the
  receiving host, whatever the receiver version or node count. It happens between the two
  NICs, in the network (section 1.4.1).

## 3. Recommended settings

### 3.1 Sender (`scripts/start-gluex-sender.sh`, `scripts/start-gluex-multidata-sender.sh`)

Both scripts use image 0.1.3a15, with MTU 9000, rate unlimited (`-1.0`) and data ID 1. Options:

| Option | Recommended | Why |
| --- | --- | --- |
| `--parallel P` | **16** (a range of 8–16 is fine) | Files read at a time. About 0.35 Gbps of real data per reader with the work queue. 16 readers use about 9 busy cores. |
| `--repeat N` | **64** with `--parallel 1` (measured), or **4** with `--parallel 16` (extrapolated) | Copies of each batch. Rate ≈ 0.36 × busy readers × N. Pick P × N for the target; stay at or below about 24 Gbps for loss within 0.02%. |
| `--numsocks S` | default (max(4, P × N), capped at 128) | Send threads. The default was always enough: at 64 send threads, 7.7 cores carried 24.9 Gbps, and sending never limited. |
| `--eventsize MB` | **1** (default) | Batch size. Not swept yet (phase 7). Smaller batches lose less data per dropped packet on a lossy path. |
| `--rate R` | `-1.0` (unlimited) for maximum throughput | With 64 MB receive buffers, unpaced bursts are absorbed. Use a cap only if receivers keep the 3 MB default. |

**Configurations by goal:**

| Goal | `--parallel` | `--repeat` | Expected goodput |
| --- | --- | --- | --- |
| Highest rate within 0.02% loss on this path | 1 | 64 | about 23–24 Gbps |
| Same rate with more distinct data in flight | 16 | 4 | about 22 Gbps (5.6 × 4; extrapolated, not measured) |
| One copy of the dataset, as fast as possible | 16 | — (1) | about 5.6 Gbps |
| Highest rate measured (loss above threshold) | 1 | 128 | about 44.6 Gbps sent, 44.3 delivered; 0.57% batch loss |

For example, `start-gluex-sender.sh --lbid 2 --parallel 16 --repeat 4`. In `--at-once` mode the
multidata sender runs one `e2sar-root` per feed, so divide P × N among the feeds. The total
across feeds is what the path sees.

#### Target rates with `start-gluex-multidata-sender.sh`

How it works:
- **One process per feed:** each `-f <path>:<dataid>` feed runs its own `e2sar-root` container,
  with the same `--parallel`, `--repeat` and `--numsocks` for every feed.
- **`--at-once`:** all feeds run concurrently, and the host sends the **sum** of the feed rates.
- **`--sequential`:** one feed at a time, so the host sends one feed's rate.

The rate of one feed is set by how many readers are busy and how many copies of each batch go
out. Measured on ejfat-fs with 1 MB batches:
- One reader: about 0.37 Gbps per copy (2 copies 0.77, 4 copies 1.54, 8 copies 2.97,
  16 copies 6.11, 32 copies 11.8, 64 copies 23–24, 128 copies 44.6 Gbps).
- 16 readers, one copy: 5.64 Gbps.

**Settings per target rate, all with `--at-once`:**

| Target total | Feeds (`-f`) | `--parallel` | `--repeat` | Expected total | Basis | Loss expected |
| --- | --- | --- | --- | --- | --- | --- |
| 1 Gbps | 1 | 4 | 1 | about 1.5 | measured (4 readers) | none |
| 5 Gbps | 1 | 16 | 1 | about 5.6 | measured (16 readers) | none |
| 10 Gbps | 1 | 1 | 27 | about 10 | interpolated (16–32 copies measured) | none expected |
| 15 Gbps | 1 | 1 | 41 | about 15 | interpolated (32–64 copies) | none expected |
| 20 Gbps | 1 | 1 | 55 | about 20 | interpolated (32–64 copies) | ⚠️ near the 0.02% threshold (0.011% at 23 Gbps) |
| 30 Gbps | 1 | 1 | 84 | about 30 | interpolated (64–128 copies); not measured | ⚠️ **expect loss**, likely 0.05–0.3% of batches |
| 40 Gbps | 1 | 1 | 115 | about 40 | interpolated (64–128 copies); not measured | ⚠️ **expect loss**, likely 0.3–1% of batches |

The same rates spread over several feeds (`--at-once`, `--parallel 1` per feed unless noted).
**Not measured:** these are extrapolated from the single-process runs. Several `e2sar-root`
processes on one host were not tested together.

| Target total | 2 feeds: `--repeat` per feed (expected total) | 4 feeds: `--repeat` per feed (expected total) |
| --- | --- | --- |
| 1 Gbps | 1 with `--parallel 2` (about 1.5) | 1 (about 1.5) |
| 5 Gbps | 7 (about 5.2) | 3 (about 4.6) or 4 (about 6.2) |
| 10 Gbps | 14 (about 10.7) | 7 (about 10.5) |
| 15 Gbps | 20 (about 15.1) | 10 (about 15.0) |
| 20 Gbps ⚠️ near threshold | 27 (about 20.1) | 14 (about 21.3) |
| 30 Gbps ⚠️ expect loss | 41 (about 30.3) | 20 (about 30.1) |
| 40 Gbps ⚠️ expect loss | 55 (about 40.6) | 27 (about 40.1) |

Example (20 Gbps over 2 feeds):

```bash
./start-gluex-multidata-sender.sh --lbid 2 --at-once \
    -f /nvme/haidis/gluex/eta3pi_trees/data2017:1 \
    -f /nvme/haidis/gluex/eta3pi_trees/data2018F:2 \
    --parallel 1 --repeat 27 --eventsize 1
```

Notes:
- **Loss figures:**
  - The 0.02% threshold is the loss level accepted in this sweep.
  - **At 30 and 40 Gbps** the losses are packets dropped in the network between the hosts. They
    were 0.15–0.31% of packets (0.57–0.97% of batches) in three runs at 45 Gbps, and 0.002% of
    packets at 23 Gbps. Nothing between those rates was measured, so the 30 and 40 Gbps
    estimates are rough.
  - The receivers must also be set up for the rate (section 3.3). Otherwise loss rises at the
    receivers as well.
- **`--numsocks`:** leave it at the default, max(4, P × N), capped at 128 per feed. Each feed
  must stay at or below 128 send threads, so `--parallel × --repeat` per feed ≤ 128.
- **Copies vs. distinct data:** the tables use one reader with many copies, because that's
  what was measured. For more distinct data per second, read more files at once and send fewer
  copies. For example, `--parallel 16 --repeat 2` should give about 11 Gbps, and
  `--parallel 16 --repeat 4` about 22 Gbps. These are extrapolated from 5.64 Gbps at
  `--parallel 16` and not measured. They use more sender CPU: about 9 reader cores at
  `--parallel 16`.
- **Several feeds:** each feed reads its own files, so N feeds give N times more distinct data
  for the same total rate. Each feed also adds one more data ID for the receivers to handle.
  GlueX data directories on ejfat-fs under `/nvme/haidis/gluex/eta3pi_trees/`: `data2017`
  (350 files), `data2018F` (427), `data2018S` (548), `data2018F_lowE` (48); `data2020` is empty.
  The `mc*` directories hold simulated events.
- **Feeds of different sizes:** with `--at-once` the script waits for every feed to finish its
  pass before starting the next one, so the total rate drops while the larger feeds finish.
  For the three GlueX corpora this is a large effect; see section 3.2.
- **Sender CPU** (ejfat-fs has 128 cores): about 5.5 cores at 10 Gbps, 9 at 20 Gbps and 17 at
  40 Gbps with one reader per feed. That's far below the host's limit.

### 3.2 Sending the three GlueX corpora (2017, 2018 fall, 2018 spring)

How to start the multidata sender for the three GlueX data corpora on ejfat-fs, for target rates
from 1 to 40 Gbps. Each corpus is one feed (`-f <directory>:<data ID>`), sent under its own data
ID. Choose Option A to send all three at the same time, or Option B to send them one after
another.

The three corpora:

| Feed | Directory | Files | Size on disk | Event data per pass (est.) |
| --- | --- | --- | --- | --- |
| `-f /nvme/haidis/gluex/eta3pi_trees/data2017:1` | data2017 | 350 | 148 GB | about 67 GB |
| `-f /nvme/haidis/gluex/eta3pi_trees/data2018F:2` | data2018F | 427 | 242 GB | about 109 GB |
| `-f /nvme/haidis/gluex/eta3pi_trees/data2018S:3` | data2018S | 548 | 331 GB | about 149 GB |

#### Before you start

- **Receivers:** set them up for the total rate first (section 3.3). Both options send three
  data IDs (1, 2, 3) to the same load balancer.
- **Loss (⚠️ rows):** at 30 and 40 Gbps some batches are lost in the network between the hosts.
  The 0.02% threshold is the loss level accepted in this sweep. Details are in section 1.4.1;
  the estimates for 30 and 40 Gbps are rough, because nothing between 24 and 45 Gbps was
  measured.
- **Extrapolated:** these rates are extrapolated from the measured single-process runs. Three
  `e2sar-root` processes running together (Option A) were not tested.
- **Load balancer:** the commands use the production load balancer (`--lbid 1`). The sweep was
  measured on the testing load balancer (LB 2), so rates and loss on LB 1 may differ.
- **Stopping:** `touch /tmp/stop-e2sar-multi-loop-1` ends the loop after the current pass;
  `./stop-gluex-multidata-sender.sh --lbid 1` stops it immediately.
- **Other rates and feeds:** for other combinations, see the general multidata tables in
  section 3.1.

#### Option A: all three at once (`--at-once`)

Three `e2sar-root` processes send at the same time, so the total is three times the per-feed
rate. The script applies the same `--parallel` and `--repeat` to every feed. Replace `<N>` with
the `--repeat` value for your target rate from the table.

```bash
./start-gluex-multidata-sender.sh --lbid 1 --at-once \
    -f /nvme/haidis/gluex/eta3pi_trees/data2017:1 \
    -f /nvme/haidis/gluex/eta3pi_trees/data2018F:2 \
    -f /nvme/haidis/gluex/eta3pi_trees/data2018S:3 \
    --parallel 1 --repeat <N>
```

| Target | `--parallel` | `--repeat` | Per feed | Total, all 3 running | Average over a pass | Loss expected |
| --- | --- | --- | --- | --- | --- | --- |
| 1 Gbps | 1 | 1 | 0.38 | 1.1 | 0.8 | none |
| 5 Gbps | 1 | 5 | 1.9 | 5.7 | 4.1 | none |
| 10 Gbps | 1 | 9 | 3.4 | 10.1 | 7.3 | none expected |
| 15 Gbps | 1 | 13 | 4.9 | 14.8 | 10.7 | none expected |
| 20 Gbps | 1 | 18 | 6.8 | 20.5 | 14.9 | ⚠️ near the 0.02% threshold |
| 30 Gbps | 1 | 27 | 10.0 | 30.1 | 21.8 | ⚠️ **expect loss**, roughly 0.05–0.3% of batches |
| 40 Gbps | 1 | 36 | 13.3 | 39.9 | 28.9 | ⚠️ **expect loss**, roughly 0.3–1% of batches |

> ⚠️ **The total rate drops during each pass.** The corpora differ in size, so with one reader
> per feed a pass of data2017 takes about 23 minutes, data2018F about 38, and data2018S about 52.
> `--at-once` waits for all three before starting the next pass:
> - 0–23 min: all three feeds run, at the full total rate.
> - 23–38 min: two feeds (data2018F, data2018S), at two thirds of it.
> - 38–52 min: data2018S alone, at one third.
>
> Averaged over a pass, the rate is about 73% of the full total ("Average over a pass" column).
> Then the cycle repeats. The loss in the ⚠️ rows applies while all three feeds run.

#### Option B: one corpus at a time (`--sequential`)

One `e2sar-root` process at a time, so the rate stays at the full target while each corpus is
sent, then moves to the next. Only one data ID is active at any moment. Replace `<P>` and `<N>`
with the `--parallel` and `--repeat` values for your target rate from the table.

```bash
./start-gluex-multidata-sender.sh --lbid 1 --sequential \
    -f /nvme/haidis/gluex/eta3pi_trees/data2017:1 \
    -f /nvme/haidis/gluex/eta3pi_trees/data2018F:2 \
    -f /nvme/haidis/gluex/eta3pi_trees/data2018S:3 \
    --parallel <P> --repeat <N>
```

| Target | `--parallel` | `--repeat` | Rate while sending | Time for all three corpora | Loss expected |
| --- | --- | --- | --- | --- | --- |
| 1 Gbps | 4 | 1 | about 1.5 | about 29 min | none |
| 5 Gbps | 16 | 1 | about 5.6 | about 8 min | none |
| 10 Gbps | 1 | 27 | about 10 | about 114 min | none expected |
| 15 Gbps | 1 | 41 | about 15 | about 114 min | none expected |
| 20 Gbps | 1 | 55 | about 20 | about 114 min | ⚠️ near the 0.02% threshold |
| 30 Gbps | 1 | 84 | about 30 | about 114 min | ⚠️ **expect loss**, roughly 0.05–0.3% of batches |
| 40 Gbps | 1 | 115 | about 40 | about 114 min | ⚠️ **expect loss**, roughly 0.3–1% of batches |

> The rate stays at the target for the whole cycle, apart from brief gaps (a few seconds) when
> one corpus finishes and the next `e2sar-root` starts. How long the cycle takes depends on how
> fast the data is read, not on the copies. With `--parallel 1` it's about 114 minutes for all
> three corpora; reading more files at once (`--parallel 16`) shortens it to about 8 minutes,
> but each copy then costs more CPU.

### 3.3 Receivers

**`e2sar-root --recv`** (`scripts/start-gluex-receiver.sh`, options after `--`), image 0.1.3a15:

| Option | Recommended | Why |
| --- | --- | --- |
| `--recv-bufsize-mb` | **64** | The 3 MB default overflowed on unpaced bursts (9.7% loss). 64 MB removed every drop. It must not exceed the node's `net.core.rmem_max`; e2sar-root checks this before registering. |
| `--recv-threads` | **ceil(expected packets/s ÷ 85k)**, at least 4. That's about 4 per 6 Gbps, 8 for 24 Gbps, 16 for 46 Gbps. | One thread per UDP port, about 85–90k packets/s each. A thread is about 1 core (busy-poll), so stay within the node's core limit (32 per user on login nodes). |
| `--recvmmsg` | on (optional) | Harmless; no measured gain. |
| `--nosave` | for counting-only tests | Writing batches to disk is a separate limit. |

For example: `start-gluex-receiver.sh --lbid 2 --dataid 1 -- --recv-threads 8 --recv-bufsize-mb 64 --recvmmsg`

**ERSAP/HAIDIS workers (E2SAR 0.3.x via e2sar-java)**, depending on the answer in section 2:

| Setting | Recommended | Notes |
| --- | --- | --- |
| `ReassemblerFlags.rcvSocketBufSize` | **64 MB (67108864)** | Settable in e2sar-java today. Most important single setting. |
| Receive threads (`numRecvThreads`) | **4 per node** for 5–20 nodes | Per-node load is 1.2–4.8 Gbps at 24 Gbps total and 2.3–9 Gbps at 45 Gbps (about 30–125k packets/s). 4 threads handle about 340k packets/s. Raise it if one node takes more than about 24 Gbps. |
| `net.core.rmem_max` on the compute nodes | **at least 64 MB** | Check it on Perlmutter compute nodes. On 0.3.x a lower limit silently caps the buffer. login26 has 2 GB. |
| Monitor | UDP `RcvbufErrors` per worker during runs | Rising means the buffer or the threads are too small. |
| E2SAR 0.4.0rc1 + recvmmsg | optional | Needs `rcvIovecSize` added to e2sar-java. Not required for throughput (section 2.3). |

## 4. Not covered yet

- **Phases 5–9 of the plan were not run:** send-thread sweep, combined grid, batch size,
  sendmmsg on/off, and the repeated confirmation runs. Batch size (phase 7) is the most relevant
  remaining one, because it trades per-batch overhead against data lost per dropped packet on
  the path.
- **The receiver was one login node, not ERSAP on compute nodes.** Per-node figures carry over,
  but ERSAP's own processing rate wasn't measured.
- **All runs used warm data** (the corpus was in ZFS ARC). Cold reads from NVMe weren't measured.
