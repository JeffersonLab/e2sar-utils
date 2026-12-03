#!/bin/bash
#
# Loopback test for e2sar-root sender/receiver
#
# This script tests the complete data pipeline:
# 1. Starts a receiver listening on loopback interface
# 2. Runs the sender with parallel file processing
# 3. Verifies all buffers were received
# 4. Reports success/failure
#
# Usage: ./tests/test_loopback.sh [options]
#
# Options:
#   --toy              Use Dalitz toy-MC schema (default)
#   --gluex            Use GlueX kinematic-fit schema
#   --timeout N        Receiver timeout in seconds (default: 30)
#   --bufsize N        Batch size in MB (default: 1)
#   --mtu N            MTU size (default: 9000)
#   --files N          Number of file entries (default: 2; same file repeated N times)
#   --parallel N       Pass --parallel N to the sender: files read at a time
#                      (default: not passed -> sender default 4, or 1 with --repeat)
#   --repeat N         Pass --repeat N to the sender: each file is read once and every
#                      batch is sent N times (expects N x batches read)
#   --dir-mode         Use --dir instead of positional file list
#   --dataid N         Data ID passed to E2SAR Segmenter (default: 0)
#   --rate R           Send rate in Gbps passed to Segmenter (default: -1.0 = no limit)
#   --numsocks N       Pass --numsocks N to the sender (default: not passed -> max(4, P x N))
#   --max-inflight N   Pass --max-inflight N to the sender (default: not passed)
#   --report-interval S  Pass --report-interval S to the sender (default: not passed -> 5)
#   --no-sendmmsg      Pass --no-sendmmsg to the sender (A/B against the sendmmsg default)
#   --nosave           Pass --nosave to receiver; verify by log instead of file count
#   --recv-opts "..."  Extra options for the receiver, e.g. "--recv-bufsize-mb 6"
#   --help             Show this help message
#

set -e

# Default configuration
TIMEOUT=30
BUFSIZE_MB=1
MTU=9000
NUM_FILES=2
PARALLEL=""     # empty = don't pass --parallel (sender default applies)
REPEAT=""       # empty = don't pass --repeat
DIR_MODE=false
LINK_DIR=""
DATAID=0
RATE=-1.0
NUM_SOCKS=""    # empty = don't pass --numsocks (sender picks max(4, P x N))
MAX_INFLIGHT="" # empty = don't pass --max-inflight
REPORT_INTERVAL="" # empty = don't pass --report-interval
NO_SENDMMSG=false
NOSAVE=false
RECV_OPTS=""    # extra receiver options (word-split)
SCHEMA=toy   # toy | gluex
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$PROJECT_ROOT/build"
EXECUTABLE="$BUILD_DIR/bin/e2sar-root"
OUTPUT_DIR=$(mktemp -d)
RECV_LOG="$OUTPUT_DIR/receiver.log"
SEND_LOG="$OUTPUT_DIR/sender.log"

# EJFAT URI for loopback testing (no control plane). The data port must be explicit:
# since E2SAR 0.4 a data address without a port means the whole 16384-32767 range, and
# the Segmenter would spread its send sockets over ports the receiver isn't bound to.
EJFAT_URI='ejfat://token@127.0.0.1:18347/lb/0?sync=127.0.0.1&data=127.0.0.1:19522'

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

usage() {
    head -34 "$0" | tail -31
    exit 0
}

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

cleanup() {
    log_info "Cleaning up..."

    # Kill receiver if still running
    if [[ -n "$RECV_PID" ]] && kill -0 "$RECV_PID" 2>/dev/null; then
        kill -INT "$RECV_PID" 2>/dev/null || true
        wait "$RECV_PID" 2>/dev/null || true
    fi

    # Remove symlink dir created for --dir-mode
    if [[ -n "$LINK_DIR" ]]; then
        rm -rf "$LINK_DIR" 2>/dev/null || true
    fi

    # Remove event files
    rm -f "$OUTPUT_DIR"/event_*.dat 2>/dev/null || true

    # Keep logs on failure, remove on success
    if [[ "$TEST_PASSED" == "true" ]]; then
        rm -rf "$OUTPUT_DIR"
    else
        log_warn "Logs preserved in: $OUTPUT_DIR"
    fi
}

