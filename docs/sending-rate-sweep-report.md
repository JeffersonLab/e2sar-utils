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
  - **The loss happens between the two NICs, not in either host or in E2SAR** (section 1.4.1).
    An instrumented rerun showed every packet leaving ejfat-fs's NIC, with no pause or drop
    counter moving. The E2SAR issues #203 (hidden send drops) and #207 (duplicate fragments)
    were checked and ruled out as the cause. The loss varied between identical runs (0.15–0.31%
    of packets).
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

### 1.4.1 Where the missing packets went (open)

Counters at each stage, from the sampler (`/proc`) and from E2SAR's own statistics. All are
deltas over the run.

| Stage | 12 Gbps (N=32) | 24 Gbps (N=64, T=8) | 45 Gbps (N=128, T=16) |
| --- | --- | --- | --- |
| Sender: E2SAR `msgCnt` (packets it handed to `sendmsg`) | 7,721,312 | 15,442,624 | 30,885,248 |
| Sender: kernel UDP `OutDatagrams` (all UDP on the host) | 7,721,378 | 15,442,681 | 30,885,305 |
| Sender: kernel UDP `SndbufErrors` | 0 | 0 | 0 |
| Sender: NIC `tx_packets` / `tx_drop` | 7,721,958 / 0 | 15,442,991 / 0 | 30,885,611 / 0 |
| Receiver: NIC `rx_drop` | 0 | 0 | 0 |
| Receiver: kernel UDP `InDatagrams` (all UDP on the host) | 7,721,483 | 15,442,477 | 30,838,171 |
| Receiver: kernel UDP `RcvbufErrors` / `InErrors` | 0 / 0 | 0 / 0 | 0 / 0 |
| Receiver: E2SAR `totalPackets` | 7,721,283 | 15,442,252 | 30,837,844 |
| **Missing (E2SAR sent − E2SAR received)** | **29** | **372** | **47,404** |
| Fragments missing from the batches the receiver listed as lost | 29 | 372 | 47,839 |

What this shows:
- **The sending host put every packet on the wire, according to its counters.** E2SAR's count,
  the kernel's UDP count and the NIC's transmit count agree (the small excess is other UDP
  traffic). `SndbufErrors` stayed at 0.
- **The receiving host's kernel never saw the missing packets.** UDP `InDatagrams` is short by
  the same amount, and none of its drop counters rose.
- **Every missing packet is accounted for by an incomplete batch.** The deficit matches the
  fragments missing from the lost batches, exactly at 12 and 24 Gbps and within 1% at 45 Gbps.
  No lost batch reported more fragments than a batch has (118).

