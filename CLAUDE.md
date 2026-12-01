# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

e2sar-utils is a C++ utility library for the EJFAT (Experimental Data Flow Architecture Test) project, focused on processing particle physics data from ROOT files and streaming it over the network via E2SAR segmentation.

**Domain Context:** Particle physics data analysis, specifically Dalitz decay analysis with pions and photons (π+π-γγ events).

## Build System: Meson

This project uses Meson (not CMake). All build configuration is in `meson.build` files.

### Common Build Commands

```bash
# Initial setup or reconfigure after meson.build changes
meson setup --reconfigure build/

# Compile
meson compile -C build/

# Run tests
meson test -C build/

# View all build options
meson configure build/
```

### Build Options (meson.options)
- `enable_tests`: Build tests (default: true)
- `enable_examples`: Build examples (default: false)
- `enable_docs`: Build documentation (default: false)

## Dependencies

### Required at Build Time
- **Boost** (≥1.89.0): Using multiple modules:
  - `program_options`: CLI parsing
  - `url`, `log`, `thread`, `chrono`: Required by E2SAR
- **ROOT** (particle physics library): Discovered via pkg-config, falls back to root-config
  - Components used: Core, RIO, Tree
  - Classes: TFile, TTree, TLorentzVector, TVector3
- **gRPC** (≥1.74.1) and **Protocol Buffers**: For E2SAR communication
- **E2SAR** (≥0.1.5): EJFAT Event Segmentation And Reassembly
  - Installed location: `<your-workspace>/e2sar-install` (set via `PKG_CONFIG_PATH`)
  - Project links against libe2sar.a
  - Requires: Boost.URL, Boost.Log, Boost.Thread, Boost.Chrono

### Dependency Discovery Strategy

**ROOT dependency** uses a two-tier approach in `meson.build`:
1. First tries pkg-config: `dependency('ROOT', method: 'pkg-config', components: ['Core', 'RIO', 'Tree'])`
2. Falls back to root-config if pkg-config fails

**E2SAR dependency** is found via pkg-config using the `.pc` file in the install directory.

## Code Organization

```
include/
  event_data.hpp       # EventData abstract base; DalitzEventData, GluexEventData subclasses
  file_processor.hpp   # CommandLineArgs struct; RootFileProcessor, ToyFileProcessor,
                       #   GluexFileProcessor class hierarchy
  meson.build          # install_headers() for both headers

src/
  event_data.cpp       # appendToBuffer(), fromBuffer(), createLorentzVector()
  file_processor.cpp   # global_buffer_id, cout_mutex; RootFileProcessor::process()
                       #   template method; ToyFileProcessor and GluexFileProcessor hooks
  meson.build          # builds libe2sar_utils (shared library)

bin/
  e2sar_root.cpp       # Signal handling, initializeSegmenter(), initializeReassembler(),
                       #   receiveEvents(), parseArgs(), main()
  meson.build          # builds e2sar-root executable, links against libe2sar_utils

tests/
  test_loopback.sh     # End-to-end integration test (sender + receiver over loopback)
  test_e2sar.cpp       # E2SAR library smoke test
  factored_gluex_analysis.C  # Reference implementation (basis for GluexFileProcessor)
  gluex_event_selection.C    # GlueX event selection with kinematic-fit cuts
  compare_histos.C     # Histogram comparison ROOT macro
  read_dalitz_root.py  # Python reference for Dalitz toy-MC ROOT files
  README.md            # Per-file descriptions
```

## Architecture

### Class Hierarchies

#### EventData (`include/event_data.hpp`, `src/event_data.cpp`)

Abstract base `EventData`:
- `virtual void appendToBuffer(std::vector<double>& buf) const = 0`
- `virtual size_t numDoubles() const = 0`
- `size_t size() const` — non-virtual, returns `numDoubles() * sizeof(double)`

Subclasses:
- **`DalitzEventData`** — 16 doubles (4 particles × 4-vector). Fields: `pi_plus`, `pi_minus`, `gamma1`, `gamma2`. Reads spherical-coordinate branches. Static `fromBuffer(const double*)`.
- **`GluexEventData`** — 19 doubles (16 four-vector + 3 kfit scalars). Fields: `pip`, `pim`, `g1`, `g2`, `imass_kfit`, `imassGG_kfit`, `kfit_prob`. Reads `TLorentzVector*` branches. Static `fromBuffer(const double*)`.

