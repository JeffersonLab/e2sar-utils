#!/bin/bash
#
# Run one point of the LB parameter sweep (specs/12-03-26-parameter-sweep-test.md):
# receiver (e2sar-root --recv --nosave) on the Perlmutter login node, sender (e2sar-root
# --send) on ejfat-fs, both through the EJFAT LB. Collects sender/receiver logs, host and
# per-thread samples (sample_host.sh) and LB status into one local run directory, then
# appends a row to results.csv (parse_runs.py).
#
# Usage: tests/lb_sweep/run_point.sh --run-id ID [options]
#
# Sweep parameters (defaults in brackets):
#   --parallel P        files read at a time [1]
#   --repeat N          copies of each batch [1]
#   --numsocks S        Segmenter send threads [sender default max(4, P x N)]
#   --bufsize-mb B      batch size in MB [1]
#   --rate R            send rate in Gbps, -1 = unlimited [-1]
#   --max-inflight K    in-flight batch limit [sender default]
#   --no-sendmmsg       disable sendmmsg
#   --recv-threads T    receiver threads [1]
#   --event-timeout MS  receiver reassembly timeout [500]
#   --files F           number of files (first F of the sorted corpus) [4]
# Run control:
#   --run-id ID         run directory name under LOCAL_OUT_DIR (required)
#   --phase NAME        phase label stored with the results [none]
#   --drain-quiet S     stop the receiver once its count is unchanged for S s [10]
#   --conf FILE         configuration [tests/lb_sweep/sweep.conf]
#   --dry-run           print the remote commands and exit
#
# Needs: sweep.conf (see sweep.conf.example), passwordless ssh to both hosts, the image
# pulled on both hosts. The LB URI is read from EJFAT_URI_FILE and sent to the hosts on
# stdin only, so it never shows up in a command line or a log.
# Exit status: 0 if the run completed (with or without loss), 1 if it could not run
# (failure.txt in the run directory says why).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# ---------------------------------------------------------------- arguments
P=1; N=1; S=""; B=1; R=-1; K=""; NO_SENDMMSG=false; T=1; EVT_TIMEOUT=500; F=4
RUN_ID=""; PHASE=""; DRAIN_QUIET=10; CONF="$SCRIPT_DIR/sweep.conf"; DRY_RUN=false

usage() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --parallel)      P="$2"; shift 2 ;;
        --repeat)        N="$2"; shift 2 ;;
        --numsocks)      S="$2"; shift 2 ;;
        --bufsize-mb)    B="$2"; shift 2 ;;
        --rate)          R="$2"; shift 2 ;;
        --max-inflight)  K="$2"; shift 2 ;;
        --no-sendmmsg)   NO_SENDMMSG=true; shift ;;
        --recv-threads)  T="$2"; shift 2 ;;
        --event-timeout) EVT_TIMEOUT="$2"; shift 2 ;;
        --files)         F="$2"; shift 2 ;;
        --run-id)        RUN_ID="$2"; shift 2 ;;
        --phase)         PHASE="$2"; shift 2 ;;
        --drain-quiet)   DRAIN_QUIET="$2"; shift 2 ;;
        --conf)          CONF="$2"; shift 2 ;;
        --dry-run)       DRY_RUN=true; shift ;;
        -h|--help)       usage 0 ;;
        *) echo "Unknown option: $1" >&2; usage 1 ;;
    esac
done