trap cleanup EXIT

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --toy)
            SCHEMA=toy
            shift
            ;;
        --gluex)
            SCHEMA=gluex
            shift
            ;;
        --timeout)
            TIMEOUT="$2"
            shift 2
            ;;
        --bufsize)
            BUFSIZE_MB="$2"
            shift 2
            ;;
        --mtu)
            MTU="$2"
            shift 2
            ;;
        --files)
            NUM_FILES="$2"
            shift 2
            ;;
        --dataid)
            DATAID="$2"
            shift 2
            ;;
        --rate)
            RATE="$2"
            shift 2
            ;;
        --numsocks)
            NUM_SOCKS="$2"
            shift 2
            ;;
        --nosave)
            NOSAVE=true
            shift
            ;;
        --recv-opts)
            RECV_OPTS="$2"
            shift 2
            ;;
        --parallel)
            PARALLEL="$2"
            shift 2
            ;;
        --repeat)
            REPEAT="$2"
            shift 2
            ;;
        --max-inflight)
            MAX_INFLIGHT="$2"
            shift 2
            ;;
        --report-interval)
            REPORT_INTERVAL="$2"
            shift 2
            ;;
        --no-sendmmsg)
            NO_SENDMMSG=true
            shift
            ;;
        --dir-mode)
            DIR_MODE=true
            shift
            ;;
        --help)
            usage
            ;;
        *)
            log_error "Unknown option: $1"
            usage
            ;;
    esac
done

# Resolve schema-specific defaults
if [[ "$SCHEMA" == "gluex" ]]; then
    TEST_DATA="${TEST_DATA:-$PROJECT_ROOT/gluex/Reduced_PiPiGG_Tree_030735.root}"
    TREE_NAME="${TREE_NAME:-myTree}"
else
    TEST_DATA="${TEST_DATA:-$PROJECT_ROOT/dalitz_toy_data_0/dalitz_root_file_0.root}"
    TREE_NAME="${TREE_NAME:-dalitz_root_tree}"
fi

# Verify prerequisites
log_info "Checking prerequisites..."

if [[ ! -x "$EXECUTABLE" ]]; then
    log_error "Executable not found: $EXECUTABLE"
    log_error "Please build the project first: meson compile -C build/"
    exit 1
fi

if [[ ! -f "$TEST_DATA" ]]; then
    log_error "Test data not found: $TEST_DATA"
    log_error "Expected $SCHEMA data at that path"
    exit 1
fi

# Build file list for sender
FILE_ARGS=""
for ((i=0; i<NUM_FILES; i++)); do
    FILE_ARGS="$FILE_ARGS $TEST_DATA"
done

log_info "Test configuration:"
echo "  Schema:      $SCHEMA"
echo "  Executable:  $EXECUTABLE"
echo "  Test data:   $TEST_DATA"
echo "  Tree:        $TREE_NAME"
echo "  Files:       $NUM_FILES"
echo "  Parallel:    ${PARALLEL:-(sender default)}"
echo "  Repeat:      ${REPEAT:-(not set)}"
echo "  Dir mode:    $DIR_MODE"
echo "  Batch size:  $BUFSIZE_MB MB"
echo "  MTU:         $MTU"
echo "  Rate:        $RATE Gbps"
echo "  Num sockets: ${NUM_SOCKS:-(sender default)}"
echo "  Max inflight: ${MAX_INFLIGHT:-(sender default)}"
echo "  No sendmmsg: $NO_SENDMMSG"
echo "  Data ID:     $DATAID"
echo "  No-save:     $NOSAVE"
echo "  Recv opts:   ${RECV_OPTS:-(none)}"
echo "  Timeout:     $TIMEOUT seconds"
echo "  Output dir:  $OUTPUT_DIR"
echo ""

# Start receiver in background
log_info "Starting receiver..."
cd "$OUTPUT_DIR"