#### RootFileProcessor (`include/file_processor.hpp`, `src/file_processor.cpp`)

Abstract base `RootFileProcessor` (Template Method pattern):
- `process(file_path, tree_name)` — owns the algorithm: file open, batch allocation, E2SAR send/retry loop, statistics. Not overridden.
- Pure-virtual hooks implemented by subclasses: `bindBranches(TTree*)`, `appendEntry(vector<double>&)`, `printSample() const`, `eventSize() const`

Subclasses:
- **`ToyFileProcessor`** — dalitz_root_tree schema, spherical-coord branches (mag/theta/phi), produces `DalitzEventData`
- **`GluexFileProcessor`** — myTree schema, `TLorentzVector*` branches + kfit scalars, produces `GluexEventData`

### Supported Event Schemas

| CLI flag | Tree name | Event type | Doubles/event | Bytes/event |
|----------|-----------|------------|---------------|-------------|
| `--toy` | `dalitz_root_tree` | Dalitz toy-MC (π+π-γγ, spherical coords) | 16 | 128 |
| `--gluex` | `myTree` | GlueX kinematic-fit (π+π-γγ + kfit scalars) | 19 | 152 |

`--toy` and `--gluex` are mutually exclusive; exactly one is required for sender/read-only mode. `--recv` mode is exempt.

### Streaming Architecture

Events are processed in configurable batches to bound memory usage:
- Read N MB of events → serialize to `std::vector<double>` → pass to E2SAR → repeat
- Default batch size: 10 MB
- Memory usage: ~20-30 MB regardless of file size

#### Multi-file parallel sending (`--parallel`)

When sending, files are processed in sequential rounds of up to `--parallel` files at a time (default 4). Within each round:

1. The Segmenter is created once up front (child processes only write to pipes, never call into gRPC, so forking after Segmenter creation is safe).
2. Up to N child processes are forked — one per file in the round. Each child reads its ROOT file and writes serialized batches to a pipe.
3. The parent spawns one reader thread per pipe; each thread calls `addToSendQueue` on the shared Segmenter.
4. When all reader threads finish, child processes are reaped, then the next round begins.
5. After all rounds, `segmenter->stopThreads()` blocks until the send queue is fully drained before stats are printed and the process exits.

**FD accounting:** peak open FDs per round = 2×N (pipe pairs), dropping to N after each fork, then 0 after reader threads return. Total file count never accumulates.

**`--dir` option:** scans the given directory non-recursively for `*.root` files (sorted), populating the file list. Mutually exclusive with positional file arguments.

#### Multi-copy sending (`--repeat N`)

`--repeat N` sends N copies of the data under a single data ID. After the file list is built, `parseArgs()` expands it to `f0×N, f1×N, …` and sets `parallel_streams = N`, so each round of the loop above reads the same file N times concurrently. All copies share one Segmenter, whose own atomic counter assigns event numbers, so `(eventNum, dataId)` stays unique at the reassembler. Separate `e2sar-root` processes would each start event numbers at 0 and collide. `--repeat` requires `--send` and is mutually exclusive with an explicitly given `--parallel`. An explicit `--repeat 1` also sets concurrency to 1 (one file at a time), so it is a true one-copy baseline rather than the `--parallel` default of 4.

**Event numbers:** reader threads call `addToSendQueue(buf, n, 0, ...)` and let the Segmenter assign event numbers. Do not pass explicit numbers from several threads: E2SAR sets them with `userEventNum.exchange(n)` and then `userEventNum++` as two separate steps, so concurrent callers can get duplicate numbers. Those batches then merge or overwrite at the reassembler. `global_buffer_id` now only counts batches for the final statistics.

#### Send-side defaults

- **sendmmsg:** `selectSendOptimizations()` selects `Optimizations::Code::sendmmsg` before the Segmenter is created; if E2SAR lacks it, it warns and continues without optimizations. `--no-sendmmsg` disables it. The Segmenter banner prints `Optimizations: ...`.
- **numsocks:** when `--numsocks` is not given, it defaults to `max(4, N)` where N is the `--repeat` value (if given) or the `--parallel` value; clamped to E2SAR's limit of 128 (an explicit value >128 is an error). numsocks = size of the Segmenter send thread pool.

