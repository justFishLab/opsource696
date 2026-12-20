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
    TMP_DIR="$(mktemp -d "$DIR/.tmp-install.XXXXXX")"
    echo ">> Downloading official SRBMiner-MULTI v${SRB_VERSION}..."
    wget --timeout=30 --tries=3 --retry-connrefused "$BASE/$TARBALL" -O "$TMP_DIR/$TARBALL"
    wget --timeout=30 --tries=3 --retry-connrefused \
        "$BASE/SRBMiner-Multi-${SRB_TAG}-Linux.tar.md5" -O "$TMP_DIR/checksum.raw"
    tr -d '\r' < "$TMP_DIR/checksum.raw" > "$TMP_DIR/checksum.md5"
    (cd "$TMP_DIR" && md5sum -c checksum.md5)
    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"
    [ -x "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}/SRBMiner-MULTI" ] || {
        echo "Error: SRBMiner-MULTI binary not found in downloaded archive." >&2
        exit 1
    }
    rm -rf "$INSTALL_DIR"
    mv "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}" "$INSTALL_DIR"
    rm -rf "$TMP_DIR"
    TMP_DIR=""
fi

MINER_ARGS=(
    --disable-gpu
    --algorithm "$ALGO"
    --cpu-threads "$THREADS"
    --pool "$POOL"
    --wallet "$MINER_USERNAME"
    --password x
    --tls false
    --keepalive true
    --retry-time 5
)

echo ">> Tari XTM-RX / RandomX"
echo ">> Pool: $POOL | Miner username: $MINER_USERNAME | CPU threads: $THREADS / $(nproc)"
echo ">> Test duration: ${RUN_TIME}. Press Ctrl+C to stop earlier."
echo ">> Warning: all selected CPU threads will be used; check temperatures and power draw."

"$MINER" "${MINER_ARGS[@]}" &
PID=$!
END_AT=$((SECONDS + RUN_SECONDS))

while kill -0 "$PID" 2>/dev/null && [ "$SECONDS" -lt "$END_AT" ]; do
    sleep 1
done

if kill -0 "$PID" 2>/dev/null; then
    echo ">> Test duration reached; stopping miner."
    kill -TERM "$PID" 2>/dev/null || true
    for _ in {1..10}; do
        kill -0 "$PID" 2>/dev/null || break
        sleep 1
    done
    kill -KILL "$PID" 2>/dev/null || true
fi

RC=0
wait "$PID" || RC=$?
PID=""
echo ">> Miner exited (code $RC)."