NOSAVE_ARG=""
[[ "$NOSAVE" == "true" ]] && NOSAVE_ARG="--nosave"

"$EXECUTABLE" -r \
    -u "$EJFAT_URI" \
    --recv-ip 127.0.0.1 \
    --dataid "$DATAID" \
    -o "event_{:08d}.dat" \
    $NOSAVE_ARG \
    $RECV_OPTS \
    > "$RECV_LOG" 2>&1 &

RECV_PID=$!
log_info "Receiver started with PID: $RECV_PID"

# Wait for receiver to initialize
sleep 2

# Verify receiver is running
if ! kill -0 "$RECV_PID" 2>/dev/null; then
    log_error "Receiver failed to start. Log:"
    cat "$RECV_LOG"
    exit 1
fi

# Start sender
log_info "Starting sender with $NUM_FILES file(s), ${PARALLEL:-default} at a time, ${REPEAT:-1} copies each..."
cd "$PROJECT_ROOT"

if [[ "$DIR_MODE" == "true" ]]; then
    # Create a temp dir of symlinks so --dir mode can be exercised
    LINK_DIR=$(mktemp -d)
    for ((i=0; i<NUM_FILES; i++)); do
        ln -s "$TEST_DATA" "$LINK_DIR/file_$(printf '%03d' $i).root"
    done
    SEND_FILE_ARGS="--dir $LINK_DIR"
    log_info "Dir mode: created $NUM_FILES symlink(s) in $LINK_DIR"
else
    SEND_FILE_ARGS="$FILE_ARGS"
fi

# Pass concurrency/socket options only when explicitly requested, so the sender's
# own defaults (numsocks = max(4, P x N), in-flight limit) are exercised otherwise.
EXTRA_SEND_ARGS=()
[[ -n "$PARALLEL" ]]  && EXTRA_SEND_ARGS+=(--parallel "$PARALLEL")
[[ -n "$REPEAT" ]]    && EXTRA_SEND_ARGS+=(--repeat "$REPEAT")
[[ -n "$NUM_SOCKS" ]] && EXTRA_SEND_ARGS+=(--numsocks "$NUM_SOCKS")
[[ -n "$MAX_INFLIGHT" ]] && EXTRA_SEND_ARGS+=(--max-inflight "$MAX_INFLIGHT")
[[ -n "$REPORT_INTERVAL" ]] && EXTRA_SEND_ARGS+=(--report-interval "$REPORT_INTERVAL")
[[ "$NO_SENDMMSG" == "true" ]] && EXTRA_SEND_ARGS+=(--no-sendmmsg)

SEND_EXIT=0
"$EXECUTABLE" "--$SCHEMA" -s \
    -u "$EJFAT_URI" \
    --tree "$TREE_NAME" \
    --bufsize-mb "$BUFSIZE_MB" \
    --mtu "$MTU" \
    --dataid "$DATAID" \
    --rate "$RATE" \
    "${EXTRA_SEND_ARGS[@]}" \
    $SEND_FILE_ARGS \
    > "$SEND_LOG" 2>&1 || SEND_EXIT=$?

if [[ $SEND_EXIT -ne 0 ]]; then
    log_error "Sender failed with exit code: $SEND_EXIT"
    log_error "Sender log:"
    cat "$SEND_LOG"
    exit 1
fi

log_info "Sender completed successfully"

