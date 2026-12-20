#!/usr/bin/env bash
set -Eeuo pipefail

# Tari XTM-RX (RandomX) - Kryptex US
# Berjalan tanpa batas waktu.
#
# Contoh:
# THREADS=8 MINER_USERNAME='username.worker' bash kk.sh

for c in wget tar gzip md5sum nproc tr mktemp sleep; do
    command -v "$c" >/dev/null 2>&1 || {
        echo "Error: perintah '$c' tidak ditemukan." >&2
        exit 1
    }
done

# Konfigurasi dapat diubah lewat environment variable.
POOL="${POOL:-xtm-rx-us.kryptex.network:7038}"
MINER_USERNAME="${MINER_USERNAME:-krxX82WVJ2.wsrig}"
SRB_VERSION="${SRB_VERSION:-3.9.6}"
THREADS="${THREADS:-$(nproc)}"

ALGO="randomx"

if [ -z "$MINER_USERNAME" ]; then
    echo "Error: MINER_USERNAME tidak boleh kosong." >&2
    exit 1
fi

if ! [[ "$THREADS" =~ ^[0-9]+$ ]] || [ "$THREADS" -lt 1 ]; then
    echo "Error: THREADS harus bilangan bulat positif: '$THREADS'." >&2
    exit 1
fi

SRB_TAG="${SRB_VERSION//./-}"
DIR="$HOME/srbminer"
INSTALL_DIR="$DIR/SRBMiner-Multi-${SRB_TAG}"
MINER="$INSTALL_DIR/SRBMiner-MULTI"

BASE="https://github.com/doktor83/SRBMiner-Multi/releases/download/${SRB_VERSION}"
TARBALL="SRBMiner-Multi-${SRB_TAG}-Linux.tar.gz"

TMP_DIR=""
PID=""

mkdir -p "$DIR"

# Cegah menjalankan dua instance skrip yang sama.
if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/xmt-kryptex-us.lock"
    flock -n 9 || {
        echo "Skrip XTM lain tampaknya sudah berjalan; keluar." >&2
        exit 1
    }
fi

cleanup() {
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        echo "Menghentikan miner..."
        kill -TERM "$PID" 2>/dev/null || true

        for _ in {1..10}; do
            kill -0 "$PID" 2>/dev/null || break
            sleep 1
        done

        kill -KILL "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi

    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Download dan instal miner jika belum tersedia.
if [ ! -x "$MINER" ]; then
    TMP_DIR="$(mktemp -d "$DIR/.tmp-install.XXXXXX")"

    echo ">> Mengunduh SRBMiner-MULTI v${SRB_VERSION}..."

    wget --timeout=30 --tries=3 --retry-connrefused \
        "$BASE/$TARBALL" \
        -O "$TMP_DIR/$TARBALL"

    wget --timeout=30 --tries=3 --retry-connrefused \
        "$BASE/SRBMiner-Multi-${SRB_TAG}-Linux.tar.md5" \
        -O "$TMP_DIR/checksum.raw"

    tr -d '\r' < "$TMP_DIR/checksum.raw" > "$TMP_DIR/checksum.md5"

    (cd "$TMP_DIR" && md5sum -c checksum.md5)

    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"

    if [ ! -x "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}/SRBMiner-MULTI" ]; then
        echo "Error: binary SRBMiner-MULTI tidak ditemukan." >&2
        exit 1
    fi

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
echo ">> Pool: $POOL"
echo ">> Miner username: $MINER_USERNAME"
echo ">> CPU threads: $THREADS / $(nproc)"
echo ">> Durasi: tanpa batas. Tekan Ctrl+C untuk berhenti."
echo ">> Perhatikan suhu CPU dan konsumsi listrik."

"$MINER" "${MINER_ARGS[@]}" &
PID=$!

RC=0
wait "$PID" || RC=$?
PID=""

echo ">> Miner berhenti dengan kode: $RC"
exit "$RC"
