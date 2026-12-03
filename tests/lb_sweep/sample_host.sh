#!/bin/bash
#
# Host sampler for the LB parameter sweep (specs/12-03-26-parameter-sweep-test.md).
#
# Every INTERVAL seconds, appends cumulative counters read from /proc (parse_runs.py turns
# the deltas into rates). Linux only; needs no sysstat tools.
#
#   <prefix>_host.csv     total and per-CPU busy/total jiffies, bytes/packets/drops on one
#                         interface, UDP counters (InDatagrams, NoPorts, InErrors,
#                         OutDatagrams, RcvbufErrors, SndbufErrors)
#   <prefix>_threads.csv  (only with a process name) one row per thread of every process
#                         whose name is exactly PROCNAME: pid, ppid, tid, thread name,
#                         utime and stime in jiffies. Reader children of e2sar-root are
#                         separate processes (ppid = the sender), so they can be told apart.
#   <prefix>_meta.txt     clock ticks per second and CPU count
#
# Usage: sample_host.sh <interface> <out_prefix> [interval_s] [procname] [uid]
#   uid  only sample PROCNAME processes owned by this user (use on shared hosts)
# Runs until killed (SIGTERM/SIGINT).

set -u

IFACE="${1:?usage: sample_host.sh <interface> <out_prefix> [interval_s] [procname]}"
PREFIX="${2:?usage: sample_host.sh <interface> <out_prefix> [interval_s] [procname]}"
INTERVAL="${3:-1}"
PROCNAME="${4:-}"
PUID="${5:-}"

if [[ ! -r /proc/stat || ! -r /proc/net/dev || ! -r /proc/net/snmp ]]; then
    echo "sample_host.sh: needs Linux /proc (stat, net/dev, net/snmp)" >&2
    exit 1
fi
if ! grep -q "^ *${IFACE}:" /proc/net/dev; then
    echo "sample_host.sh: interface '${IFACE}' not found in /proc/net/dev" >&2
    exit 1
fi

trap 'exit 0' TERM INT

HOST_CSV="${PREFIX}_host.csv"
THR_CSV="${PREFIX}_threads.csv"
{
    echo "clk_tck=$(getconf CLK_TCK)"
    echo "ncpu=$(grep -c '^cpu[0-9]' /proc/stat)"
    echo "iface=${IFACE}"
    echo "procname=${PROCNAME}"
    echo "uid=${PUID}"
} > "${PREFIX}_meta.txt"

echo 'ts,cpu_busy,cpu_total,percpu,rx_bytes,rx_packets,rx_drop,tx_bytes,tx_packets,tx_drop,udp_in,udp_noports,udp_inerr,udp_out,udp_rcvbuferr,udp_sndbuferr' > "$HOST_CSV"
[[ -n "$PROCNAME" ]] && echo 'ts,pid,ppid,tid,tname,utime,stime' > "$THR_CSV"

sample_host() {
    local ts="$1" stat busy total percpu dev udp
    # /proc/stat: user nice system idle iowait irq softirq steal ...; busy = total - idle - iowait
    stat=$(grep '^cpu' /proc/stat)
    read -r busy total < <(echo "$stat" | head -1 | awk '{t=0; for(i=2;i<=NF;i++) t+=$i; print t-$5-$6, t}')
    percpu=$(echo "$stat" | awk 'NR>1 {t=0; for(i=2;i<=NF;i++) t+=$i; printf "%s%d:%d", (NR>2?";":""), t-$5-$6, t}')
    # /proc/net/dev fields after "iface:": rx bytes packets errs drop fifo frame compressed
    # multicast, then tx bytes packets errs drop ...
    dev=$(awk -v ifc="${IFACE}:" '{sub(/^ +/,"")} index($0, ifc)==1 {sub(/^[^:]+:/,""); printf "%s,%s,%s,%s,%s,%s", $1, $2, $4, $9, $10, $12}' /proc/net/dev)
    udp=$(awk '/^Udp:/ { if (!h) { for (i=2;i<=NF;i++) col[$i]=i; h=1 } else {
                printf "%s,%s,%s,%s,%s,%s", $col["InDatagrams"], $col["NoPorts"], $col["InErrors"],
                       $col["OutDatagrams"], $col["RcvbufErrors"], $col["SndbufErrors"] } }' /proc/net/snmp)
    echo "${ts},${busy},${total},${percpu},${dev},${udp}" >> "$HOST_CSV"
}

sample_threads() {
    local ts="$1" pid tdir st rest
    for pid in $(pgrep ${PUID:+-u "$PUID"} -x "$PROCNAME" 2>/dev/null); do
        for tdir in /proc/"$pid"/task/*; do
            st=$(cat "$tdir/stat" 2>/dev/null) || continue
            # Fields after "pid (comm) ": state ppid ... utime is the 12th, stime the 13th.
            rest="${st##*) }"
            # shellcheck disable=SC2086
            set -- $rest
            local tname
            tname=$(tr -d ',\n' < "$tdir/comm" 2>/dev/null)
            echo "${ts},${pid},${2},${tdir##*/},${tname},${12},${13}"
        done
    done >> "$THR_CSV"
}

while true; do
    ts=$(date +%s.%N)
    sample_host "$ts"
    [[ -n "$PROCNAME" ]] && sample_threads "$ts"
    sleep "$INTERVAL" &
    wait $!
done