# Extract sender statistics
BUFFERS_QUEUED=$(grep "Total batches submitted:" "$SEND_LOG" | awk '{print $NF}')
BUFFERS_SENT=$(grep "Total batches sent:" "$SEND_LOG" | awk '{print $NF}')
SEND_ERRORS=$(grep "Send errors:" "$SEND_LOG" | awk '{print $NF}')
GOODPUT=$(grep "^Goodput (Gbps):" "$SEND_LOG" | awk '{print $NF}')
THROUGHPUT=$(grep "Estimated effective throughput" "$SEND_LOG" | awk '{print $NF}')
SEND_SOCKS=$(awk '/^  Send sockets:/{print $NF}' "$SEND_LOG" | tail -1)
SEND_OPTS=$(awk '/^  Optimizations:/{print $NF}' "$SEND_LOG" | tail -1)
INFLIGHT_LIMIT=$(awk '/^In-flight limit:/{print $3}' "$SEND_LOG" | tail -1)
# Highest "in flight k/K" seen in the periodic and final [Send] lines.
INFLIGHT_PEAK=$(awk '/^\[Send\]/ { for (i = 1; i < NF; i++) if ($i == "flight") { split($(i+1), a, "/"); if (a[1] > m) m = a[1] } } END { print m + 0 }' "$SEND_LOG")
# Each child stream prints "[File i]   Batches read: N | ..." progress lines; the last
# one per stream index is its final count of batches read from that file.
STREAM_BATCHES=$(awk '/^\[File [0-9]+\] +Batches read:/ { last[$2] = $5 } END { for (k in last) print last[k] }' "$SEND_LOG")
BATCHES_READ=$(echo "$STREAM_BATCHES" | awk '{ s += $1 } END { print s + 0 }')

log_info "Sender stats: $BATCHES_READ batches read, $BUFFERS_QUEUED queued, $BUFFERS_SENT sent, $SEND_ERRORS errors"
log_info "Sender rates: goodput ${GOODPUT:-?} Gbps, estimated throughput ${THROUGHPUT:-?} Gbps"
log_info "Sender config: send sockets=${SEND_SOCKS:-?}, optimizations=${SEND_OPTS:-?}, in flight peak ${INFLIGHT_PEAK}/${INFLIGHT_LIMIT:-?}"

# Send accounting: every file is read once (NUM_FILES streams with equal counts, since
# they are all the same file), every batch is sent REPEAT times, and every queued copy
# must have been sent.
SEND_CHECK_OK=true
COPIES=${REPEAT:-1}
NUM_STREAMS=$(echo "$STREAM_BATCHES" | grep -c . || true)
UNIQUE_COUNTS=$(echo "$STREAM_BATCHES" | sort -u | grep -c . || true)
EXPECTED_TOTAL=$(( BATCHES_READ * COPIES ))
log_info "Send check: $NUM_STREAMS stream(s) (expected $NUM_FILES), $BATCHES_READ batches read x $COPIES = $EXPECTED_TOTAL expected sent"
if [[ "$NUM_STREAMS" -ne "$NUM_FILES" ]]; then
    log_error "Expected $NUM_FILES reader streams, saw $NUM_STREAMS"
    SEND_CHECK_OK=false
fi
if [[ "$UNIQUE_COUNTS" -ne 1 ]]; then
    log_error "Streams read different batch counts: $(echo $STREAM_BATCHES)"
    SEND_CHECK_OK=false
fi
if [[ "$BUFFERS_QUEUED" -ne "$EXPECTED_TOTAL" ]] || [[ "$BUFFERS_SENT" -ne "$EXPECTED_TOTAL" ]]; then
    log_error "Expected $EXPECTED_TOTAL batches queued and sent, sender reports $BUFFERS_QUEUED queued / $BUFFERS_SENT sent"
    SEND_CHECK_OK=false
fi
if ! awk -v g="${GOODPUT:-0}" 'BEGIN { exit !(g > 0) }'; then
    log_error "Final goodput line missing or zero: '${GOODPUT}'"
    SEND_CHECK_OK=false
fi
if [[ -n "$INFLIGHT_LIMIT" ]] && [[ "$INFLIGHT_PEAK" -gt "$INFLIGHT_LIMIT" ]]; then
    log_error "In-flight peak $INFLIGHT_PEAK exceeds the limit $INFLIGHT_LIMIT"
    SEND_CHECK_OK=false
fi

# Wait for receiver to process remaining data (with timeout)
log_info "Waiting up to $TIMEOUT seconds for receiver to finish processing..."

WAIT_START=$(date +%s)
EXPECTED_EVENTS=$BUFFERS_SENT

