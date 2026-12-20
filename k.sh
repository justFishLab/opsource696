#!/usr/bin/env bash
set -Eeuo pipefail

# Tari XTM-RX (RandomX) test miner for Kryptex US pool.
# Run: bash xmt-kryptex-us-test.sh
# Uses the Kryptex username below and the US pool address supplied by the user.
# Optional: THREADS=8 RUN_TIME=5m MINER_USERNAME='krx...worker' bash xmt-kryptex-us-test.sh

for c in wget tar gzip md5sum nproc tr mktemp date sleep; do
    command -v "$c" >/dev/null 2>&1 || {
        echo "Error: required command '$c' was not found." >&2
        exit 1
    }
done

POOL="${POOL:-xtm-rx-us.kryptex.network:8038}"
MINER_USERNAME="${MINER_USERNAME:-krxX82WVJ2.wsrig}"
if [ -z "$MINER_USERNAME" ]; then
    echo "Error: MINER_USERNAME must not be empty." >&2
    exit 1
fi

ALGO="randomx"
SRB_VERSION="${SRB_VERSION:-3.9.6}"
THREADS="${THREADS:-$(nproc)}"  # all available logical CPU threads by default
RUN_TIME="${RUN_TIME:-10m}"    # short test; miner stops automatically after this duration

if ! [[ "$THREADS" =~ ^[0-9]+$ ]] || [ "$THREADS" -lt 1 ]; then
    echo "Error: THREADS must be a positive whole number (got '$THREADS')." >&2
    exit 1
fi

# Parse duration: integer optionally followed by s, m, h, or d.
if [[ "$RUN_TIME" =~ ^([0-9]+)([smhdSMHD]?)$ ]]; then
    DURATION_NUM="${BASH_REMATCH[1]}"
    DURATION_UNIT="${BASH_REMATCH[2],,}"
    case "$DURATION_UNIT" in
        ""|s) RUN_SECONDS=$((10#$DURATION_NUM)) ;;
        m)    RUN_SECONDS=$((10#$DURATION_NUM * 60)) ;;
        h)    RUN_SECONDS=$((10#$DURATION_NUM * 3600)) ;;
        d)    RUN_SECONDS=$((10#$DURATION_NUM * 86400)) ;;
    esac
else
    echo "Error: invalid RUN_TIME '$RUN_TIME' (examples: 30s, 5m, 1h)." >&2
    exit 1
fi
[ "$RUN_SECONDS" -gt 0 ] || { echo "Error: RUN_TIME must be greater than zero." >&2; exit 1; }

SRB_TAG="${SRB_VERSION//./-}"
DIR="$HOME/srbminer"
INSTALL_DIR="$DIR/SRBMiner-Multi-${SRB_TAG}"
MINER="$INSTALL_DIR/SRBMiner-MULTI"
BASE="https://github.com/doktor83/SRBMiner-Multi/releases/download/${SRB_VERSION}"
TARBALL="SRBMiner-Multi-${SRB_TAG}-Linux.tar.gz"
TMP_DIR=""
PID=""

mkdir -p "$DIR"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/xmt-kryptex-us.lock"
    flock -n 9 || { echo "Another XTM test script appears to be running; exiting." >&2; exit 0; }
fi

cleanup() {
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        echo "Stopping miner..."
        kill -TERM "$PID" 2>/dev/null || true
        for _ in {1..10}; do
            kill -0 "$PID" 2>/dev/null || break
            sleep 1
        done
        kill -KILL "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [ ! -x "$MINER" ]; then