### Wire Serialization Format

Each event is a flat array of doubles in (E, px, py, pz) order per particle:
```
DalitzEventData: [pip4v][pim4v][g14v][g24v]                           = 16 doubles
GluexEventData:  [pip4v][pim4v][g14v][g24v][imass_kfit][imassGG][prob] = 19 doubles
```

### Command-Line Interface

```
Sender (files): e2sar-root --toy|--gluex --tree <name> --send --uri <ejfat_uri> [--parallel N | --repeat N] [OPTIONS] <file1.root> ...
Sender (dir):   e2sar-root --toy|--gluex --tree <name> --send --uri <ejfat_uri> --dir <dir> [--parallel N | --repeat N] [OPTIONS]
Receiver:       e2sar-root --recv --uri <ejfat_uri> --recv-ip <ip> [OPTIONS]
Read-only:      e2sar-root --toy|--gluex --tree <name> [--dir <dir>] [<file.root> ...]
```

Key options: `--bufsize-mb` (batch size, default 10), `--mtu` (default 1500, max 9000), `--rate` (Gbps), `--withcp` (control plane), `--dir` (directory of ROOT files), `--parallel` (max concurrent streams, default 4), `--repeat` (N concurrent copies of every file; excl. with `--parallel`), `--numsocks` (send threads, default max(4, N)), `--no-sendmmsg` (disable the default sendmmsg optimization).

## Testing

### Test Data
- **Toy MC:** `dalitz_toy_data_0/` — 7 files (`dalitz_root_file_{0..6}.root`), each 543 MB / 2,572,650 events, tree `dalitz_root_tree`
- **GlueX:** `gluex/Reduced_PiPiGG_Tree_030735.root` — tree `myTree`

### Common Test Commands

```bash
# E2SAR smoke test
./build/tests/test-e2sar

# Read-only (verify processing, no network)
./build/bin/e2sar-root --toy  --tree dalitz_root_tree dalitz_toy_data_0/dalitz_root_file_0.root
./build/bin/e2sar-root --toy  --tree dalitz_root_tree --dir dalitz_toy_data_0/
./build/bin/e2sar-root --gluex --tree myTree gluex/Reduced_PiPiGG_Tree_030735.root

# Loopback integration test (REQUIRED after code changes to bin/ or src/)
./tests/test_loopback.sh --toy
./tests/test_loopback.sh --gluex

# With custom options (rate-limit to 0.5 Gbps avoids UDP loss on loopback)
./tests/test_loopback.sh --toy --timeout 120 --bufsize 2 --files 3 --rate 0.5

# Multi-copy: 3 concurrent copies of the GlueX file under one data ID
./tests/test_loopback.sh --gluex --repeat 3 --rate 0.5

# Directory mode: 7 real files, 3 at a time
./tests/test_loopback.sh --toy --dir-mode --files 7 --parallel 3 --rate 0.5 --timeout 300 --bufsize 2
```

### Loopback Test Options

| Option | Default | Description |
|--------|---------|-------------|
| `--toy` / `--gluex` | `--toy` | Event schema and data file selection |
| `--timeout N` | 30 | Receiver wait time in seconds |
| `--bufsize N` | 1 | Batch size in MB |
| `--mtu N` | 9000 | MTU size (jumbo frames) |
| `--files N` | 2 | Number of file streams (repeated same file, or symlinks in dir mode) |
| `--parallel N` | not passed | Pass `--parallel N` to the sender (sender default 4) |
| `--repeat N` | not passed | Pass `--repeat N` to the sender; checks N streams per file with equal batch counts and an N× total. Excl. with `--parallel` |
| `--dir-mode` | false | Use `--dir` + symlinks instead of positional file list |
| `--rate R` | -1.0 | Send rate in Gbps (-1 = no limit; use 0.5 to avoid loopback UDP loss) |
| `--numsocks N` | not passed | Pass `--numsocks N` to the sender (sender default max(4, N)) |
| `--no-sendmmsg` | false | Pass `--no-sendmmsg` to the sender (A/B comparison) |
| `--dataid N` | 0 | Data ID passed to Segmenter |