while true; do
    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - WAIT_START))

    if [[ $ELAPSED -ge $TIMEOUT ]]; then
        log_warn "Timeout reached after $TIMEOUT seconds"
        break
    fi

    if [[ "$NOSAVE" == "true" ]]; then
        # In nosave mode the receiver keeps running; poll the log for received count.
        # Both the periodic progress line and the final summary line contain
        # "Batches received: N"; awk ignores leading whitespace so $3 works for both.
        RECEIVED_EVENTS=$(awk '/Batches received:/{print $3}' "$RECV_LOG" | tail -1)
        RECEIVED_EVENTS=${RECEIVED_EVENTS:-0}
    else
        RECEIVED_EVENTS=$(ls "$OUTPUT_DIR"/event_*.dat 2>/dev/null | wc -l | tr -d ' ')
    fi

    if [[ "$RECEIVED_EVENTS" -ge "$EXPECTED_EVENTS" ]]; then
        log_info "All $EXPECTED_EVENTS EJFAT events received"
        break
    fi

    # Progress update every 5 seconds
    if [[ $((ELAPSED % 5)) -eq 0 ]] && [[ $ELAPSED -gt 0 ]]; then
        log_info "Progress: $RECEIVED_EVENTS / $EXPECTED_EVENTS EJFAT events received ($ELAPSED seconds elapsed)"
    fi

    sleep 1
done

# Stop receiver gracefully
log_info "Stopping receiver..."
kill -INT "$RECV_PID" 2>/dev/null || true
wait "$RECV_PID" 2>/dev/null || true

# Final received count
if [[ "$NOSAVE" == "true" ]]; then
    RECEIVED_EVENTS=$(awk '/Batches received:/{print $3}' "$RECV_LOG" | tail -1)
    RECEIVED_EVENTS=${RECEIVED_EVENTS:-0}
    RECV_RATE=$(awk '/^Average rate:/{print $3}' "$RECV_LOG" | tail -1)
else
    sync  # flush kernel page cache so file count is accurate
    RECEIVED_EVENTS=$(ls "$OUTPUT_DIR"/event_*.dat 2>/dev/null | wc -l | tr -d ' ')
    RECV_RATE=""
fi

echo ""
log_info "========== Test Results =========="
echo "  Files:            $NUM_FILES"
[[ -n "$REPEAT" ]] && echo "  Repeat:           $REPEAT"
echo "  Send sockets:     ${SEND_SOCKS:-?}"
echo "  Optimizations:    ${SEND_OPTS:-?}"
echo "  In flight peak:   ${INFLIGHT_PEAK}/${INFLIGHT_LIMIT:-?}"
echo "  Batches read:     $BATCHES_READ"
echo "  Buffers sent:     $BUFFERS_SENT"
echo "  Batches received: $RECEIVED_EVENTS"
echo "  Send errors:      $SEND_ERRORS"
echo "  Goodput:          ${GOODPUT:-?} Gbps"
echo "  Throughput:       $THROUGHPUT Gbps (estimated, frames x max payload)"
[[ -n "$RECV_RATE" ]] && echo "  Recv rate:        $RECV_RATE Mbps"

# Verify results
if [[ "$RECEIVED_EVENTS" -ge "$BUFFERS_SENT" ]] && [[ "$SEND_ERRORS" -eq "0" ]] \
   && [[ "$SEND_CHECK_OK" == "true" ]]; then
    echo ""
    log_info "${GREEN}TEST PASSED${NC} - All buffers received successfully"
    TEST_PASSED=true
    exit 0
else
    echo ""
    log_error "TEST FAILED"
    if [[ "$RECEIVED_EVENTS" -lt "$BUFFERS_SENT" ]]; then
        log_error "  Expected $BUFFERS_SENT batches, got $RECEIVED_EVENTS"
    fi
    if [[ "$SEND_ERRORS" -ne "0" ]]; then
        log_error "  $SEND_ERRORS send errors occurred"
    fi
    if [[ "$SEND_CHECK_OK" != "true" ]]; then
        log_error "  send accounting check failed (see above)"
    fi

    log_warn "Receiver log tail:"
    tail -20 "$RECV_LOG"

    TEST_PASSED=false
    exit 1
fi
