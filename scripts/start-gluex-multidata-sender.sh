#!/bin/bash

# Start sending GlueX data from multiple (path, data-id) pairs into a load balancer.
# Each pair is specified with -f /path/to/data:dataid (repeatable).
# Use --at-once to run all feeds in parallel, or --sequential to run them one at a time.

# Usage: ./start-gluex-multidata-sender.sh [options]

# Options:
#  -f <path>:<dataid>  Data directory and data ID pair (repeatable, required)
#  --at-once           Run all feeds in parallel (mutually exclusive with --sequential)
#  --sequential        Run feeds one at a time in order (mutually exclusive with --at-once)
#  --lbid              Which load balancer URL to use (1 is default/production, 2 is testing)
#  --parallel          Concurrent file streams within each dataset (default 1)
#  --repeat            Send N concurrent copies of each dataset under its data ID
#                      (mutually exclusive with --parallel)
#  --numsocks          Segmenter send sockets/threads per feed (default: max(4, N) where
#                      N is the --repeat or --parallel value)
#  --eventsize         Batch size in MB (default 1)
#  --mtu               MTU in bytes (default 9000)
#  --rate              Send rate in Gbps, -1.0 = unlimited (default)
#
# Note: with --at-once every feed runs concurrently, so host load is roughly
# (#feeds) x N file readers and (#feeds) x numsocks send threads.

# To stop gracefully: touch /tmp/stop-e2sar-multi-loop-<lbid>
# To stop urgently:   ./stop-gluex-multidata-sender.sh [--lbid 1|2]

MTU=9000
RATE=-1.0
CONTAINERPREFIX="e2sar-root-multi"
LOOPPREFIX="/tmp/stop-e2sar-multi-loop"
SINGLETONPREFIX="/tmp/e2sar-multi-loop-running"
E2SAR_ROOT_VER="0.1.3a12"   # image must support --repeat/--numsocks (E2SAR 0.4.0rc1)
EJFATURIS=('ejfats://a6fd0e1f4cf64948ba7d5d30e1b604c4@ejfat-lb.es.net:18048/lb/60?sync=192.188.29.6:19054&data=192.188.29.54&data=[2001:400:a300::54]'
        'ejfats://fb14841f350d45fda2b730233deff0a8@ejfat-lb.es.net:18008/lb/334?sync=192.188.29.6:19010&data=192.188.29.10&data=[2001:400:a300::10]')

BUFFER_SIZE=1
PARALLEL=1
PARALLEL_SET=false
REPEAT=""
NUMSOCKS=""
LBID=1
MODE=""
DATAPATHS=()
DATAIDS=()

usage() {
    head -27 "$0" | tail -25
    exit 0
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -f)
            RAW="$2"
            # Split on the LAST colon so paths with colons still work
            DPATH="${RAW%:*}"
            DID="${RAW##*:}"
            if [[ -z "$DPATH" || -z "$DID" ]]; then
                echo "Error: -f argument must be in the form <path>:<dataid>"
                exit 1
            fi
            DATAPATHS+=("$DPATH")
            DATAIDS+=("$DID")
            shift 2
            ;;
        --at-once)
            MODE="at-once"
            shift
            ;;
        --sequential)
            MODE="sequential"
            shift
            ;;
        --lbid)
            LBID="$2"
            shift 2
            ;;
        --parallel)
            PARALLEL="$2"
            PARALLEL_SET=true
            shift 2
            ;;
        --repeat)
            REPEAT="$2"
            shift 2
            ;;
        --numsocks)
            NUMSOCKS="$2"
            shift 2
            ;;
        --eventsize)
            BUFFER_SIZE="$2"
            shift 2
            ;;
        --mtu)
            MTU="$2"
            shift 2
            ;;
        --rate)
            RATE="$2"
            shift 2
            ;;
        --help)
            usage
            ;;
        *)
            echo "Unknown option: $1"
            usage
            ;;
    esac
done

if [[ ${#DATAPATHS[@]} -eq 0 ]]; then
    echo "Error: at least one -f <path>:<dataid> pair is required"
    usage
fi

if [[ -z "$MODE" ]]; then
    echo "Error: either --at-once or --sequential is required"
    usage
fi

if [[ -n "$REPEAT" && "$PARALLEL_SET" == "true" ]]; then
    echo "Error: --repeat and --parallel are mutually exclusive"
    exit 1
fi

if [ "$LBID" -lt 1 ] || [ "$LBID" -gt 2 ]; then
    echo "Invalid LB ID, only 1 or 2 allowed"
    exit 1
fi

# Pass either --repeat or --parallel to e2sar-root (never both); --numsocks only when given
if [[ -n "$REPEAT" ]]; then
    CONCURRENCY_ARGS=(--repeat "${REPEAT}")
else
    CONCURRENCY_ARGS=(--parallel "${PARALLEL}")
fi
[[ -n "$NUMSOCKS" ]] && CONCURRENCY_ARGS+=(--numsocks "${NUMSOCKS}")

SINGLETONFILE="${SINGLETONPREFIX}-${LBID}"
LOOPFILE="${LOOPPREFIX}-${LBID}"
EJFAT_URI="${EJFATURIS[$(($LBID - 1))]}"

if [ -e "$SINGLETONFILE" ]; then
    echo "Singleton file $SINGLETONFILE is present, another instance may be running"
    exit 1
fi
echo $$ > "$SINGLETONFILE"

echo "Mode: ${MODE}"
echo "Concurrency: ${CONCURRENCY_ARGS[*]}"
echo "Feeds: ${#DATAPATHS[@]}"
for i in "${!DATAPATHS[@]}"; do
    echo "  [$i] path=${DATAPATHS[$i]}  dataid=${DATAIDS[$i]}"
done
echo "Using EJFAT_URI: ${EJFAT_URI}"

run_feed() {
    local i="$1"
    local datapath="${DATAPATHS[$i]}"
    local dataid="${DATAIDS[$i]}"
    local cname="${CONTAINERPREFIX}-${LBID}-${i}"
    podman run --rm -v "${datapath}:/data" --network=host \
        --name="${cname}" --security-opt label=disable \
        docker.io/ibaldin/e2sar-utils:${E2SAR_ROOT_VER} \
        e2sar-root --gluex -s --tree myTree -u "${EJFAT_URI}" \
        --withcp --mtu "${MTU}" --dataid "${dataid}" --rate "${RATE}" \
        --dir /data "${CONCURRENCY_ARGS[@]}" --bufsize-mb "${BUFFER_SIZE}"
}

if [[ "$MODE" == "at-once" ]]; then
    while [ ! -f "$LOOPFILE" ]; do
        echo "**** Run 'touch ${LOOPFILE}' to stop"
        PIDS=()
        for i in "${!DATAPATHS[@]}"; do
            run_feed "$i" &
            PIDS+=($!)
        done
        for pid in "${PIDS[@]}"; do
            wait "$pid"
        done
    done
else
    while [ ! -f "$LOOPFILE" ]; do
        for i in "${!DATAPATHS[@]}"; do
            [ -f "$LOOPFILE" ] && break
            echo "**** Feed $((i + 1))/${#DATAPATHS[@]}. Run 'touch ${LOOPFILE}' to stop."
            run_feed "$i"
        done
    done
fi

rm -f "${LOOPFILE}" "${SINGLETONFILE}"
