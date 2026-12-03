# ROOT read optimization (read used branches only, read once with `--repeat`)

Date: 2026-12-01
Branch: `feat/root-read-opt` (proposed, from `feat/repeat-sendmmsg`)
Status: **tasks 1–9 done (merged to `main` in PR #28, image `0.1.3a13` pushed, 2026-12-01); task 10 (real LB) pending**

## Goal

Raise the event rate one sender host can produce by cutting the CPU spent reading ROOT files, and
make the sender pace itself and report on what is actually sent:

1. Each reader decompresses only the branches it uses.
2. `--repeat N` reads each file once and sends every batch N times, instead of reading the file
   N times.
3. Back-pressure from the send side reaches the parent's readers, so the parent stops taking on new
   files while sending is behind.
4. The sender prints its actual send rate (goodput, Gbps) periodically.

## Background

### How `--repeat N` works today (`feat/repeat-sendmmsg`, commit `becce53`)

- `parseArgs()` turns the file list into `f0×N, f1×N, …` and sets concurrency to N
  (`bin/e2sar_root.cpp:616-624`).
- In each round, N child processes are forked (`bin/e2sar_root.cpp:766-801`). Each one
  decompresses the same file from start to finish and writes batches to its own pipe. One parent
  reader thread per pipe calls `addToSendQueue(buf, n, 0, …)` (`bin/e2sar_root.cpp:158`).
- So reading costs N times one reader. The disk isn't the problem: after the first pass the file
  is in the page cache, and a read-only run showed 0 block input operations. The cost is CPU:
  decompression and object streaming in `TTree::GetEntry()`.

### Branches are not deactivated

`bindBranches()` (`src/file_processor.cpp:218-231`, `256-264`) calls `SetBranchAddress()` on the
branches it uses but never `SetBranchStatus()`. `GetEntry(i)` therefore reads and decompresses
**every** branch in the tree, used or not:

- GlueX `myTree`: 30 top-level branches, 7 used, which hold 287 of 602 MB compressed.
- Toy `dalitz_root_tree`: 33 top-level branches, 12 used, which hold 220 of 569 MB compressed.

### Benchmarks (2026-12-01, Apple M2 Max, ROOT 6.40.04, file in page cache)

Macros: `tmp/readbench/readbench2.C` (read and hash every output field) and
`tmp/readbench/readbench_imt.C` (implicit MT). These are untracked scratch files. "Gbps out" is the
rate of serialized event data one reader can produce (`entries × bytes/event` divided by the read
loop's wall time). It is an upper limit on what one reader stream can feed to the Segmenter.

| File (entries) | Branches read | Wall | CPU | Gbps out | Speed-up |
| --- | --- | --- | --- | --- | --- |
| GlueX `Reduced_PiPiGG_Tree_030735.root` (1,822,539) | all 30 | 5.3–5.6 s | 5.2–5.5 s | 0.40–0.43 | — |
| same | 7 used | 1.9–2.2 s | 1.9–2.2 s | 1.00–1.16 | ≈2.6× |
| Toy `dalitz_root_file_0.root` (2,572,650) | all 33 | 3.10 s | 2.96 s | 0.85 | — |
| same | 12 used | 1.25 s | 1.24 s | 2.10 | ≈2.5× |

- The FNV-1a hash of every output value (E, px, py, pz per particle plus the kfit scalars) is the
  same with and without branch selection (GlueX `9ca3dbe8c3479726`, toy `bb4cf0354873e37e`). So
  the change does not alter the data.
- `e2sar-root` read-only on the same GlueX file, timed with `/usr/bin/time -l`: 8.2 s wall,
  5.5 s user, 0 block input operations. The extra wall time over the macro is file opening,
  batching and process startup.
- **ROOT implicit MT makes this access pattern much worse** (GlueX, used branches only):
  0 threads 2.1 s wall / 2.0 s CPU; `EnableImplicitMT(4)` 11.1 s / 43 s; `EnableImplicitMT(8)`
  13.8 s / 106 s. With a branch this small, per-entry task overhead outweighs the parallel
  decompression. IMT is ruled out.
- These are Mac numbers. The Linux sender will have different absolute rates, but the ratio
  should be about the same because it comes from how many bytes get decompressed.

### What this means for `--repeat N` (GlueX, measured per-reader rates)

Upper limit on what the readers can feed the Segmenter at `--repeat 4`, from the per-reader rates
above:

| | Reader cores busy | Wire-rate limit from reading |
| --- | --- | --- |
| Today (4 reads, all branches) | 4 | 4 × 0.42 ≈ 1.7 Gbps |
| Task 1 only (4 reads, used branches) | 4 | 4 × 1.0–1.16 ≈ 4–4.6 Gbps |
| Tasks 1+2 (1 read, used branches, 4 sends) | 1 | 4 × 1.0–1.16 ≈ 4–4.6 Gbps |

Task 1 alone raises the limit as much as tasks 1+2 together, but it still keeps N cores reading.
Task 2 frees N−1 of those cores for the send pool. That matters because sending at these rates
needs cores too, and the limit keeps rising with N. After both tasks, the next limits are the
Segmenter send pool (`--numsocks`) and the NIC, which is what task 9 of
`specs/11-09-2026-multi-copy-data-sender.md` is meant to measure.

### Why reusing one buffer for N sends is safe (E2SAR 0.4.0rc1)

- E2SAR only reads the payload. It sends each fragment from the caller's buffer
  (`iov[1].iov_base = curOffset`, `E2SAR-rc1/src/e2sarDPSegmenter.cpp:796`). Only the LB/RE
  header is allocated for each fragment.
- Every `addToSendQueue()` call is a separate queue item. Each gets its own RE event number from
  the Segmenter's counter (`:982`), its own LB tick (timestamp with entropy, `:746-752`), and its
  own random entropy (`:760-761`). So the N copies count as N separate events both at the load
  balancer (they can go to different workers) and at the reassembler (unique
  `(eventNum, dataId)`).
- The callback runs once per item, on the send worker thread after `_send()` (`:438-440`), and
  never for an item that fails to enqueue (the item is deleted at `:990` without calling it). So
  the buffer can be freed safely with a reference count: give each copy its own callback argument
  holding the shared count, and free the buffer when the count reaches zero.
- The callback runs **whether or not `_send()` succeeded** (`:438-440` ignores its result). Failed
  frames show up only in `sendStats.errCnt`.
- liburing calls the callback from the completion reaper, again once per event. `e2sar-root`
  doesn't select liburing, and the reference count works either way.

### No back-pressure without `--rate` (found while reviewing D9)

- E2SAR's dispatcher thread pops items off the 2047-item `eventQueue`
  (`E2SAR-rc1/src/e2sarDPSegmenter.cpp:396`) and posts each one to a `boost::asio::thread_pool`
  (`:417`) whose own queue has no size limit. It waits between events only when `--rate` is set
  (`:446-451`).
- So without `--rate` (the start scripts use `RATE=-1.0`), `eventQueue` empties right away,
  `addToSendQueue()` almost never returns `MemoryError`, and the parent's reader threads never
  block. The readers run ahead of the network, and unsent batches pile up in memory (in the worst
  case whole files). A round ends when all its batches have been *queued*, not sent, so the next
  round opens new files while the previous round is still sending.
- With `--rate`, `eventQueue` does fill, but it holds up to 2047 batches: 20 GB at the default
  10 MB batch size.
- With the `--repeat N` fan-out, the send side has to move N times the read rate, so it falls
  behind sooner.
- Part of the chain already works: a pipe holds only 64 KB, so when a reader thread stops reading
  its pipe, the child blocks in `write()` within one batch. What's missing is something that stops
  the reader thread.
- `stopThreads()` (`E2SAR-rc1/include/e2sarDPSegmenter.hpp:537-554`) waits until `eventQueue` is
  empty and joins the dispatcher, which joins the pool (`src/e2sarDPSegmenter.cpp:459`). So every
  callback has run before the final statistics are printed.

## Decisions (approved 2026-12-01)

- **D1: Turn branch selection on unconditionally** for both schemas, with no CLI flag. Output is
  unchanged (hash check above).
- **D2: Do the send fan-out in the parent's reader thread.** The child still reads the file once
  and writes each batch to its pipe once. The parent's `parentReaderLoop` calls `addToSendQueue()`
  N times on the same buffer.
- **D3: Stop expanding the file list for `--repeat`.** The list stays `f0, f1, …`. The copy count
  (`args.repeat`) is passed to each reader thread instead.
- **D4: Allow `--repeat N` together with `--parallel P`.** P files are read at a time (P children),
  and each batch is sent N times. Without `--parallel`, `--repeat` sets concurrency to **1** (one
  file at a time), which keeps `--repeat 1` a single-copy baseline. Remove the mutual-exclusion
  check in `parseArgs()`, `test_loopback.sh` and both start scripts.
- **D5: `numsocks` default** becomes `max(4, P × N)` when `--repeat` is given (P = effective
  concurrency), otherwise `max(4, P)`. It stays clamped to 128.
- **D6: Copy order on the wire.** The N copies of a batch are queued back to back (`b0` ×N, then
  `b1` ×N, …), so their RE event numbers are consecutive (k … k+N−1). Accepted: the load balancer
  spreads events across workers anyway, so arrival order isn't preserved.
- **D7: Retries.** If the queue is full (`MemoryError`), the reader thread retries the copy it is
  on. Copies already queued keep their references. If it gives up, it drops the references for
  the copies it never queued, so the buffer is freed after the queued copies go out.
- **D8: Count what is sent, not what is read.**
  - The parent counts a copy as sent when E2SAR's callback for it runs (after `_send()` returns).
    It keeps two counters, batches sent and payload bytes sent. They feed the periodic goodput
    line (D10) and the final statistics.
  - `Total batches submitted` (copies queued) stays, and a new `Total batches sent` (callbacks run)
    is added. The two must be equal after `stopThreads()`. Both are N × batches read.
  - The child's per-file progress line now says what it measures, batches/events/MB *read*:
    `Batches read: … | Physics events read: … | MB read: …`. It used to say "EJFAT Events … MB
    sent".
  - Because the callback also runs for failed sends, the goodput line shows E2SAR's error count
    next to the rate.
- **D9: In-flight limit in the parent, so back-pressure reaches the readers.**
  - The parent limits how many batch buffers are in flight: queued to E2SAR and not yet freed by
    the callback of their last copy. The limit uses a mutex and a condition variable.
  - A reader thread takes a slot after reading a batch's size header from the pipe and before
    reading the payload. If no slot is free, it blocks. Its pipe then fills, the child blocks in
    `write()`, and the child stops reading ROOT. The reader thread doesn't return, so the round
    doesn't end, and **the parent forks no new files until sending catches up**.
  - The callback of the last copy frees the buffer and releases the slot.
  - The limit is counted in batches: `--max-inflight K`, default
    `max(4, 2 × P, 2 × ⌈numsocks / N⌉)`. That gives every send thread a queued copy plus a spare,
    and at least two batches per reader stream. The banner prints K and K × bufsize MB.
  - Sender memory is then about `(K + 2P) × bufsize`: the in-flight buffers, plus a batch being
    built in each child and one being read in the parent. Examples at 10 MB batches:
    `--parallel 4` (numsocks 4) gives K = 8, about 160 MB; `--repeat 4` (P = 1, numsocks 4) gives
    K = 4, about 60 MB.
  - The `MemoryError` retry stays as a fallback. With the limit, at most K × N items are queued,
    normally far below 2047 (`--repeat 128`: 4 × 128 = 512).
- **D10: Periodic goodput report.**
  - While sending, a reporter thread in the parent prints one line every `--report-interval`
    seconds (default 5; 0 turns the periodic line off). It also prints a final line after
    `stopThreads()`:

    ```text
    [Send] 15.0 s | batches sent 1234 (+412) | 12083.2 MB | goodput 6.31 Gbps (last 5.0 s), 6.28 Gbps avg | in flight 8/8 | errors 0
    ```

  - Goodput = payload bytes in completed sends × 8 / elapsed time. It counts payload only, not
    LB/RE headers or IP/UDP overhead. It is reported over the last interval and as a running
    average since sending started.
  - The `in flight k/K` field shows which side is the bottleneck. If it stays at the limit,
    sending is. If it stays near 0, reading is.
  - The final statistics add `Total batches sent`, `Total payload sent (MB)` and
    `Goodput (Gbps)`. `Estimated effective throughput (Gbps)` (frames × max payload) stays for
    comparison with earlier runs. It reads slightly high because the last fragment of each batch
    is short.

## Tasks

### 1. Read only the branches each schema uses (D1)

- [x] `src/file_processor.cpp` `ToyFileProcessor::bindBranches()`: `tree->SetBranchStatus("*", 0)`,
      then `SetBranchStatus(name, 1)` for each of the 12 branches, before `SetBranchAddress`.
- [x] Same in `GluexFileProcessor::bindBranches()` for its 7 branches. `TLorentzVector` branches
      are split, so enable each one by its top-level name, which also turns on its sub-branches.
      The benchmark hash confirms this.
- [x] Optional helper: implemented as `bindBranch(tree, name, addr)` (enable + address) in the
      anonymous namespace; `bindBranches()` calls `SetBranchStatus("*", 0)` first.
- [x] Check: the read-only run's event count is unchanged. Time `e2sar-root` read-only on GlueX
      and toy before and after, and record the times here.

### 2. Read once and send N times (D2, D3, D6, D7)

- [x] `bin/e2sar_root.cpp` `parentReaderLoop`: add a `uint32_t copies` parameter.
- [x] Replace `freeRawBuffer` and `delete[] buf` with a shared holder, for example
      `struct SharedBatch { uint8_t* data; uint64_t nbytes; std::atomic<uint32_t> refs; }`. The
      callback argument is a `SharedBatch*` (a raw pointer, so `boost::any` can copy it). The
      callback updates the sent counters (task 4), decrements `refs`, and at zero frees `data`,
      releases the in-flight slot (task 3) and deletes the holder.
- [x] Set `refs = copies` before queuing anything. For each copy, retry `addToSendQueue(data,
      nbytes, 0, 0, 0, &onCopySent, holder)` on `MemoryError` as today. On give-up or a hard
      error, subtract the copies not queued (D7). If that brings `refs` to 0, free and release in
      the reader thread. Then return false.
- [x] Count `Total batches submitted` once per **queued copy**.
- [x] Remove the `--repeat` file-list expansion (`bin/e2sar_root.cpp:616-624`). With `--repeat`
      and no `--parallel`, set `parallel_streams = 1` (D4). Pass `args.repeat` (1 when not given)
      to every `parentReaderLoop` call (`:807-808`).
- [x] Update the comment above the old expansion and the event-number comment (`:148-153`) to
      describe the fan-out.

### 3. In-flight limit (D9)

- [x] Add an in-flight limiter in `bin/e2sar_root.cpp`: `acquire()` blocks while K buffers are in
      flight, `release()` frees one and notifies, and `current()` feeds the report. Create one per
      run, next to the Segmenter.
- [x] `parentReaderLoop`: `acquire()` after reading the size header, before reading the payload.
      Release on every error path that frees the buffer before its copies are queued.
- [x] Add `--max-inflight K` (batches) with the default from D9; reject 0. Banner line:
      `In-flight limit: K batches (M MB)`.
- [x] Check on loopback: `--max-inflight 2 --rate 0.5` completes, the report never shows more
      than 2 in flight, and peak RSS (`/usr/bin/time -l`) stays near the D9 estimate. Compare
      with the current binary at a low rate (e.g. `--toy --files 2 --rate 0.2`), whose RSS should
      grow with the backlog.

### 4. Goodput reporting (D8, D10)

- [x] Add atomic counters `batches_sent` and `bytes_sent` in `bin/e2sar_root.cpp`, updated in
      the per-copy callback, plus `batches_queued` for `Total batches submitted`. Remove
      `global_buffer_id` from the send path.
- [x] Reporter thread started after the Segmenter: wait on a condition variable with an
      `--report-interval` timeout, print the D10 line under `cout_mutex`, then stop and print the
      final line after `stopThreads()`. Errors come from `segmenter->getSendStats().errCnt`
      (atomic, safe to read while sending).
- [x] Add `--report-interval S` (seconds, default 5, 0 = off).
- [x] Rename the child's progress line in `StreamingStats::printProgress()`
      (`src/file_processor.cpp:38-43`) to `Batches read | Physics events read | MB read`.
- [x] Final statistics: add `Total batches sent`, `Total payload sent (MB)`, `Goodput (Gbps)`.
      Keep `Total batches submitted`, `Total UDP packets sent`, `Send errors` and
      `Estimated effective throughput (Gbps)`.

### 5. CLI and defaults (D4, D5)

- [x] `parseArgs()`: remove the `--repeat` + `--parallel` exclusion. Keep the rules that
      `--repeat` requires `--send` and is invalid with `--recv`.
- [x] `numsocks` default per D5, keeping the 128 clamp and the warning.
- [x] Help text: `--repeat` = "send each batch N times (each file is read once)",
      `--parallel` = "files read at a time", and they can be combined. Update the usage lines
      (`:558-567`), which currently say `[--parallel N | --repeat N]`, and document
      `--max-inflight` and `--report-interval`.
- [x] Banner: `Processing F file(s), P at a time, each batch sent N time(s)`.

### 6. `tests/test_loopback.sh`

- [x] Remove the `--repeat`/`--parallel` exclusion and pass both when given.
- [x] Rewrite the repeat check (`:319-347`) to use the renamed `Batches read:` lines: expect
      `NUM_FILES` streams (not `NUM_FILES × N`) with equal counts, and
      `Total batches sent == Total batches submitted == N × Σ batches read`. The receiver's
      file count must equal `Total batches sent`.
- [x] Check that the final `Goodput (Gbps)` line is present and greater than 0. Print it in the
      summary next to `Estimated effective throughput`.
- [x] Add `--max-inflight N` and `--report-interval S` pass-through options.
- [x] Runs, all `--rate 0.5`: `--gluex`, `--toy`, `--gluex --repeat 3`,
      `--gluex --repeat 1` (baseline), `--gluex --repeat 2 --parallel 2 --files 2`,
      `--gluex --repeat 3 --max-inflight 2`, and `--toy --dir-mode --files 2 --repeat 2` (at
      `--rate 0.3` if loopback socket-buffer drops happen, as in the previous spec).
- [x] One-off content check (not added to the script): with `--files 1 --repeat 3`, received
      files come in groups of 3 consecutive event numbers with identical contents (D6).
      `cmp event_k.dat event_{k+1}.dat` on a sample is enough.

### 7. Start scripts

- [x] `scripts/start-gluex-sender.sh` and `scripts/start-gluex-multidata-sender.sh`: remove the
      `--repeat`/`--parallel` exclusion and pass both when both are given. Update the header
      comments: `--repeat` reads each file once, and the CPU cost is P readers, not N.
- [x] No pass-through for `--max-inflight` / `--report-interval` (the defaults apply) unless
      task 10 shows a need. (Not added.)
- [x] Bump `E2SAR_ROOT_VER` in both scripts to the new image tag (task 9).

### 8. Documentation

- [x] `CLAUDE.md`:
  - "Multi-copy sending (`--repeat N`)": the file is read once and fanned out, copies get
    consecutive event numbers, and `--repeat` combines with `--parallel`.
  - Streaming Architecture: the in-flight limit and how back-pressure reaches the readers.
  - "Memory Usage": the send-mode bound `(K + 2P) × bufsize`.
  - Send-side defaults: `numsocks` and `--max-inflight`.
  - The CLI synopsis and key options (`--max-inflight`, `--report-interval`), and the `--repeat`
    row of the loopback options table.
- [x] `README.md` and `scripts/README.md`: option tables and examples.
- [x] `specs/11-09-2026-multi-copy-data-sender.md`: one line under Follow-ups pointing to this
      spec.
- [x] `specs/multidata_scripts.md`: option list and the `--repeat`/`--parallel` rule.

### 9. Version and image

- [x] `VERSION.txt` 0.1.3a12 → 0.1.3a13.
- [x] Build `ibaldin/e2sar-utils:0.1.3a13` (linux/amd64, `--target deploy`) locally, from the
      final code including the `fork()` fix: image ID `sha256:e36f7a7e…`. Checked in the image:
      E2SAR package `0.4.0rc1`; `--max-inflight`, `--report-interval` and `--dry-run` are present;
      `--dry-run --repeat 3 --parallel 2` with 3 files gives 2 at a time, 3 copies, K = 4, 6 send
      sockets; no sendmmsg fallback warning. The Segmenter can't start inside colima
      (`wmem_max` 212992 < 3 MB, as before), so sending was not run in the image.
- [x] Push `ibaldin/e2sar-utils:0.1.3a13` to Docker Hub (done by the user, 2026-12-01; registry
      digest `sha256:e36f7a7e…`, linux/amd64, same as the local build). `:latest` on Docker Hub
      was not updated and still points to an image from 2026-07-22. The start scripts are pinned
      to `0.1.3a13`.

### 10. Validation on the real LB (user-run)

- [ ] Repeat the `--repeat 1, 2, 4` throughput runs from the previous spec's task 9 with the new
      image. Record the periodic goodput lines (rate and `in flight k/K`), sender CPU (`mpstat`)
      and NIC rate (`sar -n DEV 1`). Expect about one busy reader core regardless of N.

## Implementation results (2026-12-01)

Branch `feat/root-read-opt`, commit `f9e4dc7`, merged to `main` in PR #28 (`ee44daa`). Built and
tested natively on macOS (Apple M2 Max, ROOT 6.40.04, E2SAR 0.4.0rc1). The "before" binary is the
`becce53` build, kept in `tmp/bench/before/` (untracked).

### Differences from the plan
- **`--dry-run`** (new, not in the plan) prints the effective files-at-a-time, copies, in-flight
  limit and send sockets, then exits. It needs `--send`. It was added to test the defaults without
  starting a send.
- **Effective P:** the `numsocks` and `--max-inflight` defaults use P = min(`--parallel`, number
  of files). So one file with the default `--parallel 4` gets K = 8, not 8 for 4 unused readers.
- **Queue cap:** `--repeat` is limited to 2047, and `--max-inflight` × `--repeat` to 2047 (the
  E2SAR queue size, now set explicitly as `SEND_QUEUE_SIZE`). The default K is capped to fit; an
  explicit K over the cap is an error. With the limiter in place, `addToSendQueue()` should never
  see a full queue; the `MemoryError` retry stays as a fallback.
- `SendCounters` and `InflightLimiter` are declared before the Segmenter in `main()`, so they
  outlive it (its destructor drains the queue, and those callbacks use them).
- **`cout_mutex` is held across `fork()`.** The goodput reporter thread now runs in the parent
  while children are forked, and it takes `cout_mutex` to print. If it held the mutex at the
  moment of `fork()`, the child would inherit a locked mutex with no thread to unlock it and
  hang on its first `thread_print()`. The parent therefore takes the lock around `fork()`.
  Found in code review; not seen in a test.

### Read-only timing (`e2sar-root` read-only, one file, 3 runs each)
| File | Before (all branches) | After (used branches) | Child peak RSS before → after |
| --- | --- | --- | --- |
| GlueX `030735` (1.82M events) | 5.71–5.78 s wall, 5.40–5.45 s user | 2.40–2.43 s wall, 2.23–2.25 s user (first run 3.67 s, cold) | 377–383 MB → 316–322 MB |
| Toy `dalitz_root_file_0` (2.57M events) | 3.64–3.92 s wall, 3.23–3.29 s user | 1.89–2.02 s wall, 1.68–1.70 s user | 1.56–1.65 GB → 836–865 MB |

Event counts are unchanged (1,822,539 and 2,572,650).

**Toy reader memory:** all 33 toy branches are stored as a single basket covering the whole file
(2.57M entries per basket), so ROOT holds each enabled branch's full unzipped column in memory.
That is why a toy reader peaks near 1.6 GB before branch selection and about 0.85 GB after. The
GlueX branches have about 59k-entry baskets (`AutoFlush` 59368), so its readers stay near 320 MB.
CLAUDE.md's old "~20–30 MB regardless of file size" never covered ROOT's own buffers, so it was
replaced.

### Sender A/B, unlimited rate (GlueX `030735`, 10 MB batches, MTU 9000, `--nosave` receiver)
| Binary | `--repeat` | Wall | User CPU | Sys CPU | Rate (Gbps) | Batches |
| --- | --- | --- | --- | --- | --- | --- |
| before (`becce53`) | 1 | 7.37 s | 11.44 s | 0.84 s | 0.38 (estimated) | 27 |
| before (`becce53`) | 4 | 7.50 s | 28.35 s | 3.32 s | 1.49 (estimated) | 108 |
| after | 1 | 3.82 s | 4.60 s | 0.70 s | 0.96 goodput (0.96 est.) | 27 |
| after | 4 | 3.83 s | 4.65 s | 2.61 s | 3.83 goodput (3.83 est.) | 108 |

At `--repeat 4` the new sender moves 2.6× as much data per second with one-sixth of the user CPU:
it reads the file once (one core) instead of four times. Wall time is set by one read in both
`--repeat` cases, so on loopback the read is still the limit at this file size. These are
loopback numbers on macOS (no sendmmsg); the real-LB runs in task 10 decide what the network can
take.

### Back-pressure: parent memory at a low rate
Two toy files, 1 MB batches, `--rate 0.2`, no receiver, parent RSS sampled every 0.25 s
(`tmp/bench/rss_compare.sh`):

| Binary | Parent peak RSS | Batches |
| --- | --- | --- |
| before (`becce53`) | 627 MB | 630 |
| after (K = 8) | 175 MB | 630 sent |

175 MB is the parent's fixed overhead (the same as `--help`), so the in-flight buffers are not
visible above it. The periodic line showed `in flight 8/8` throughout, as expected for a
send-limited run.

### Loopback tests (`tests/test_loopback.sh`, MTU 9000, 1 MB batches)
| Run | Read × copies = sent | Received | Goodput (Gbps) | In-flight peak | Result |
| --- | --- | --- | --- | --- | --- |
| `--gluex --rate 0.5` | 530 × 1 = 530 | 530 | 0.489 | 7/8 | PASS |
| `--toy --rate 0.5` | 630 × 1 = 630 | 630 | 0.462 | 8/8 | PASS |
| `--gluex --repeat 1 --rate 0.5` | 530 × 1 = 530 | 530 | 0.492 | 8/8 | PASS |
| `--gluex --repeat 3 --rate 0.5` | 530 × 3 = 1590 | 1590 | 0.497 | 4/4 | PASS |
| `--gluex --repeat 2 --parallel 2 --files 2 --rate 0.5` | 530 × 2 = 1060 | 1060 | 0.496 | 4/4 | PASS |
| `--gluex --repeat 3 --max-inflight 2 --rate 0.5` | 530 × 3 = 1590 | 1590 | 0.496 | 2/2 | PASS |
| `--toy --dir-mode --files 2 --repeat 2 --rate 0.5` | 630 × 2 = 1260 | 1260 | 0.471 | 4/4 | PASS |
| `--gluex --rate 0.5 --no-sendmmsg` | 530 × 1 = 530 | 530 | 0.492 | 8/8 | PASS |

`--toy --dir-mode --files 2 --repeat 2` now passes at `--rate 0.5`. In the previous spec it lost
3 of 1260 to receiver socket-buffer drops; the copies of one batch now go out back to back from
one buffer, with at most K batches in flight.

**Rerun after the `fork()`/`cout_mutex` fix**, with fast reporter intervals (0.05–0.2 s) to make a
reporter print overlap a `fork()`: `--gluex` (530/530), `--toy` (630/630), `--gluex --repeat 3`
(1590/1590), `--gluex --repeat 2 --parallel 2 --files 2` (1060/1060),
`--toy --dir-mode --files 4 --parallel 2 --repeat 2` (two rounds, 2520/2520), and
`--gluex --repeat 3 --max-inflight 2` (1590/1590, in-flight peak 2/2). All passed.

**Content check (D6):** one GlueX file, `--repeat 3`, 1 MB batches: 795 files received, all 265
groups of 3 consecutive event numbers identical, no two adjacent groups identical, 265 unique
payloads.

**CLI checks:** `--repeat` without `--send`, with `--recv`, 0 or > 2047; `--max-inflight 0`;
`--repeat 100 --max-inflight 30`; negative `--report-interval`; `--dry-run` without `--send`: all
rejected with clear errors. Defaults (via `--dry-run`, 5 files):

| Options | Files at a time | K (MB at 10 MB) | numsocks |
| --- | --- | --- | --- |
| (none) | 4 | 8 (80) | 4 |
| `--repeat 1` | 1 | 8 (80) | 4 |
| `--repeat 4` | 1 | 4 (40) | 4 |
| `--repeat 4 --parallel 3` | 3 | 6 (60) | 12 |
| `--parallel 6` | 5 (capped by files) | 10 (100) | 5 |
| `--repeat 3 --numsocks 16` | 1 | 12 (120) | 16 |
| `--repeat 200` | 1 | 4 (40) | 128 (clamped) |
| `--repeat 100 --parallel 2` | 2 | 4 (40) | 128 (clamped) |
| `--repeat 2 --max-inflight 7` | 1 | 7 (70) | 4 |

## Not affected

- Receiver path (`receiveEvents`, `initializeReassembler`).
- Read-only mode, except that it gets faster from task 1 and its progress line says "read".
- Wire format and `EventData` classes.
- `--parallel` without `--repeat`, except that it gets faster from task 1 and now has the in-flight
  limit and goodput report.

## Out of scope / follow-ups

- **Read once into memory and replay** (option 3 from the discussion): convert each file to its
  flat `double` buffer once and send repeatedly with no ROOT in the loop. This is worth it only if
  task 10 shows one reader per file still limits throughput.
- Faster `GetEntry()` (`TTreeReader`, `RDataFrame`, bulk I/O, a larger `TTreeCache`). Not
  measured. The branch-selection change is the main gain.
- The in-process Segmenter branch of `RootFileProcessor::process()`
  (`src/file_processor.cpp:114-158`) has no callers (every caller passes `nullptr`), and it still
  passes explicit event numbers, the pattern that caused duplicate event numbers. Remove it in a
  separate cleanup.