The loopback URI uses `data=127.0.0.1:19522`. Since E2SAR 0.4, a data address without a port means the whole 16384–32767 range, and the Segmenter would send to ports the receiver doesn't listen on.

Multi-stream runs with file saving can still lose a few batches. macOS counts these as UDP "dropped due to full socket buffers" (`netstat -s -p udp`), and `main` behaves the same way.

## Adding New Event Types

1. Add a new subclass of `EventData` in `include/event_data.hpp` and `src/event_data.cpp` with `appendToBuffer()`, `fromBuffer()`, and `numDoubles()`.
2. Add a new subclass of `RootFileProcessor` in `include/file_processor.hpp` and `src/file_processor.cpp` implementing `bindBranches()`, `appendEntry()`, `printSample()`, and `eventSize()`.
3. Add a mutually exclusive `--newschema` CLI flag in `bin/e2sar_root.cpp` and a `make_unique<NewSchemaFileProcessor>` branch in `main()`.
4. Update `tests/test_loopback.sh` to handle the new `--newschema` option.

## iri-run Subproject

Located in `iri-run/`. A Python package providing two CLI tools for submitting and monitoring SLURM jobs on NERSC Perlmutter via the IRI (Integrated Research Infrastructure) REST API.

### CLI Entry Points

- **`iri-run`** (`iri_run/cli.py`): Full-control job submission. Accepts all PSI/J `JobSpec` parameters directly.
- **`iri-bash`** (`iri_run/bash.py`): Simplified tool that wraps a shell command in `bash -c "..."` and submits it to the `cron` QOS on a login node. Creates a per-invocation working directory at `/global/cfs/cdirs/{account}/iri-bash/{uuid}/` for stdout/stderr capture. `iri-bash reap <uuid>` fetches output and removes the directory.

### Architecture

- **`api.py`**: Thin `requests`-based client over `https://api.iri.nersc.gov/api/v1`. All filesystem endpoints are async (return `TaskSubmitResponse`); the client polls `GET /task/{task_id}` until completion.
- **Authentication**: Globus OAuth2. Tokens are read from the globus-cli SQLite DB at `~/.globus/cli/storage.db` using namespace `"userprofile/production"`. On first run, `load_token()` triggers `globus login` / `globus session consent` automatically.
- **Resource ID**: `perlmutter` for all Perlmutter endpoints.
- **Preferred QOS for automation**: `cron` (login node, free, 24h max) or `workflow` (1/4 login node, 90-day max).

### Key NERSC Conventions

- **Account**: pass via `-A <your-account>`; the default placeholder `myproject` must be overridden
- **Working dir**: `/global/cfs/cdirs/<your-account>/<project-dir>/`
- **Job logs**: `/global/cfs/cdirs/<your-account>/<project-dir>/runs/slurm-<ID>.out/.err`
- Do **not** use `/tmp` — it is node-local and unreliable behind API fanout.

### Build and Test

```bash
cd iri-run/
python3 -m venv e2sar-utils && . e2sar-utils/bin/activate
pip install -e .          # installs iri-run and iri-bash CLI tools
pytest tests/             # run the test suite
```

Dependencies: `requests>=2.28`, `globus-sdk>=3.0`, Python >= 3.9.

## Performance Characteristics

### Memory Usage
- 10 MB batches (default): ~20-30 MB total
- 1 MB batches: ~5-10 MB
- Memory is independent of file size due to streaming architecture

### Batch Size Calculations
```
Toy (128 bytes/event):  1 MB = 8,192 events;  10 MB = 81,920 events
GlueX (152 bytes/event): 1 MB = 6,898 events; 10 MB = 68,985 events
```

### E2SAR Buffer Packing
```
MTU 1500:  max payload ≈ 1472 bytes → ~11 toy events/frame
MTU 9000:  max payload ≈ 8972 bytes → ~70 toy events/frame
```

## Project Context: EJFAT/e2sar

This utility is part of the EJFAT (Experimental Data Flow Architecture Test) project ecosystem for streaming particle physics event data over high-speed networks.

**Data flow:**
```
ROOT files → RootFileProcessor (branch reading + serialization)
           → std::vector<double> batches
           → E2SAR Segmenter (MTU-sized UDP frames)
           → Load balancer → Data plane endpoints
           → E2SAR Reassembler → event files on disk
```
