#!/bin/bash

# Start a simple e2sar-root receiver (worker) on one of the two load balancers.
# It registers with the LB, receives batches for ONE data ID and, by default,
# only counts them. Run one receiver per data ID you want to receive.
# REMEMBER that both sender and receiver have to be using the same LB.

# Usage: ./start-gluex-receiver.sh [options] [-- extra e2sar-root options]

# Options:
#  --lbid N       Which load balancer URL to use (1 is default/production, 2 is testing)
#  --dataid N     Data ID to accept; must match the sender (default 1, as in the sender scripts)
#  --recv-ip IP   IP address to receive on (default: auto-detected)
#  --recv-port N  UDP port to receive on (default 19522); give each receiver on
#                 the same host its own port
#  --save DIR     Write every received batch to DIR/event_<num>.dat (default: count only).
#                 Each batch is a file of --eventsize MB, so this fills disks quickly.
#  -- ...         Everything after -- goes to e2sar-root as is,
#                 e.g. -- --event-timeout 1000 --novalidate

# Runs in the foreground. Ctrl+C (SIGINT) stops it cleanly: it prints the final
# statistics and deregisters the worker from the LB. From another shell use
# ./stop-gluex-receiver.sh [--lbid 1|2] [--dataid N]

DATAID=1
LBID=1
RECV_IP=""
RECV_PORT=19522
SAVE_DIR=""
EXTRA_ARGS=()
CONTAINERPREFIX="e2sar-recv"
E2SAR_ROOT_VER="0.1.3a14"   # 0.1.3a14+: --recv-bufsize-mb, --recvmmsg (pass after --)
EJFATURIS=('ejfats://a6fd0e1f4cf64948ba7d5d30e1b604c4@ejfat-lb.es.net:18048/lb/60?sync=192.188.29.6:19054&data=192.188.29.54&data=[2001:400:a300::54]'
        'ejfats://fb14841f350d45fda2b730233deff0a8@ejfat-lb.es.net:18008/lb/334?sync=192.188.29.6:19010&data=192.188.29.10&data=[2001:400:a300::10]')

# Print the comment block at the top of this file
usage() {
    awk 'NR > 1 && !/^#/ && !/^$/ { exit } NR > 1 { print }' "$0"
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --lbid)
            LBID="$2"
            shift 2
            ;;
        --dataid)
            DATAID="$2"
            shift 2
            ;;
        --recv-ip)
            RECV_IP="$2"
            shift 2
            ;;
        --recv-port)
            RECV_PORT="$2"
            shift 2
            ;;
        --save)
            SAVE_DIR="$2"
            shift 2
            ;;
        --)
            shift
            EXTRA_ARGS=("$@")
            break
            ;;
        --help|-h)
            usage
            ;;
        *)
            echo "Unknown option: $1"
            usage 1
            ;;
    esac
done

if [[ "$LBID" != "1" && "$LBID" != "2" ]]; then
    echo "Invalid LB ID, only 1 or 2 allowed"
    exit 1
fi
if ! [[ "$DATAID" =~ ^[0-9]+$ ]] || (( DATAID > 65535 )); then
    echo "Invalid data ID '$DATAID' (must be 0-65535)"
    exit 1
fi
if ! [[ "$RECV_PORT" =~ ^[0-9]+$ ]] || (( RECV_PORT < 1 || RECV_PORT > 65535 )); then
    echo "Invalid receive port '$RECV_PORT'"
    exit 1
fi

EJFAT_URI="${EJFATURIS[$((LBID - 1))]}"
# One container per (LB, data ID, port); podman refuses a second one with the same name
CONTAINERNAME="${CONTAINERPREFIX}-${LBID}-${DATAID}-${RECV_PORT}"

VOLUME_ARGS=()
RECV_ARGS=(--recv-port "${RECV_PORT}")
[[ -n "$RECV_IP" ]] && RECV_ARGS+=(--recv-ip "${RECV_IP}")
if [[ -n "$SAVE_DIR" ]]; then
    mkdir -p "$SAVE_DIR" || exit 1
    SAVE_DIR="$(cd "$SAVE_DIR" && pwd)"
    VOLUME_ARGS=(-v "${SAVE_DIR}:/out")
    RECV_ARGS+=(-o "/out/event_{:08d}.dat")
    MODE="saving batches to ${SAVE_DIR}"
else
    RECV_ARGS+=(--nosave)
    MODE="counting only (--nosave)"
fi

echo "LB:        ${LBID} (${EJFAT_URI%%\?*})"
echo "Data ID:   ${DATAID}"
echo "Port:      ${RECV_PORT}${RECV_IP:+ on ${RECV_IP}}"
echo "Mode:      ${MODE}"
echo "Container: ${CONTAINERNAME} (image e2sar-utils:${E2SAR_ROOT_VER})"
echo "Stop with Ctrl+C or: ./stop-gluex-receiver.sh --lbid ${LBID} --dataid ${DATAID}"

# --stop-signal SIGINT makes a plain 'podman stop' shut down cleanly as well;
# e2sar-root only deregisters from the LB on SIGINT.
exec podman run --rm --network=host --name="${CONTAINERNAME}" --security-opt label=disable \
    --stop-signal=SIGINT --stop-timeout=15 \
    "${VOLUME_ARGS[@]}" \
    docker.io/ibaldin/e2sar-utils:${E2SAR_ROOT_VER} \
    e2sar-root --recv -u "${EJFAT_URI}" --withcp --dataid "${DATAID}" \
    "${RECV_ARGS[@]}" "${EXTRA_ARGS[@]}"
