# e2sar-utils

- A C++ utility (`e2sar_root`) for reading particle physics ROOT files and streaming event data over the network via E2SAR segmentation. Can use simluated Dalitz or GlueX data and extract different types of physics events and send them on the wire. The receive end is for testing only - simply saves every EJFAT event (containing multiple physics events) into a file. 
- sbatch scripts to launch HAIDIS training
- iri-run set of utilities to use IRI APIs to launch jobs on DOE resources

## Supported Event Schemas

| Flag | Tree name | Event type | Doubles/event |
|------|-----------|------------|---------------|
| `--toy` | `dalitz_root_tree` | Dalitz toy-MC (π+π-γγ, spherical coords) | 16 |
| `--gluex` | `myTree` | GlueX kinematic-fit (π+π-γγ + kfit scalars) | 19 |

**Exactly one of `--toy` or `--gluex` is required** for any sender or read-only invocation.

## e2sar_root Dependencies

### Build Dependencies
- C++17 compatible compiler
- Meson build system (>= 0.55.0)
- Boost (>= 1.89.0)
- pthreads

### Runtime Dependencies
- gRPC (>= 1.74.1)
- Protocol Buffers
- ROOT (particle physics library)
- E2SAR (>= 0.1.5)

## Building e2sar_root

```bash
# Configure the build
meson setup build/

# Compile
meson compile -C build/

# Run tests (if enabled)
meson test -C build/

# Install
meson install -C build/
```

## e2sar_root usage

```
Sender (files): e2sar-root --toy|--gluex --tree <name> --send --uri <uri> [--parallel P] [--repeat N] [OPTIONS] <file1.root> ...
Sender (dir):   e2sar-root --toy|--gluex --tree <name> --send --uri <uri> --dir <dir> [--parallel P] [--repeat N] [OPTIONS]
Receiver:       e2sar-root --recv --uri <uri> [--recv-ip <ip>] [OPTIONS]
Read-only:      e2sar-root --toy|--gluex --tree <name> [--dir <dir>] [<file.root> ...]
```

### Key Options

| Option | Default | Description |
|--------|---------|-------------|
| `--toy` | — | Use Dalitz toy-MC schema |
| `--gluex` | — | Use GlueX kinematic-fit schema |
| `-t, --tree <name>` | — | ROOT tree name to read |
| `-s, --send` | false | Enable E2SAR network sending |
| `-r, --recv` | false | Enable E2SAR network receiving |
| `-u, --uri <uri>` | — | EJFAT URI |
| `--dir <path>` | — | Directory of `*.root` files (alternative to positional files) |
| `--parallel P` | 4 (1 with `--repeat`) | Number of files read at a time when sending |
| `--repeat N` | — | Send N copies of the data: each file is read once and every batch is sent N times through one Segmenter, so event numbers stay unique under a single data ID. Without `--parallel`, files are read one at a time, so `--repeat 1` is a one-copy baseline. Requires `--send`; can be combined with `--parallel` |
| `--bufsize-mb N` | 10 | Batch size in MB |
| `--mtu N` | 1500 | MTU in bytes (max: 9000) |
| `--rate R` | 1.0 | Send rate in Gbps (negative = no limit) |
| `--numsocks N` | max(4, P × N) | Number of Segmenter send sockets/threads, where P is the number of files read at a time and N the `--repeat` value (max 128) |
| `--max-inflight K` | max(4, 2P, 2⌈numsocks/N⌉) | Maximum batches queued for sending and not yet sent. Readers wait when it is reached, so a slow network slows reading and no new files are opened. K × N must stay within 2047 (the default is capped to fit) |
| `--report-interval S` | 5 | Seconds between `[Send]` goodput lines while sending (0 = final line only) |
| `--dry-run` | false | Print the effective sender settings (files at a time, copies, send sockets, in-flight limit) and exit |
| `--no-sendmmsg` | false | Disable the `sendmmsg` send optimization (selected by default; falls back with a warning if E2SAR was built without it) |
| `--dataid N` | 0 | Data ID passed to E2SAR Segmenter |
| `--recv-ip <ip>` | — | IP address for receiver |
| `--eventsrcid N` | 1 | Event source ID passed to E2SAR Segmenter |
| `--recv-port N` | 19522 | Starting UDP port for receiver |
| `--recv-threads N` | 1 | Number of reassembler receive threads (one UDP port each) |
| `--recv-bufsize-mb N` | 3 | Socket receive buffer per UDP port, in MB. Must not exceed `net.core.rmem_max`; checked before the worker registers with the LB. Raise it (e.g. 64) for unpaced senders: the 3 MB default overflows at about 5–6 Gbps bursts |
| `--recvmmsg` | false | Receive many packets per system call (E2SAR `recvmmsg` optimization; Linux only) |
| `--recv-batch N` | 100 | Packets per `recvmmsg` call (with `--recvmmsg`) |
| `-o, --output-pattern` | `event_{:08d}.dat` | Output filename pattern for received events |
| `--event-timeout N` | 500 | Reassembly timeout in ms |
| `--nosave` | false | Count received batches only; do not write event files |
| `-c, --withcp` | false | Enable control plane interactions |
| `--send-ip <ip>` | — | Sender IP to register with load balancer (auto-detected if omitted) |
| `-v, --novalidate` | false | Skip SSL certificate validation for gRPC/control-plane |

