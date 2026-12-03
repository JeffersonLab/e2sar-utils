#!/bin/bash
#
# Run a command on one of the LB-sweep hosts (specs/12-03-26-parameter-sweep-test.md),
# using the hosts and ssh options from sweep.conf, including the jump through
# perlmutter.nersc.gov to the pinned login node.
#
# Usage:
#   tests/lb_sweep/remote.sh sender|recv 'command ...'    run a command
#   tests/lb_sweep/remote.sh sender|recv < script.sh      run a bash script read from stdin
#   tests/lb_sweep/remote.sh sender|recv --uri 'cmd'      run cmd with EJFAT_URI exported
#                                                         (read from EJFAT_URI_FILE, passed on
#                                                         stdin; never on a command line)
# Options (before the host):
#   --conf FILE   configuration [tests/lb_sweep/sweep.conf]
#
# The command always runs under bash on the remote side, whatever the login shell is
# (ejfat-fs uses tcsh). NERSC login banners are suppressed via LogLevel=QUIET in
# RECV_SSH_OPTS. The exit status is that of the remote command (255 = ssh failure).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$SCRIPT_DIR/sweep.conf"

usage() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; exit "${1:-0}"; }
die()   { echo "remote.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --conf)    CONF="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        *)         break ;;
    esac
done

TARGET="${1:-}"; shift || true
WITH_URI=false
if [[ "${1:-}" == "--uri" ]]; then WITH_URI=true; shift; fi
CMD="$*"

[[ "$TARGET" == sender || "$TARGET" == recv ]] || usage 2
[[ -r "$CONF" ]] || die "config not found: $CONF (copy sweep.conf.example to sweep.conf)"
# shellcheck source=sweep.conf.example
source "$CONF"

SSH_BASE=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15)
if [[ "$TARGET" == sender ]]; then
    [[ -n "${SENDER_HOST:-}" ]] || die "sweep.conf: SENDER_HOST is not set"
    HOST="$SENDER_HOST"
    # shellcheck disable=SC2206  # extra options are word-split on purpose
    OPTS=("${SSH_BASE[@]}" ${SENDER_SSH_OPTS:-})
else
    [[ -n "${RECV_HOST:-}" ]] || die "sweep.conf: RECV_HOST is not set"
    HOST="$RECV_HOST"
    # shellcheck disable=SC2206
    OPTS=("${SSH_BASE[@]}" ${RECV_SSH_OPTS:-})
    [[ -n "${RECV_PROXY:-}" ]] && OPTS+=(-o "ProxyCommand=$RECV_PROXY")
fi

# Commands travel base64-encoded as an argument to bash (see run_point.sh), so the remote
# login shell (tcsh on ejfat-fs) never parses them; stdin stays free for the URI or a script.
rbash() { local b; b=$(printf '%s' "$*" | base64 | tr -d '\n'); printf "bash -c 'eval \"\$(echo \"\$0\" | base64 -d)\"' %s" "$b"; }

if [[ "$WITH_URI" == true ]]; then
    [[ -n "$CMD" ]] || die "--uri needs a command"
    [[ -r "${EJFAT_URI_FILE:-}" ]] || die "EJFAT_URI_FILE not readable: ${EJFAT_URI_FILE:-unset}"
    REMOTE="read -r EJFAT_URI; export EJFAT_URI; $CMD"
    exec ssh "${OPTS[@]}" "$HOST" "$(rbash "$REMOTE")" < "$EJFAT_URI_FILE"
elif [[ -n "$CMD" ]]; then
    exec ssh -n "${OPTS[@]}" "$HOST" "$(rbash "$CMD")"
else
    # No command: run the script on stdin.
    [[ -t 0 ]] && die "no command given and stdin is a terminal"
    exec ssh "${OPTS[@]}" "$HOST" 'bash -s'
fi
