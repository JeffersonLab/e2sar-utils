# Multi-copy data sender (`--repeat`, sendmmsg default, auto `numsocks`)

Date: 2026-11-09
Branch: `feat/repeat-sendmmsg` (proposed)

## Goal

Increase the volume of data a single sender node pushes toward workers by re-sending
the same GlueX data multiple times concurrently, under a **single data ID**, without
creating `(eventNum, dataId)` collisions at the reassemblers.

## Background / decisions

- **Why not repeat `-f path:sameid` in `start-gluex-multidata-sender.sh --at-once`:**
  each `-f` is a separate container → separate `e2sar-root` process → separate Segmenter
  whose `global_buffer_id` (RE event number) starts at 0. The reassembler keys events on
  `(eventNum, dataId)` (`E2SAR/src/e2sarDPReassembler.cpp:354-369`), and the LB routes by
  send-time tick (`e2sarDPSegmenter.cpp:748-752`), so concurrent copies with the same data ID
  collide on the same worker. All containers also share `--eventsrcid 1`.
  (Distinct data IDs per `-f` avoid this and work today.)
- **Why not a wrapper launching multiple multidata senders:** singleton file
  `/tmp/e2sar-multi-loop-running-<lbid>`, container names `e2sar-root-multi-<lbid>-<i>`,
  and the stop file are all shared per LB ID; event-number collision would remain.
- **Chosen approach — `--repeat N` inside one `e2sar-root` process:** all copies go
  through one Segmenter and the shared atomic `global_buffer_id`, so event numbers stay
  unique under one data ID; one sync stream / one event source ID. Equivalent to
  symlinking the same data directory N times (as `test_loopback.sh --dir-mode` does).
- **`--repeat` and `--parallel` are mutually exclusive:**
  - `--parallel M` = send one copy of the dataset, up to M files concurrently (unchanged).
  - `--repeat N` = send N copies, each file N times concurrently.
  - Implemented by expanding the file list as `f0×N, f1×N, …` and setting concurrency to
    N, so the existing rounds loop (`bin/e2sar_root.cpp:662`) needs no new scheduling;
    each round reads the same file N times (page-cache friendly, near-equal durations).
  - Conflict is detected only when `--parallel` is explicitly given
    (`vm["parallel"].defaulted()`), since its binary default is 4.
- **Segmenter send parallelism:** `SendThreadState::_threadBody()`
  (`E2SAR/src/e2sarDPSegmenter.cpp:382-450`) dispatches each event to a
  `boost::asio::thread_pool` of size `numSendSockets`. So `--numsocks` = number of
  concurrent send worker threads, regardless of optimization. Rate limiting is a per-event
  busy-wait in the dispatcher, so `--rate` caps the whole Segmenter.
- **`numsocks` default:** `max(4, N)` where N is the `--repeat` or `--parallel` value,
  when `--numsocks` is not explicitly given. Explicit `--numsocks` always wins. Floor of 4
  avoids regressing the scripts' `--parallel 1` default from 4 send threads to 1.
- **sendmmsg default:** select `Optimizations::Code::sendmmsg` by default (one syscall per
  event instead of per frame; ~115 frames per 1 MB event at MTU 9000). Mutually exclusive
  with `liburing_send` in E2SAR (`E2SAR/src/e2sarUtil.cpp:99`).
- **Rate defaults (for reference):** both start scripts set `RATE=-1.0` (unlimited) and
  always pass `--rate`; the `e2sar-root` binary default is 1.0 Gbps.

## Tasks

### 1. `e2sar-root`: sendmmsg by default
- [x] In `bin/e2sar_root.cpp`, call `e2sar::Optimizations::select({sendmmsg})` before the
      Segmenter is created (sender mode only).
- [x] If selection fails (E2SAR built without `SENDMMSG_AVAILABLE`), print a warning and
      continue with no optimization rather than failing.
- [x] Add `--no-sendmmsg` flag to disable it (for A/B comparisons).
- [x] Print the selected optimization in the Segmenter init banner.

### 2. `e2sar-root`: `--repeat N`
- [x] Add `--repeat` option (`uint32_t`, default 1) to `CommandLineArgs` / `parseArgs()`.
- [x] Validate: `--repeat` > 0; error if `--repeat` > 1 and `--parallel` explicitly given.
- [x] After `--dir` scan / positional files populate `args.file_paths` (~line 545),
      expand to each file repeated N times consecutively.
