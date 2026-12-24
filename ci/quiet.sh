#!/usr/bin/env bash
# ci/quiet.sh <log file> <command...>: run a step with its full output in <log file> (on the runner only) and print a
# short summary with home paths, IPs and hostnames removed, for logs that may end up somewhere shared (e.g. Actions logs).
LOG=$1; shift
mkdir -p "$(dirname "$LOG")"
scrub() { sed -E "s#$HOME#~#g; s#/(Users|home)/[^/ ]+#~#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip>#g; s#(https?://)[^/ ]+#\1<host>#g"; }
if "$@" > "$LOG" 2>&1; then
    grep -E "^== |sha256|entries, |listed|published|FAIL|privacy scan|Ran [0-9]" "$LOG" | scrub | tail -25
    echo "ok (full log on the runner: $(basename "$LOG"))"
else
    code=$?
    tail -40 "$LOG" | scrub
    echo "FAILED (exit $code); full log on the runner: $(basename "$LOG")"
    exit $code
fi