**Known E2SAR issues that could be involved:**
- **[#207](https://github.com/JeffersonLab/E2SAR/issues/207), duplicate fragments in the Reassembler.**
  A duplicate inflates the received-byte count, so the batch either completes early with a gap,
  or never completes and is counted as lost even though every fragment arrived.
  - **Evidence against it here:**
    - Duplicates would make the receiver see *more* datagrams than were sent. Here it saw
      fewer, by exactly the fragments missing from the lost batches.
    - No lost batch reported 118 or more fragments, which a batch lost purely to a duplicate
      would.
    - The issue itself states that E2SAR doesn't produce duplicates today.
  - **What remains possible:** a duplicate could be hidden by a real loss in the same batch, and
    batches that completed early with a gap would be counted as delivered. Detecting that needs
    the per-batch content checks or the `duplicateDiscards` statistic proposed in #207.
- **[#203](https://github.com/JeffersonLab/E2SAR/issues/203), hidden send drops.** E2SAR doesn't
  set `IP_RECVERR`, so a datagram dropped in the sending host's device queue (`ENOBUFS`) is still
  counted as sent. The user considers this the more likely explanation. Applying the issue's own
  test (sending host, per run):

  | Run | E2SAR "packets sent" | Δ`OutDatagrams` + Δ`SndbufErrors` | Δ`SndbufErrors` | Shortfall at receiver |
  | --- | --- | --- | --- | --- |
  | 12 Gbps (N=32) | 7,721,312 | 7,721,378 + 0 | 0 | 29 |
  | 24 Gbps (N=64, T=8) | 15,442,624 | 15,442,681 + 0 | 0 | 372 |
  | 45 Gbps (N=128, T=16) | 30,885,248 | 30,885,305 + 0 | 0 | 47,404 |

  (`OutDatagrams` is host-wide; the extra 56–66 are other UDP on the host.)

  - The test's signature is a shortfall at the receiver matched by Δ`SndbufErrors`. Here
    `SndbufErrors` is **0 for every run, and 0 since the host booted 48 days ago**, while the
    receiver is short by 47,404.
  - The packets also left the host: NIC `tx_packets` (30,885,611 over the run) matches E2SAR's
    count, and since boot the qdisc reports `dropped 0` and the NIC `tx_queue_dropped 0`,
    `tx_discards_phy 0`, `tx_errors_phy 0`.
  - **So these runs did not hit #203 in the form the issue describes:** no datagram was dropped
    in the sender's device queue. The trigger the issue names, link pause from a receiver that
    can't keep up, didn't happen. ejfat-fs's NIC has **received** no pause frames since boot
    (`rx_pause_ctrl_phy 0`), so nothing downstream asked it to stop.
  - **What #203 still means for this report:** E2SAR's sent count can't detect such drops, so this
    conclusion rests on the kernel and NIC counters, not on E2SAR's own statistics. On a sender
    that does get paused (for example, several senders on one host, or a slower first-hop link),
    #203 would hide loss exactly like this.
  - **A caveat:** ejfat-fs's NIC has **sent** 6,569 pause frames since boot (`tx_pause_ctrl_phy`),
    meaning its own receive side was congested at some point. That's inbound traffic, doesn't stop
    its transmissions, and wasn't sampled per run.
- **Network path (ESnet, LB 2 FPGA, NERSC ingress).** It fits all the counters above. But the
  receiver's NIC is a Slingshot interface (`cxi`) behind a bond, and drops on that fabric or in
  NERSC's gateways might not show in the counters we read.

**Follow-up run (`p4-N128-T16-nic2`, 2026-12-03): every NIC counter sampled once a second on both
hosts.** Same configuration as `p4-N128-T16` (1 reader × 128 copies, 128 send threads, receiver
with 16 threads, 64 MB buffer, recvmmsg). An earlier attempt (`p4-N128-T16-nic`) reproduced the
loss (54,713 packets, 0.18%) but its samplers didn't start, because of a tooling bug.

| Stage | Packets |
| --- | --- |
| Sender: E2SAR "packets sent" (`msgCnt`) | 30,885,248 |
| Sender: kernel UDP `OutDatagrams` / `SndbufErrors` | 30,885,302 / **0** |
| Sender NIC, put on the wire (`tx_packets_phy`) | 30,885,896 (includes about 600 other frames) |
| Sender NIC: pause frames received / sent, `tx_queue_dropped`, `tx_discards_phy`, `tx_errors_phy` | **0 / 0, 0, 0, 0** (no change during the run) |
| Receiver Slingshot NICs (hsn0 + hsn1), frames received (`rx_ok_ieee`) | 31,528,314, including other traffic (see below) |
| Receiver Slingshot: `rx_bad_ieee` / `rx_pkt_drop_rmu_norsp` / other drop counters | 0 / **32** / 0 |
| Receiver: kernel UDP `InDatagrams` / `RcvbufErrors` / `InErrors`, NIC `rx_drop` | 30,789,770 / **0 / 0, 0** |
| Receiver: E2SAR `totalPackets` | 30,789,547 |
| **Missing** | **95,701 (0.31%)**, in 2,533 incomplete batches (0.97%) |

- **#203 is ruled out for these runs.** E2SAR's count, the kernel's count and the NIC's on-wire
  count agree to within other traffic. `SndbufErrors`, every drop and discard counter, and both
  pause counters stayed at 0 during the run. Every packet E2SAR counted as sent was put on the
  wire by ejfat-fs's NIC.
- **#207 is ruled out as the cause** (section above): the receiver got fewer datagrams, not more.
- **The receiving NICs don't account for it.** login26's Slingshot interfaces reported 32 receive
  drops and no bad frames during the run, against 95,701 missing packets.
  - Their total receive count can't settle it by itself: login26 is a shared login node, and its
    other traffic on those interfaces varied between 2k and 33k frames/s during the idle parts of
    this run. That's ±275k frames of uncertainty over the run, more than the gap.
  - With a median background subtracted, the Slingshot NICs received about 30,821k data frames
    in the active window against 30,790k in the kernel. So most of the gap appears to be before
    the receiving NICs, though this estimate is too noisy to rely on.
- **The loss varies between identical runs:** 47,404 (0.15%), 54,713 (0.18%) and 95,701 (0.31%)
  packets at the same configuration. That's typical of contention on a shared path, not of a
  deterministic bug in either host.

**Conclusion:** the packets left ejfat-fs and never reached login26's Linux stack, and neither
host's NIC, kernel or E2SAR counters record dropping them. Both E2SAR issues are ruled out as the
cause of this loss. It happens between the sender's NIC and the receiver's NIC: the ESnet path,
LB 2, NERSC's border, or the Slingshot fabric before login26's interfaces. The data can't
separate those. Next steps:
- Ask ESnet for LB 2 data-plane drop counters, and NERSC for the gateway and fabric counters,
  over these run windows (2026-12-03, about 20:50–20:53 UTC for `p4-N128-T16`, and about
  22:00–22:03 UTC for `p4-N128-T16-nic2`).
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
| Packet loss between sender and receiver rises with rate | Between the two NICs: ESnet path, LB 2, NERSC border or Slingshot fabric (section 1.4.1). E2SAR #203 and #207 ruled out | 0.002% of packets at 24 Gbps, 0.15–0.31% at 45 Gbps | Ask ESnet and NERSC for counters over the run windows |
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
- **One reason to upgrade later: E2SAR's duplicate-fragment handling.** Issue #207 means a
  duplicate fragment can make a batch complete early with a gap, or be counted as lost. Its fix
  is planned for 0.5.0, not 0.4.0rc1, so neither version handles it today. That's a reason to
  follow the 0.4/0.5 line, but not a reason to move to 0.4.0rc1 now.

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

### 3.2 Receivers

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