### Examples

```bash
# Read-only (verify file, no network)
./build/bin/e2sar-root --toy  --tree dalitz_root_tree file.root
./build/bin/e2sar-root --gluex --tree myTree file.root

# Read-only from a directory of ROOT files
./build/bin/e2sar-root --toy --tree dalitz_root_tree --dir data/

# Send a list of files (up to 4 in parallel by default)
./build/bin/e2sar-root --toy -t dalitz_root_tree --send \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --bufsize-mb 5 file0.root file1.root file2.root

# Send all ROOT files from a directory, 8 at a time
./build/bin/e2sar-root --toy -t dalitz_root_tree --send \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --dir data/ --parallel 8 --mtu 9000

# Send 3 copies of a GlueX dataset under one data ID
# (each file is read once and every batch is sent 3 times; numsocks defaults to max(4, 3) = 4)
./build/bin/e2sar-root --gluex -t myTree --send \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --dir data/ --repeat 3 --mtu 9000

# Same, reading 2 files at a time (numsocks defaults to max(4, 2 x 3) = 6)
./build/bin/e2sar-root --gluex -t myTree --send \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --dir data/ --repeat 3 --parallel 2 --mtu 9000

# Send GlueX data with jumbo frames, rate-limited
./build/bin/e2sar-root --gluex -t myTree --send \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --mtu 9000 --rate 5.0 file.root

# Receive events
./build/bin/e2sar-root --recv \
  -u "ejfat://token@host:port/lb/1?data=ip:port" \
  --recv-ip 127.0.0.1 -o output_{:06d}.dat
```

### `--dir`, `--parallel` and `--repeat`

`--dir <path>` scans the directory non-recursively for `*.root` files (sorted alphabetically) and uses them as the file list. It is mutually exclusive with positional file arguments.

`--parallel P` (default: 4) caps how many files are read at a time. Files are processed in sequential rounds of P: each round forks P child processes (one per file), sends their data through a shared Segmenter, then reaps all children before starting the next round. After all rounds complete, `stopThreads()` ensures the send queue is fully drained before the process exits.

`--repeat N` sends every batch N times. Each file is still read once: the parent queues the same buffer N times and frees it after the last copy is sent. Each copy gets its own event number, so the copies of one batch have consecutive event numbers and count as separate events at the load balancer and the reassembler.

### Back-pressure, goodput and memory

The sender limits how many batches are in flight: queued for sending and not yet sent (`--max-inflight`). When the limit is reached, the parent stops taking batches off the pipes, the child processes stop reading ROOT, and the next round of files waits. Sender memory stays at about (K + 2P) × `--bufsize-mb` above the fixed overhead of the libraries (about 175 MB on macOS), whatever the file size or send rate.

While sending, the parent prints a goodput line every `--report-interval` seconds and a final one at the end:

```
[Send] 10.0 s | batches sent 590 (+120) | 590.0 MB | goodput 0.50 Gbps (last 2.0 s), 0.49 Gbps avg | in flight 4/4 | errors 0
```

Goodput counts the payload of batches E2SAR has finished sending (headers excluded). If `in flight` stays at the limit, sending is the bottleneck; if it stays near 0, reading is. The child processes print `Batches read | Physics events read | MB read` lines, which count reading only. The final statistics include `Total batches sent`, `Total payload sent (MB)` and `Goodput (Gbps)`.

```bash
# Process 7 files in rounds of 3 (rounds: 3+3+1)
./build/bin/e2sar-root --toy -t dalitz_root_tree --send \
  -u "ejfat://..." --dir data/ --parallel 3 --rate 0.5
```

## e2sar_root testing

After making code changes, always run the loopback integration test:

```bash
# Default (toy schema, 2 files, parallel=4, rate=unlimited)
./tests/test_loopback.sh --toy

# Rate-limited to avoid UDP loss on loopback (recommended)
./tests/test_loopback.sh --toy --rate 0.5 --timeout 120

# Test directory mode: 7 files processed 3 at a time
./tests/test_loopback.sh --toy --dir-mode --files 7 --parallel 3 \
  --rate 0.5 --timeout 300 --bufsize 2

# GlueX schema
./tests/test_loopback.sh --gluex --rate 0.5 --timeout 120
```