die() { echo "run_point.sh: $*" >&2; exit 1; }
[[ -n "$RUN_ID" ]] || die "--run-id is required"
[[ "$RUN_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "--run-id may only contain [A-Za-z0-9._-]"
[[ "$PHASE" =~ ^[A-Za-z0-9._-]*$ ]] || die "--phase may only contain [A-Za-z0-9._-]"
for v in P N B T F EVT_TIMEOUT DRAIN_QUIET; do
    [[ "${!v}" =~ ^[0-9]+$ && "${!v}" -gt 0 ]] || die "invalid value for $v: '${!v}'"
done
[[ -z "$S" || "$S" =~ ^[0-9]+$ ]] || die "invalid --numsocks '$S'"
[[ -z "$K" || "$K" =~ ^[0-9]+$ ]] || die "invalid --max-inflight '$K'"
[[ "$R" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || die "invalid --rate '$R'"

[[ -r "$CONF" ]] || die "config not found: $CONF (copy sweep.conf.example to sweep.conf)"
# shellcheck source=sweep.conf.example
source "$CONF"
for v in SENDER_HOST RECV_HOST EJFAT_URI_FILE DATA_ID IMAGE SENDER_DATA_DIR SENDER_WORK_DIR \
         SENDER_IFACE SENDER_PODMAN RECV_WORK_DIR RECV_IFACE RECV_PODMAN LOCAL_OUT_DIR; do
    [[ -n "${!v:-}" ]] || die "sweep.conf: $v is not set"
done
[[ -r "$EJFAT_URI_FILE" ]] || die "EJFAT_URI_FILE not readable: $EJFAT_URI_FILE"
EJFAT_URI="$(head -1 "$EJFAT_URI_FILE" | tr -d '[:space:]')"
[[ "$EJFAT_URI" == ejfat*://* ]] || die "EJFAT_URI_FILE does not hold an ejfat URI"

[[ "$LOCAL_OUT_DIR" = /* ]] || LOCAL_OUT_DIR="$PROJECT_ROOT/$LOCAL_OUT_DIR"
RUN_DIR="$LOCAL_OUT_DIR/$RUN_ID"
[[ -e "$RUN_DIR" && "$DRY_RUN" == false ]] && die "run directory already exists: $RUN_DIR"

RECV_NAME="e2sar-sweep-recv"
SEND_NAME="e2sar-sweep-send"
S_RUN="$SENDER_WORK_DIR/$RUN_ID"      # remote run directories ($SCRATCH expands remotely)
R_RUN="$RECV_WORK_DIR/$RUN_ID"

# ---------------------------------------------------------------- remote command lines
SEND_OPTS=(--gluex -s -t myTree --withcp --mtu 9000 --dataid "$DATA_ID" --rate "$R"
           --bufsize-mb "$B" --parallel "$P" --repeat "$N" --report-interval 2)
[[ -n "$S" ]] && SEND_OPTS+=(--numsocks "$S")
[[ -n "$K" ]] && SEND_OPTS+=(--max-inflight "$K")
[[ "$NO_SENDMMSG" == true ]] && SEND_OPTS+=(--no-sendmmsg)

# shellcheck disable=SC2206  # extra options are word-split on purpose
SEND_OPTS+=(${SEND_EXTRA_OPTS:-})

RECV_OPTS=(--recv --withcp --dataid "$DATA_ID" --nosave --recv-threads "$T" --event-timeout "$EVT_TIMEOUT")
[[ -n "${RECV_IP:-}" ]] && RECV_OPTS+=(--recv-ip "$RECV_IP")
# shellcheck disable=SC2206
RECV_OPTS+=(${RECV_EXTRA_OPTS:-})

# Every remote command that needs the URI reads it from stdin into EJFAT_URI first
# (see with_uri), and the containers get it with '-e EJFAT_URI' (value from the
# environment, never on a command line). e2sar-root takes it via -u "$EJFAT_URI"
# expanded by sh inside the container.
# podman-hpc parses options after the image name as its own (e.g. lbadm's -v) unless
# they follow a '--'; plain podman would run '--' as the command. RECV_RUN_SEP covers both.
RSEP="${RECV_RUN_SEP-}"
[[ -z "${RECV_RUN_SEP+x}" && "$RECV_PODMAN" == podman-hpc ]] && RSEP="--"
RECV_CMD="$RECV_PODMAN run -d --rm --network=host --name $RECV_NAME --stop-signal=SIGINT \
--stop-timeout=20 -e EJFAT_URI $IMAGE $RSEP sh -c 'exec e2sar-root -u \"\$EJFAT_URI\" ${RECV_OPTS[*]}'"

# First F files of the sorted corpus, as container paths. Built as a plain bash command:
# list the files, then exec podman with e2sar-root and the file list as arguments.
# EJFAT_URI reaches e2sar-root through the container environment; the inner sh expands it.
SEND_INNER="exec e2sar-root -u \"\$EJFAT_URI\" ${SEND_OPTS[*]} \"\$@\""
SEND_CMD="cd $SENDER_DATA_DIR || exit 3
FILES=(); while IFS= read -r f; do FILES+=("/data/\$f"); done < <(ls -1 -- *.root | sort | head -n $F)
[ \${#FILES[@]} -eq $F ] || { echo 'corpus has fewer than $F files' >&2; exit 3; }
exec $SENDER_PODMAN run --rm --network=host --name $SEND_NAME --security-opt label=disable \
  -v $SENDER_DATA_DIR:/data:ro -e EJFAT_URI $IMAGE sh -c $(printf %q "$SEND_INNER") sh \"\${FILES[@]}\""

LBADM_CMD="$RECV_PODMAN run --rm --network=host -e EJFAT_URI $IMAGE $RSEP lbadm ${LBADM_FLAGS:-} --status"

if [[ "$DRY_RUN" == true ]]; then
    echo "run dir:   $RUN_DIR"
    echo "receiver:  [$RECV_HOST] $RECV_CMD"
    echo "sender:    [$SENDER_HOST] $SEND_CMD"
    echo "lb status: [$RECV_HOST] $LBADM_CMD"
    echo "recv ssh:  ${RECV_PROXY:+via ProxyCommand '$RECV_PROXY'} ${RECV_SSH_OPTS:-}"
    exit 0
fi

# ---------------------------------------------------------------- ssh helpers
# One multiplexed connection per host for the whole run: every command reaches the same
# login node, and authentication happens once.
# Short directory on purpose: a Unix socket path is limited to ~104 bytes, and macOS's
# $TMPDIR plus the 40-character %C hash goes past that (ssh then fails with exit 255).
CTL_DIR="$(mktemp -d /tmp/e2s.XXXXXX)"
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$CTL_DIR/%C" -o ControlPersist=900
          -o ServerAliveInterval=15 -o BatchMode=yes)
# Per-host extra options from sweep.conf (word-split on purpose), plus an optional
# ProxyCommand for the receiver (jump through the Perlmutter round-robin to a pinned node).
# The sender normally uses the user's own ssh config (ProxyJump + ControlMaster), whose
# shared master is what makes BatchMode work on hosts that only accept passwords. So the
# sender gets no runner ControlPath unless SENDER_OWN_MUX=true.
SND_BASE=(-o ServerAliveInterval=15 -o BatchMode=yes)
[[ "${SENDER_OWN_MUX:-false}" == true ]] && SND_BASE=("${SSH_OPTS[@]}")
# shellcheck disable=SC2206
SND_SSH=("${SND_BASE[@]}" ${SENDER_SSH_OPTS:-})
# shellcheck disable=SC2206
RCV_SSH=("${SSH_OPTS[@]}" ${RECV_SSH_OPTS:-})
[[ -n "${RECV_PROXY:-}" ]] && RCV_SSH+=(-o "ProxyCommand=$RECV_PROXY")
# Remote commands are written in bash, but login shells differ (ejfat-fs uses tcsh, which
# can't parse bash quoting). So each command travels base64-encoded as an argument:
#   bash -c 'eval "$(echo "$0" | base64 -d)"' <base64>
# The login shell sees only a single-quoted string and plain base64; stdin stays free for
# the LB URI. NERSC login banners go to stderr
# and are dropped with LogLevel=QUIET in RECV_SSH_OPTS.
# Encoded as base64 so that no login shell (tcsh mangles bash's $'...' quoting of
# multi-line commands) ever has to parse the command itself.
rbash() { local b; b=$(printf '%s' "$*" | base64 | tr -d '\n'); printf "bash -c 'eval \"\$(echo \"\$0\" | base64 -d)\"' %s" "$b"; }
on_sender() { ssh "${SND_SSH[@]}" "$SENDER_HOST" "$(rbash "$*")"; }
on_recv()   { ssh "${RCV_SSH[@]}" "$RECV_HOST" "$(rbash "$*")"; }
with_uri()  {
    local host=$1; shift
    local -a opts=("${SND_SSH[@]}"); [[ "$host" == "$RECV_HOST" ]] && opts=("${RCV_SSH[@]}")
    printf '%s\n' "$EJFAT_URI" | ssh "${opts[@]}" "$host" "$(rbash "read -r EJFAT_URI; export EJFAT_URI; $*")"
}

mkdir -p "$RUN_DIR"
log()  { echo "[$(date +%H:%M:%S)] $*" | tee -a "$RUN_DIR/runner.log"; }
fail() { log "FAILED: $*"; echo "$*" > "$RUN_DIR/failure.txt"; exit 1; }

{
    echo "run_id=$RUN_ID"; echo "phase=$PHASE"; echo "started=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "parallel=$P"; echo "repeat=$N"; echo "numsocks=${S:-default}"; echo "bufsize_mb=$B"
    echo "rate=$R"; echo "max_inflight=${K:-default}"
    echo "sendmmsg=$([[ $NO_SENDMMSG == true ]] && echo off || echo on)"
    echo "recv_threads=$T"; echo "event_timeout_ms=$EVT_TIMEOUT"; echo "files=$F"
    echo "image=$IMAGE"; echo "data_id=$DATA_ID"; echo "sender_host=$SENDER_HOST"; echo "recv_host=$RECV_HOST"
} > "$RUN_DIR/params.env"

# ---------------------------------------------------------------- cleanup on any exit
SAMPLERS=false; RECV_UP=false
stop_samplers() {
    # Double quotes on the remote side, so $SCRATCH in R_RUN expands there.
    on_sender "pkill -u \$(id -u) -f \"sample_host.sh .* $S_RUN/\" ; true" >/dev/null 2>&1
    on_recv   "pkill -u \$(id -u) -f \"sample_host.sh .* $R_RUN/\" ; true" >/dev/null 2>&1
}
stop_receiver() {
    # The container's stop signal is SIGINT: e2sar-root prints its final statistics and
    # deregisters from the LB. The 'logs -f' follower started with it then exits.
    on_recv "$RECV_PODMAN stop -t 20 $RECV_NAME >/dev/null 2>&1; sleep 1; \
pkill -u \$(id -u) -f 'logs -f $RECV_NAME' ; true" >/dev/null 2>&1
}
cleanup() {
    local rc=$?
    [[ "$SAMPLERS" == true ]] && stop_samplers
    [[ "$RECV_UP" == true ]] && stop_receiver
    on_sender "$SENDER_PODMAN rm -f $SEND_NAME >/dev/null 2>&1; true" >/dev/null 2>&1
    [[ "${SENDER_OWN_MUX:-false}" == true ]] && ssh "${SND_SSH[@]}" -O exit "$SENDER_HOST" >/dev/null 2>&1
    ssh "${RCV_SSH[@]}" -O exit "$RECV_HOST" >/dev/null 2>&1
    rm -rf "$CTL_DIR"
    exit $rc
}
trap cleanup EXIT
trap 'fail "interrupted"' INT TERM

# ---------------------------------------------------------------- 1. clean state
log "run $RUN_ID${PHASE:+ ($PHASE)}: P=$P N=$N S=${S:-default} B=$B R=$R K=${K:-default} sendmmsg=$([[ $NO_SENDMMSG == true ]] && echo off || echo on) T=$T F=$F"
# Open both multiplexed connections first, with retries: the Perlmutter jump sometimes
# fails on the first try (ssh exit 255), and that must not be mistaken for a check result.
connect() {
    local fn=$1 name=$2 i
    for i in 1 2 3; do
        "$fn" true >/dev/null 2>&1 && return 0
        sleep $((i * 3))
    done
    fail "cannot connect to $name (ssh failed 3 times)"
}
connect on_recv "$RECV_HOST"
connect on_sender "$SENDER_HOST"
# Exit codes: 0 clean, 1 container running, 2 start-script loop; anything else is an error.
on_recv "$RECV_PODMAN ps --format '{{.Names}}' | grep -q '^e2sar' && exit 1; exit 0"
case $? in
    0) ;;
    1) fail "an e2sar container is already running on $RECV_HOST" ;;
    *) fail "could not check for running containers on $RECV_HOST" ;;
esac
on_sender "$SENDER_PODMAN ps --format '{{.Names}}' 2>/dev/null | grep -q '^e2sar' && exit 1; \
ls /tmp/e2sar-loop-running-* /tmp/e2sar-multi-loop-running-* >/dev/null 2>&1 && exit 2; exit 0"
case $? in
    0) ;;
    1) fail "an e2sar container is already running on $SENDER_HOST" ;;
    2) fail "a start-script loop is active on $SENDER_HOST" ;;
    *) fail "could not check for running containers on $SENDER_HOST" ;;
esac
with_uri "$RECV_HOST" "$LBADM_CMD" > "$RUN_DIR/lb_status_before.txt" 2>&1 \
    || fail "lbadm --status failed (see lb_status_before.txt)"
grep -q '^\[ name=' "$RUN_DIR/lb_status_before.txt" \
    && fail "workers already registered on the LB (see lb_status_before.txt)"
on_sender "uptime" > "$RUN_DIR/sender_uptime.txt" 2>&1
on_recv   "uptime" > "$RUN_DIR/recv_uptime.txt" 2>&1

# ---------------------------------------------------------------- 2. remote dirs, sampler
on_sender "mkdir -p $S_RUN && cat > $SENDER_WORK_DIR/sample_host.sh && chmod +x $SENDER_WORK_DIR/sample_host.sh" \
    < "$SCRIPT_DIR/sample_host.sh" || fail "cannot set up $SENDER_WORK_DIR on the sender"
on_recv "mkdir -p $R_RUN && cat > $RECV_WORK_DIR/sample_host.sh && chmod +x $RECV_WORK_DIR/sample_host.sh" \
    < "$SCRIPT_DIR/sample_host.sh" || fail "cannot set up $RECV_WORK_DIR on the receiver"

# ---------------------------------------------------------------- 3. receiver
log "starting receiver on $RECV_HOST (T=$T)"
with_uri "$RECV_HOST" "$RECV_CMD" > "$RUN_DIR/recv_start.txt" 2>&1 \
    || fail "receiver did not start (see recv_start.txt)"
RECV_UP=true
# With --rm the container's log is gone after it exits, so follow it into a file now.
on_recv "nohup $RECV_PODMAN logs -f $RECV_NAME > $R_RUN/receiver.log 2>&1 < /dev/null &"

# ---------------------------------------------------------------- 4. wait for registration
ready=false
for _ in $(seq 1 40); do
    if on_recv "grep -q 'Reassembler started successfully' $R_RUN/receiver.log 2>/dev/null"; then ready=true; break; fi
    on_recv "$RECV_PODMAN ps --format '{{.Names}}' | grep -qx $RECV_NAME" || break
    sleep 1
done
if [[ "$ready" != true ]]; then
    on_recv "cat $R_RUN/receiver.log" > "$RUN_DIR/receiver.log" 2>&1
    fail "receiver did not become ready (see receiver.log)"
fi
with_uri "$RECV_HOST" "$LBADM_CMD" > "$RUN_DIR/lb_status_registered.txt" 2>&1
grep -q '^\[ name=' "$RUN_DIR/lb_status_registered.txt" || fail "receiver is not listed as an LB worker"
sleep 3   # about two LB epochs, so the worker has slots before data arrives

# ---------------------------------------------------------------- 5. samplers
# Started via 'bash <script>': /tmp on ejfat-fs is mounted noexec.
on_sender "nohup bash $SENDER_WORK_DIR/sample_host.sh $SENDER_IFACE $S_RUN/sender 1 e2sar-root > /dev/null 2>&1 < /dev/null &"
on_recv   "nohup bash $RECV_WORK_DIR/sample_host.sh $RECV_IFACE $R_RUN/recv 1 e2sar-root \$(id -u) > /dev/null 2>&1 < /dev/null &"
SAMPLERS=true

# ---------------------------------------------------------------- 6. sender
log "starting sender on $SENDER_HOST"
SEND_START=$(date +%s)
with_uri "$SENDER_HOST" "$SEND_CMD" > "$RUN_DIR/sender.log" 2>&1
SEND_RC=$?
SEND_END=$(date +%s)
{ echo "sender_rc=$SEND_RC"; echo "sender_wall_s=$((SEND_END - SEND_START))"; } >> "$RUN_DIR/params.env"
log "sender exited rc=$SEND_RC after $((SEND_END - SEND_START)) s"
SENT=$(awk '/^Total batches sent:/{print $NF}' "$RUN_DIR/sender.log")
SENT=${SENT:-0}

# ---------------------------------------------------------------- 7. drain
# The receiver prints "Batches received: N" every 5 s; wait until it reaches SENT or
# stops changing for DRAIN_QUIET seconds (max 5 min).
last=-1; quiet=0; waited=0; cur=0
while (( waited < 300 )); do
    cur=$(on_recv "awk '/Batches received:/{v=\$3} END{print v+0}' $R_RUN/receiver.log")
    cur=${cur:-0}
    (( SENT > 0 && cur >= SENT )) && break
    if [[ "$cur" == "$last" ]]; then quiet=$((quiet + 5)); else quiet=0; last=$cur; fi
    (( quiet >= DRAIN_QUIET )) && break
    sleep 5; waited=$((waited + 5))
done
log "receiver progress at drain: $cur of $SENT batches"

# ---------------------------------------------------------------- 8. stop receiver
stop_receiver
RECV_UP=false
stop_samplers
SAMPLERS=false
with_uri "$RECV_HOST" "$LBADM_CMD" > "$RUN_DIR/lb_status_after.txt" 2>&1
if grep -q '^\[ name=' "$RUN_DIR/lb_status_after.txt"; then
    log "WARNING: a worker is still registered after the receiver stopped (lb_status_after.txt)"
    echo "worker_left_registered=true" >> "$RUN_DIR/params.env"
fi

# ---------------------------------------------------------------- 9. collect
for f in sender_host.csv sender_threads.csv sender_meta.txt; do
    on_sender "cat $S_RUN/$f" > "$RUN_DIR/$f" 2>/dev/null
done
for f in receiver.log recv_host.csv recv_threads.csv recv_meta.txt; do
    on_recv "cat $R_RUN/$f" > "$RUN_DIR/$f" 2>/dev/null
done
echo "finished=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$RUN_DIR/params.env"

grep -q 'Reception Complete' "$RUN_DIR/receiver.log" \
    || log "warning: the receiver's final statistics are missing from receiver.log"
[[ $SEND_RC -eq 0 ]] || fail "sender exited with $SEND_RC (see sender.log)"

# ---------------------------------------------------------------- 10. parse
python3 "$SCRIPT_DIR/parse_runs.py" --append "$LOCAL_OUT_DIR/results.csv" "$RUN_DIR" \
    || log "warning: parse_runs.py failed for $RUN_ID"
log "done: $RUN_DIR"