- [x] Set concurrency (`parallel_streams`) to N when `--repeat` is used.
- [x] Reject `--repeat` without `--send` (read-only mode) as an invalid option combination;
      likewise reject it in `--recv` mode.
- [x] Update usage/help text and examples.

### 3. `e2sar-root`: auto `numsocks`
- [x] If `--numsocks` not explicitly given, set `num_send_sockets = max(4, N)` where N is
      the `--repeat` or `--parallel` value.
- [x] Keep the existing "Send sockets: …" banner line so the effective value is visible.
- [x] Respect E2SAR's 128-socket limit (`e2sarDPSegmenter.hpp:298`) — clamp or error.

### 4. `tests/test_loopback.sh`
- [x] Add `--repeat N` option.
- [x] Pass `--parallel` and `--numsocks` only when explicitly given (currently always
      passed at lines 265-266, which would bypass the auto default).
- [x] Refuse `--repeat` together with `--parallel`.
- [x] In repeat mode, expected received event count = N × events per file.
- [x] Run: `./tests/test_loopback.sh --gluex`, `--toy`, and
      `--gluex --repeat 3 --rate 0.5`; confirm no lost/duplicate events and the N× count.
- [x] Optional A/B: `--no-sendmmsg` vs default.

### 5. `scripts/start-gluex-sender.sh`
- [x] Add `--repeat N` and `--numsocks N` options.
- [x] Pass either `--repeat` or `--parallel` to `e2sar-root`, never both; refuse both.
- [x] Pass `--numsocks` only when given.
- [x] Update header comment / usage.

