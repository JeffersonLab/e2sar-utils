#!/bin/bash

# Stop receivers started by start-gluex-receiver.sh.
# Sends SIGINT so each receiver prints its final statistics and deregisters from
# the LB, then kills any receiver that has not exited after the timeout.

# Usage: ./stop-gluex-receiver.sh [options]

# Options:
#  --lbid N     Which load balancer the receivers use (1 is default, 2 is testing)
#  --dataid N   Only stop receivers for this data ID (default: all receivers on this LB)
#  --timeout N  Seconds to wait for a clean exit before killing (default 15)

CONTAINERPREFIX="e2sar-recv"
LBID=1
DATAID=""
TIMEOUT=15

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
        --timeout)
            TIMEOUT="$2"
            shift 2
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

if ! [[ "$TIMEOUT" =~ ^[0-9]+$ ]]; then
    echo "Invalid timeout '$TIMEOUT'"
    exit 1
fi

# Container names are e2sar-recv-<lbid>-<dataid>-<port>
PATTERN="^${CONTAINERPREFIX}-${LBID}-${DATAID:+${DATAID}-}"

is_running() {
    podman ps --format '{{.Names}}' | grep -qx "$1"
}

NAMES=$(podman ps --format '{{.Names}}' | grep "${PATTERN}")
if [[ -z "$NAMES" ]]; then
    echo "No running receivers for LB ${LBID}${DATAID:+, data ID ${DATAID}}"
    exit 0
fi

STATUS=0
for cname in $NAMES; do
    echo "Stopping ${cname} (SIGINT, waiting up to ${TIMEOUT}s)..."
    podman kill --signal INT "${cname}" >/dev/null 2>&1
    for ((t = 0; t < TIMEOUT; t++)); do
        is_running "${cname}" || break
        sleep 1
    done
    if is_running "${cname}"; then
        echo "  ${cname} did not exit in ${TIMEOUT}s; killing it (it may still be registered with the LB)"
        podman kill "${cname}" >/dev/null 2>&1
        STATUS=1
    else
        echo "  ${cname} stopped"
    fi
done
exit $STATUS