The test script starts a receiver on the loopback interface, runs the sender, waits for all events to arrive, then reports PASS/FAIL.

**Test script options:**

| Option | Default | Description |
|--------|---------|-------------|
| `--toy` / `--gluex` | `--toy` | Event schema |
| `--files N` | 2 | Number of file streams |
| `--parallel N` | not passed | Files read at a time (`--parallel` passed to sender) |
| `--repeat N` | not passed | Copies of every batch (`--repeat` passed to sender); checks N × batches read were sent |
| `--dir-mode` | false | Use `--dir` with symlinks instead of positional files |
| `--bufsize N` | 1 | Batch size in MB |
| `--mtu N` | 9000 | MTU size |
| `--rate R` | -1.0 | Send rate in Gbps (-1 = no limit) |
| `--numsocks N` | not passed | Segmenter send sockets (sender default max(4, P × N)) |
| `--max-inflight N` | not passed | In-flight batch limit passed to the sender |
| `--report-interval S` | not passed | Goodput line interval passed to the sender |
| `--dataid N` | 0 | Data ID |
| `--timeout N` | 30 | Receiver wait time in seconds |

> **Note on UDP loss:** At uncapped rate (`--rate -1`), the loopback socket buffer can overflow and drop packets, causing reassembly failures. Use `--rate 0.5` for reliable loopback tests.

## e2sar_root Build Options

### Available Options

- `enable_tests`: Build and run tests (default: true)
- `enable_examples`: Build example programs (default: false)
- `enable_docs`: Build documentation (default: false)

### Setting Options

**During initial setup:**
```bash
meson setup build/ -Denable_tests=false -Denable_examples=true
```

**After setup (reconfigure existing build):**
```bash
meson configure build/ -Denable_tests=false -Denable_examples=true
```

**View all options and current values:**
```bash
meson configure build/
```

**Common built-in Meson options:**
```bash
# Change build type (debug, debugoptimized, release)
meson setup build/ -Dbuildtype=release

# Change C++ standard
meson setup build/ -Dcpp_std=c++20

# Combine multiple options
meson setup build/ -Dbuildtype=release -Denable_tests=false -Dcpp_std=c++20
```

After reconfiguring, recompile with:
```bash
meson compile -C build/
```

## Scripts

Helper scripts for running GlueX senders and analyzing reader output. See [scripts/README.md](scripts/README.md) for full documentation.

## IRI-run

A set of python utilities for launching and monitoring jobs on DOE resources via IRI APIs. More information in the [iri-run/README.md](iri-run/README.md). It has its own build and test structures.

```bash
cd iri-run/
python3 -m venv e2sar-utils && . e2sar-utils/bin/activate
pip install -e .
```

## Project Structure

```
.
├── include/                  # Public headers (installed under e2sar-utils/)
│   ├── event_data.hpp        # EventData, DalitzEventData, GluexEventData
│   └── file_processor.hpp   # CommandLineArgs, RootFileProcessor hierarchy
├── src/                      # Library sources → libe2sar_utils
│   ├── event_data.cpp        # appendToBuffer / fromBuffer / createLorentzVector
│   └── file_processor.cpp   # RootFileProcessor::process() template method + hooks
├── bin/                      # Executable entry point → e2sar-root
│   └── e2sar_root.cpp        # Signal handling, segmenter/reassembler init, main()
├── scripts/                  # Operational helper scripts
│   ├── start-gluex-sender.sh # Loop-send GlueX data via podman (production/test LBs)
│   ├── stop-gluex-sender.sh  # Gracefully stop a running sender loop
│   ├── gluex-reader.py       # Read ERSAP shared-memory output; save CSV or histograms
│   └── plot_rate.py          # Plot throughput comparison across gluex-reader log files
├── tests/                    # Integration tests and ROOT analysis macros
│   └── README.md             # Per-file descriptions
├── iri-run/                  # Python CLI tools for IRI API job submission (own build/tests)
│   ├── src/iri_run/
│   │   ├── api.py            # IRI REST API client (requests + Globus auth)
│   │   ├── cli.py            # iri-run CLI entry point
│   │   └── bash.py           # iri-bash CLI entry point
│   ├── tests/                # pytest test suite
│   ├── pyproject.toml        # Python packaging (setuptools)
│   └── CONTEXT.md            # API reference and project context
├── docs/                     # Documentation
└── build/                    # Build directory (generated)
```

## License

TBD