### 6. `scripts/start-gluex-multidata-sender.sh`
- [x] Same changes as task 5 in option parsing and `run_feed()`.
- [x] Add help note: with `--at-once`, host load ≈ (#feeds) × N readers and send threads.
- [x] Update header comment / usage.

### 7. Documentation
- [x] `README.md`: CLI usage (lines 49-50), option table (`--parallel` line 66,
      `--numsocks` line 70) — add `--repeat`, `--no-sendmmsg`, new `numsocks` default.
- [x] `scripts/README.md`: option tables for both start scripts.
- [x] `specs/multidata_scripts.md`: option list (line 21).
- [x] `CLAUDE.md`: CLI section, loopback test options table.

### 8. Image build and deployment
- [x] Bump version (as in PR #25). `VERSION.txt` 0.1.3a11 → 0.1.3a12.
- [x] Rebuild `docker.io/ibaldin/e2sar-utils` image; verify its E2SAR build has
      `SENDMMSG_AVAILABLE` (otherwise the default only prints the fallback warning).
      Rebuilt locally as `ibaldin/e2sar-utils:0.1.3a12` and `:latest` on the E2SAR 0.4.0rc1 .deb.
      sendmmsg selection succeeds there (no fallback warning).
- [x] Push image **before** deploying updated scripts to the sender node — the scripts pull
      `:latest`, and an old image will reject `--repeat` as an unknown option.

### 9. Validation on the real LB
- [ ] Run `--repeat 1, 2, 4` (unlimited rate) and record throughput to find where it
      stops scaling (reader side vs. send pool vs. NIC).

## Not affected
- `scripts/stop-gluex-sender.sh`, `scripts/stop-gluex-multidata-sender.sh` (match by
  container name only).
- `sbatch/README.md:39`, `.claude/skills/haidis-launch/SKILL.md:83` (old single-file toy
  command lines pinned to image `0.1.2`).

## Follow-ups (out of scope)
- Multi-process scaling with one data ID would need per-process `--eventsrcid` and a
  non-overlapping event-number base (e.g. `--eventnum-base k<<48`).
- **Superseded by `specs/12-01-2026-root-read-optimization.md`** (0.1.3a13). `--repeat N` now reads
  each file once and sends every batch N times, can be combined with `--parallel`, and the sender
  adds an in-flight limit and a periodic goodput line.

## Implementation results (2026-11-09)

Branch `feat/repeat-sendmmsg` (not committed). Tasks 1–7 are done and tested natively on macOS
against E2SAR 0.4.0rc1. The image is rebuilt against rc1, but tasks 8 (push) and 9 (real LB)
are still to do.

### Build environment
- `../e2sar-install` now holds E2SAR **0.4.0rc1**, built from the tag in the worktree
  `../E2SAR-rc1` (run `git submodule update --init udplbd2` first; configure from
  `~/venv/e2sar` for pybind11). The previous 0.4.0a1 install is backed up in
  `../e2sar-install.0.4.0a1-backup`.
- Homebrew ROOT was upgraded to 6.40.04. 6.36.06 crashed because cling looked for the removed
  `MacOSX15.sdk`.
- `meson.build` pins E2SAR `>=0.4.0rc1`. meson orders `0.4.0` below `0.4.0rc1`, so bump the pin
  when 0.4.0 is released.
- `Dockerfile.cli` now uses `E2SAR_VER=0.4.0rc1` (was 0.3.2).

### Fixes found while testing against rc1
1. **`rflags.withLBHeader` removed.** E2SAR 0.4 dropped the field (#175), so `main` no longer
   compiled against 0.4 headers.
2. **Loopback URI needs an explicit data port.** Since 0.4, `data=127.0.0.1` without a port means
   the whole 16384–32767 range. The Segmenter spread its 4 sockets across that range and every send
   got `ECONNREFUSED` (530/530 send errors). `tests/test_loopback.sh` now uses
   `data=127.0.0.1:19522`. On the real LB this doesn't matter: the start scripts' URIs carry no
   data port, so the new image sends to ports 16384/20480/24576/28672, but the LB FPGA rewrites
   the destination port to the ports the worker registered. The spread only adds LAG entropy.
3. **Duplicate event numbers with several reader threads (bug already in `main`).**
   `parentReaderLoop` passed explicit `global_buffer_id` values to `addToSendQueue()`, and E2SAR
   applies them as `userEventNum.exchange(n)` followed by `userEventNum++`, two separate steps.
   Concurrent threads interleaved and produced duplicate event numbers. The receiver then wrote
   fewer files than "Batches written", and `main` with `--parallel 6` lost files this way too. Fix:
   pass event number 0 so the Segmenter assigns the next one itself (a single atomic increment).
   `global_buffer_id` now only counts batches. This matters directly for `--repeat`, whose whole
   point is many concurrent streams under one data ID.
4. Send-error diagnostics: the final statistics now print the last errno and E2SAR error when
   `errCnt > 0`.
5. **`--repeat 1` was not a one-copy baseline.** It left `--parallel` at its default of 4, so
   `--repeat 1` read 4 files at once, while `--repeat 2` read only 2 (two copies of one file).
   Now any explicit `--repeat N` sets concurrency to N, including 1, and `--repeat` together with
   an explicit `--parallel` is rejected for every N. Found after the first real-LB run
   (`start-gluex-multidata-sender.sh --repeat 1`), which therefore ran 4 files at a time.

### sendmmsg on macOS
macOS has no `sendmmsg`, so the local build prints the fallback warning and the banner shows
`Optimizations: none`. The Linux image (E2SAR rc1 .deb) has `SENDMMSG_AVAILABLE`, which was
verified with the 0.3.2 .deb earlier; it is re-checked on the rc1 image below.

### Native test results (macOS, E2SAR 0.4.0rc1, MTU 9000, 1 MB batches)
| Test | Result |
|---|---|
| CLI validation: `--repeat` without `--send`, with `--recv`, `0`, or with explicit `--parallel`; `--numsocks` 0 / 129 | all rejected with clear errors |
| numsocks defaults: default→4, parallel 2→4, parallel 6→6, repeat 6→6 (6 streams), explicit 2→2, parallel 200→clamped 128 | correct |
| `--repeat 1`: 1 file at a time (changed, see below); `--repeat 1 --parallel 3` now rejected | correct |
| `--gluex --repeat 1 --rate 0.5` | PASS 530/530 |
| `--gluex --rate 0.5` | PASS 530/530 |
| `--toy --rate 0.5` | PASS 630/630 |
| `--gluex --rate 0.5 --no-sendmmsg` | PASS 530/530 |
| `--gluex --repeat 3 --rate 0.5` | PASS 4/4 runs, 1590/1590 (3 copies × 2 files × 265, equal per-copy counts), 0 socket-buffer drops |
| `--gluex --repeat 2 --numsocks 8 --rate 0.5` | PASS 1060/1060, 8 sockets |
| `--toy --dir-mode --files 2 --repeat 2 --rate 0.5` | 1257/1260 — 185 UDP "full socket buffer" drops on the receiver |
| `--toy --dir-mode --files 7 --parallel 3 --rate 0.5 --bufsize 2` | 1105/1106 — 43 socket-buffer drops; `main` loses 5–7 here too |
| unlimited rate (`--toy`, `--gluex`) | loses batches (~1.3 Gbps toy). As before, loopback needs `--rate 0.5`. |

The remaining failures are UDP drops at the receiver socket (`netstat -s -p udp`: "dropped due to
full socket buffers"). They happen with toy data at about 0.46 Gbps across 3–4 streams, and `main`
does the same. They are not caused by this change. Raising `kern.ipc.maxsockbuf` (8 MB) or adding
receiver threads would not help on loopback (see the loopback-behavior notes). At `--rate 0.3`, the
same `--toy --dir-mode --files 2 --repeat 2` test passed 2/2 runs (1260/1260, 0 drops).

### Image check (rc1)
- The E2SAR package version is `0.4.0rc1`, `--repeat` and `--no-sendmmsg` are present, and
  sendmmsg selection succeeds.
- E2SAR 0.4 (commit a19c619, #179) fails `openAndStart()` when the kernel caps `SO_SNDBUF`
  below the requested 3 MB: `Unable to open data socket: System socket buffer set too low`.
  The colima VM has `net.core.wmem_max=212992`, so the sender can't start there. Any sender
  host needs `net.core.wmem_max >= 3145728` (receivers likewise need `rmem_max`). This is
  documented in `scripts/README.md`.
- The production sender host has `net.core.wmem_max = 134217728` (128 MB), so it meets this
  already; no change is needed there.

### Task 8 status
- `ibaldin/e2sar-utils:0.1.3a12` is **pushed** to Docker Hub (linux/amd64, digest
  `sha256:641fea60…`).
- `:latest` is **not pushed**, by decision. Both start scripts are pinned to
  `E2SAR_ROOT_VER="0.1.3a12"`, so the new scripts get the matching image regardless of
  `:latest`, and anything still running the old scripts keeps the old `:latest`. Pushing
  `:latest` is optional (`docker push ibaldin/e2sar-utils:latest`; the local `:latest` is the same
  image as 0.1.3a12).
- The sender node's `net.core.wmem_max` is 134217728, above the 3145728 E2SAR 0.4 needs, so the
  updated scripts can be deployed as is.

### Task 9 run checklist (sender node, user-run)
Prerequisites:
- Sender node `net.core.wmem_max` is 134217728 (OK, needs >= 3145728). Receivers need
  `rmem_max` >= 3145728 as well.
- Workers are registered on the LB you test against. Use `--lbid 2` (testing) unless the
  production LB is free.
- The updated start scripts are deployed. They are pinned to image `0.1.3a12`.

For each configuration, start the sender, let it run at least one full pass over the data
directory, then stop it (`touch /tmp/stop-e2sar-loop-<lbid>`) and save the container log:
```bash
./start-gluex-sender.sh --lbid 2 --repeat 1      # baseline, one copy
./start-gluex-sender.sh --lbid 2 --repeat 2
./start-gluex-sender.sh --lbid 2 --repeat 4
./start-gluex-sender.sh --lbid 2 --repeat 4 --numsocks 8   # send pool vs reader bound?
# sendmmsg A/B: the scripts don't expose --no-sendmmsg, so run the container directly:
podman run --rm -v <datavol>:/data --network=host docker.io/ibaldin/e2sar-utils:0.1.3a12 \
  e2sar-root --gluex -s --tree myTree -u "<URI>" --withcp --mtu 9000 --dataid 1 --rate -1.0 \
  --dir /data --repeat 4 --bufsize-mb 1 --no-sendmmsg
```
Record for each run, from the sender log:
- `Send sockets`, `Optimizations` (should be `sendmmsg`), and `Total batches submitted`.
- `Estimated effective throughput (Gbps)`, plus `Send errors` (with the new errno line if non-zero).
- Sender host CPU (`top`/`mpstat`) and NIC rate (`sar -n DEV 1`) while it runs.

From the workers: batches received/lost per data ID, and `Batch loss` / lost-event lists.
Without the ERSAP pipeline, a simple counting worker can be started on a receiving host with
`scripts/start-gluex-receiver.sh --lbid 2 --dataid 1` and stopped with
`scripts/stop-gluex-receiver.sh --lbid 2`. It prints the batch counts and losses on exit.
**Run the receiver on a Perlmutter login node, not on the sending host:** the sending host can't
receive traffic from the LB, so a receiver there sees no data.

How to read the results:
- If throughput stops rising from 2 to 4 while CPU is saturated, the reader side (ROOT
  decoding) is the limit.
- If throughput rises with `--numsocks 8` at the same `--repeat`, the send pool is the limit.
- If throughput flattens at the NIC rate with spare CPU, the NIC/network is the limit.
- If `--no-sendmmsg` gives lower throughput or higher CPU at the same rate, sendmmsg is paying off.
