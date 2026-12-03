#!/bin/bash
# Usage: nic_sampler.sh <out.csv> <iface> [iface...]
# Every 1 s, appends one row per interface: ts,iface,<all ethtool -S counters as name=value;...>
# Runs until killed. Used for the 2026-12-03 loss-location follow-up.
OUT="$1"; shift
trap 'exit 0' TERM INT
ET=/usr/sbin/ethtool; [[ -x $ET ]] || ET=$(command -v ethtool)
while true; do
  ts=$(date +%s.%N)
  for i in "$@"; do
    printf '%s,%s,%s\n' "$ts" "$i" "$($ET -S "$i" 2>/dev/null | awk -F: 'NR>1{gsub(/ /,"",$1); gsub(/ /,"",$2); printf "%s=%s;", $1, $2}')"
  done >> "$OUT"
  sleep 1 & wait $!
done
