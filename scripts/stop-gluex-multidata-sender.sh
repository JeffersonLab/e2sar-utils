#!/bin/bash

# Stop a running start-gluex-multidata-sender.sh instance.

# Usage: ./stop-gluex-multidata-sender.sh [options]

# Options:
#  --lbid       Which load balancer was used (1 is default, 2 is for testing)

SINGLETONPREFIX="/tmp/e2sar-multi-loop-running"
LOOPPREFIX="/tmp/stop-e2sar-multi-loop"
CONTAINERPREFIX="e2sar-root-multi"
LBID=1

usage() {
    head -10 "$0" | tail -9
    exit 0
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --lbid)
            LBID="$2"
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

LOOPFILE="${LOOPPREFIX}-${LBID}"
SINGLETONFILE="${SINGLETONPREFIX}-${LBID}"

touch "${LOOPFILE}"

if [[ -f "${SINGLETONFILE}" ]]; then
    START_PID=$(cat "${SINGLETONFILE}" 2>/dev/null)
    [[ -n "${START_PID}" ]] && kill -9 "${START_PID}" 2>/dev/null || true
fi

podman ps --format '{{.Names}}' | grep "^${CONTAINERPREFIX}-${LBID}-" | while read -r cname; do
    podman stop --time 10 "${cname}" 2>/dev/null || \
        podman kill "${cname}" 2>/dev/null || true
done

rm -f "${SINGLETONFILE}" "${LOOPFILE}"
