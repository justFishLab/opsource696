#!/bin/bash
set -euo pipefail

# --- 1. Cek dependency utama SEBELUM dipakai ---
for c in wget tar gzip md5sum nproc nice date sleep tr mktemp; do
    command -v "$c" >/dev/null 2>&1 || { echo "Error: command '$c' tidak ditemukan." >&2; exit 1; }
done

# --- 2. Konfigurasi (bisa dioverride lewat env var) ---
WALLET="${WALLET:-xel:wjgl7e2ucav3jdp823st9x60rhxp4d9hwdfm0drtdwjj8dt64yfsq8k9y0g}"

# Pisahkan pool failover dengan koma ','.
# Catatan: sesuaikan pool PERTAMA dengan lokasi fisik rig/VPS
# (mis. Asia/Indonesia: sg.xelis.herominers.com:1225,hk.xelis.herominers.com:1225,us3.xelis.herominers.com:1225)
POOL="${POOL:-us3.xelis.herominers.com:1225,us2.xelis.herominers.com:1225,sg.xelis.herominers.com:1225}"
PASSWORD="${PASSWORD:-x}"

WORKER_NAME="${WORKER_NAME:-wsvolt}"
# Sanitasi nama worker agar tidak mengandung koma/titik koma/spasi yang mengganggu parsing SRBMiner/pool
WORKER_NAME="$(printf '%s' "$WORKER_NAME" | tr -cs 'A-Za-z0-9_-' '_')"
WORKER_NAME="${WORKER_NAME#_}"
WORKER_NAME="${WORKER_NAME%_}"
[ -n "$WORKER_NAME" ] || WORKER_NAME="wsvolt"

ALGO="${ALGO:-xelishashv3}"
SRB_VERSION="${SRB_VERSION:-3.9.6}"
EXPECTED_SHA256="${EXPECTED_SHA256:-}"   # opsional: pin SHA-256 resmi dari halaman release GitHub
STATIC_DIFF="${STATIC_DIFF-100000}"      # static difficulty HeroMiners (kosongkan "" atau 0 untuk vardiff otomatis)

RUN_TIME="${RUN_TIME:-2h}"               # lama mining per siklus (angka + s/m/h/d)
IDLE_TIME="${IDLE_TIME:-1h}"             # lama istirahat per siklus; 0/0s/0m/0h = mining terus

CORES="$(nproc)"
THREADS="${THREADS:-$(( CORES / 2 ))}"
if ! [[ "$THREADS" =~ ^[0-9]+$ ]]; then
    echo "Error: THREADS harus berupa bilangan bulat non-negatif (dapat: '$THREADS')." >&2
    exit 1
fi
THREADS=$(( 10#$THREADS ))
[ "$THREADS" -ge 1 ] || THREADS=1

# --- 3. Parameter ketahanan koneksi (mitigasi socket error 104 / ECONNRESET) ---
USE_TLS="${USE_TLS:-true}"               # HeroMiners mendukung TCP & TLS di port 1225
KEEPALIVE="${KEEPALIVE:-true}"           # matikan (false) jika pool menolak mining.ping
RETRY_TIME="${RETRY_TIME:-5}"            # jeda (detik) sebelum reconnect; hindari 0-1 agar tidak kena rate-limit
GIVE_UP_LIMIT="${GIVE_UP_LIMIT:-3}"      # gagal konek N kali -> pindah ke pool failover
MAIN_POOL_RECONNECT="${MAIN_POOL_RECONNECT:-600}"  # coba kembali ke pool utama (detik, min 120)
JOB_TIMEOUT="${JOB_TIMEOUT:-180}"        # reconnect jika tidak ada job baru selama N detik
MAX_NO_SUBMIT_RESP="${MAX_NO_SUBMIT_RESP:-5}"      # reconnect jika N submit tidak dijawab pool
MAX_NO_SHARE_SENT="${MAX_NO_SHARE_SENT:-0}"        # 0 = nonaktif; isi mis. 1800 hanya jika hashrate cukup cepat
LOG_FILE="${LOG_FILE:-}"                 # opsional: path file log SRBMiner
DOH="${DOH:-}"                           # opsional: 0=Google, 1=Cloudflare, 2=Belnet, 3=Dns0

# --- 4. Helper validasi & formatting ---
to_seconds() {
    local val="$1" num unit mult=1
    if [[ "$val" =~ ^([0-9]+)([smhdSMHD]?)$ ]]; then
        num=$(( 10#${BASH_REMATCH[1]} ))
        unit="${BASH_REMATCH[2],,}"
        case "$unit" in
            ""|s) mult=1 ;;
            m)    mult=60 ;;
            h)    mult=3600 ;;
            d)    mult=86400 ;;
        esac
        printf '%d\n' $(( num * mult ))
    else
        echo "Error: format durasi tidak valid: '$val' (contoh: 30m, 2h, 1d, 0)." >&2
        return 1
    fi
}

repeat_join() {
    local item="$1" count="$2" sep="$3" out="$1" i=1
    while [ "$i" -lt "$count" ]; do
        out="${out}${sep}${item}"
        i=$(( i + 1 ))
    done
    printf '%s\n' "$out"
}

require_uint() {
    local name="$1" val="$2"
    if ! [[ "$val" =~ ^[0-9]+$ ]]; then
        echo "Error: $name harus bilangan bulat non-negatif (dapat: '$val')." >&2
        exit 1
    fi
}

require_bool() {
    local name="$1" val="$2"
    if [ "$val" != "true" ] && [ "$val" != "false" ]; then
        echo "Error: $name harus 'true' atau 'false' (dapat: '$val')." >&2
        exit 1
    fi
}

RUN_SEC="$(to_seconds "$RUN_TIME")"
IDLE_SEC="$(to_seconds "$IDLE_TIME")"
if [ "$IDLE_SEC" -gt 0 ] && [ "$RUN_SEC" -le 0 ]; then
    echo "Error: RUN_TIME harus > 0 saat IDLE_TIME > 0." >&2
    exit 1
fi
require_bool USE_TLS "$USE_TLS"
require_bool KEEPALIVE "$KEEPALIVE"
require_uint RETRY_TIME "$RETRY_TIME"
require_uint GIVE_UP_LIMIT "$GIVE_UP_LIMIT"
require_uint MAIN_POOL_RECONNECT "$MAIN_POOL_RECONNECT"
require_uint JOB_TIMEOUT "$JOB_TIMEOUT"
require_uint MAX_NO_SUBMIT_RESP "$MAX_NO_SUBMIT_RESP"
require_uint MAX_NO_SHARE_SENT "$MAX_NO_SHARE_SENT"
MAIN_POOL_RECONNECT=$(( 10#$MAIN_POOL_RECONNECT ))
MAX_NO_SHARE_SENT=$(( 10#$MAX_NO_SHARE_SENT ))
[ "$MAIN_POOL_RECONNECT" -ge 120 ] || MAIN_POOL_RECONNECT=120
if [ -n "$STATIC_DIFF" ]; then
    require_uint STATIC_DIFF "$STATIC_DIFF"
    STATIC_DIFF=$(( 10#$STATIC_DIFF ))
    [ "$STATIC_DIFF" -gt 0 ] || STATIC_DIFF=""
fi

# Bersihkan spasi/koma kosong di daftar pool & hitung jumlah pool
IFS=',' read -r -a RAW_POOLS <<< "$POOL"
CLEAN_POOLS=()
for p in "${RAW_POOLS[@]}"; do
    p="$(printf '%s' "$p" | tr -d '[:space:]')"
    [ -n "$p" ] && CLEAN_POOLS+=("$p")
done
if [ "${#CLEAN_POOLS[@]}" -eq 0 ]; then
    echo "Error: daftar POOL kosong." >&2
    exit 1
fi
POOL_COUNT="${#CLEAN_POOLS[@]}"
POOL_LIST="$(IFS=','; printf '%s' "${CLEAN_POOLS[*]}")"

# Sesuaikan jumlah entry parameter per-pool (pemisah ',' kecuali --password pakai '!')
# Format static diff HeroMiners: WALLET.WORKER=DIFF (hanya ditempel ke host herominers.com)
WALLET_ENTRIES=()
for p in "${CLEAN_POOLS[@]}"; do
    host="${p#*://}"
    host="${host%%:*}"
    host="${host,,}"
    if [ -n "$STATIC_DIFF" ] && { [ "$host" = "herominers.com" ] || [[ "$host" == *.herominers.com ]]; }; then
        WALLET_ENTRIES+=("${WALLET}.${WORKER_NAME}=${STATIC_DIFF}")
    else
        WALLET_ENTRIES+=("${WALLET}.${WORKER_NAME}")
    fi
done
WALLET_LIST="$(IFS=','; printf '%s' "${WALLET_ENTRIES[*]}")"
TLS_LIST="$(repeat_join "$USE_TLS" "$POOL_COUNT" ',')"
KEEPALIVE_LIST="$(repeat_join "$KEEPALIVE" "$POOL_COUNT" ',')"
JOB_TIMEOUT_LIST="$(repeat_join "$JOB_TIMEOUT" "$POOL_COUNT" ',')"
if [[ "$PASSWORD" == *"!"* ]]; then
    PASSWORD_LIST="$PASSWORD"
else
    PASSWORD_LIST="$(repeat_join "$PASSWORD" "$POOL_COUNT" '!')"
fi

# --- 5. Direktori & lock single-instance ---
SRB_TAG="${SRB_VERSION//./-}"
DIR="$HOME/srbminer"
INSTALL_DIR="$DIR/SRBMiner-Multi-${SRB_TAG}"
MINER="$INSTALL_DIR/SRBMiner-MULTI"
BASE="https://github.com/doktor83/SRBMiner-Multi/releases/download/${SRB_VERSION}"
TARBALL="SRBMiner-Multi-${SRB_TAG}-Linux.tar.gz"

mkdir -p "$DIR"
cd "$DIR"

if command -v flock >/dev/null 2>&1; then
    exec 9>"$DIR/xels.lock"
    if ! flock -n 9; then
        echo "Info: instance xels.sh lain sudah berjalan (lock: $DIR/xels.lock)." >&2
        exit 0
    fi
fi

# --- 6. State & manajemen sinyal/proses ---
PID=""
SLEEP_PID=""
TMP_DIR=""
STOPPING=0
USE_SETSID=0
command -v setsid >/dev/null 2>&1 && USE_SETSID=1

is_alive() {
    local p="$1" line="" st=""
    [ -n "$p" ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    if [ -r "/proc/$p/stat" ]; then
        IFS= read -r line < "/proc/$p/stat" 2>/dev/null || return 1
        line="${line##*) }"
        st="${line%% *}"
    elif command -v ps >/dev/null 2>&1; then
        st="$(ps -o stat= -p "$p" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    [[ "$st" != Z* ]]
}

kill_pid_graceful() {
    local target="$1" is_pgid="${2:-0}" grace="${3:-10}" i=0
    [ -n "$target" ] || return 0
    is_alive "$target" || return 0

    if [ "$is_pgid" -eq 1 ]; then
        kill -TERM -- "-$target" 2>/dev/null || kill -TERM "$target" 2>/dev/null || true
    else
        kill -TERM "$target" 2>/dev/null || true
    fi

    while [ "$i" -lt "$grace" ]; do
        is_alive "$target" || return 0
        sleep 1
        i=$(( i + 1 ))
    done

    if is_alive "$target"; then
        echo ">> $(date '+%F %T') PID $target tidak merespons SIGTERM, kirim SIGKILL" >&2
        if [ "$is_pgid" -eq 1 ]; then
            kill -KILL -- "-$target" 2>/dev/null || kill -KILL "$target" 2>/dev/null || true
        else
            kill -KILL "$target" 2>/dev/null || true
        fi
    fi
}

stop_sleep() {
    if [ -n "$SLEEP_PID" ]; then
        kill -TERM "$SLEEP_PID" 2>/dev/null || true
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    fi
}

stop_miner() {
    if [ -n "$PID" ]; then
        kill_pid_graceful "$PID" "$USE_SETSID" 10
        wait "$PID" 2>/dev/null || true
        PID=""
    fi
    rm -f "$DIR/miner.pid"
}

cleanup() {
    STOPPING=1
    stop_sleep
    stop_miner
    [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    rm -f "$DIR/script.pid"
}

trap 'STOPPING=1; exit 130' INT
trap 'STOPPING=1; exit 143' TERM
trap 'STOPPING=1; exit 129' HUP
trap cleanup EXIT

printf '%s\n' "$$" > "$DIR/script.pid"

# --- 7. Download & ekstrak atomik + strip CRLF pada .md5 ---
if [ ! -x "$MINER" ]; then
    TMP_DIR="$(mktemp -d "$DIR/.tmp-install.XXXXXX")"
    WGET_BASE=(-q)
    WGET_VER="$(wget --version 2>&1 || true)"
    if [[ "$WGET_VER" == *"GNU Wget"* ]]; then
        WGET_BASE+=(--timeout=30 --tries=3 --retry-connrefused)
    else
        WGET_BASE+=(-T 30)
    fi
    WGET_DL=("${WGET_BASE[@]}")
    if [ -t 2 ] && [[ "$WGET_VER" == *"GNU Wget"* ]]; then
        WGET_HELP="$(wget --help 2>&1 || true)"
        [[ "$WGET_HELP" == *"--show-progress"* ]] && WGET_DL+=(--show-progress)
    fi

    echo ">> Mengunduh SRBMiner-MULTI v${SRB_VERSION}..."
    wget "${WGET_DL[@]}" "$BASE/$TARBALL" -O "$TMP_DIR/$TARBALL"

    if [ -n "$EXPECTED_SHA256" ]; then
        command -v sha256sum >/dev/null 2>&1 || { echo "Error: butuh sha256sum." >&2; exit 1; }
        printf '%s  %s\n' "$EXPECTED_SHA256" "$TMP_DIR/$TARBALL" | sha256sum -c -
    else
        wget "${WGET_BASE[@]}" "$BASE/SRBMiner-Multi-${SRB_TAG}-Linux.tar.md5" -O "$TMP_DIR/checksum.raw"
        tr -d '\r' < "$TMP_DIR/checksum.raw" > "$TMP_DIR/checksum.md5"
        ( cd "$TMP_DIR" && md5sum -c checksum.md5 )
    fi

    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"
    if [ ! -x "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}/SRBMiner-MULTI" ]; then
        echo "Error: binary SRBMiner-MULTI tidak ditemukan setelah ekstrak." >&2
        exit 1
    fi
    rm -rf "$INSTALL_DIR"
    mv "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}" "$INSTALL_DIR"
    rm -rf "$TMP_DIR"
    TMP_DIR=""
fi

# Hentikan miner sisa milik script ini saja (bukan blind pkill global)
if [ -f "$DIR/miner.pid" ]; then
    OLD_PID="$(cat "$DIR/miner.pid" 2>/dev/null || true)"
    if [[ "$OLD_PID" =~ ^[0-9]+$ ]] && is_alive "$OLD_PID"; then
        OLD_COMM=""
        if [ -r "/proc/$OLD_PID/comm" ]; then
            OLD_COMM="$(tr -d '[:space:]' < "/proc/$OLD_PID/comm" 2>/dev/null || true)"
        elif command -v ps >/dev/null 2>&1; then
            OLD_COMM="$(ps -p "$OLD_PID" -o comm= 2>/dev/null | tr -d '[:space:]' || true)"
        fi
        if [ "$OLD_COMM" = "SRBMiner-MULTI" ]; then
            kill_pid_graceful "$OLD_PID" 0 10
        fi
    fi
    rm -f "$DIR/miner.pid"
fi

# --- 8. Susun argumen SRBMiner-MULTI ---
MINER_ARGS=(
    --disable-gpu
    --algorithm "$ALGO"
    --cpu-threads "$THREADS"
    --pool "$POOL_LIST"
    --wallet "$WALLET_LIST"
    --password "$PASSWORD_LIST"
    --tls "$TLS_LIST"
    --keepalive "$KEEPALIVE_LIST"
    --retry-time "$RETRY_TIME"
    --give-up-limit "$GIVE_UP_LIMIT"
    --main-pool-reconnect "$MAIN_POOL_RECONNECT"
    --job-timeout "$JOB_TIMEOUT_LIST"
    --max-no-submit-responses "$MAX_NO_SUBMIT_RESP"
)
[ "$MAX_NO_SHARE_SENT" -gt 0 ] 2>/dev/null && MINER_ARGS+=(--max-no-share-sent "$MAX_NO_SHARE_SENT")
[ -n "$LOG_FILE" ] && MINER_ARGS+=(--log-file "$LOG_FILE" --log-file-mode 1)
[ -n "$DOH" ] && MINER_ARGS+=(--dns-over-https "$DOH")

interruptible_sleep() {
    local secs="$1"
    [ "$secs" -gt 0 ] || return 0
    sleep "$secs" 9>&- &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
}

start_miner() {
    echo ">> $(date '+%F %T') mulai mining (worker=$WORKER_NAME, diff=${STATIC_DIFF:-vardiff}, threads=$THREADS/$CORES, pools=$POOL_COUNT, tls=$USE_TLS)"
    if [ "$USE_SETSID" -eq 1 ]; then
        setsid nice -n 19 "$MINER" "${MINER_ARGS[@]}" 9>&- &
    else
        nice -n 19 "$MINER" "${MINER_ARGS[@]}" 9>&- &
    fi
    PID=$!
    printf '%s\n' "$PID" > "$DIR/miner.pid"
}

# --- 9. Main loop (pantau crash + exponential backoff) ---
BACKOFF=5
echo ">> $CORES core terdeteksi, pakai $THREADS thread. Mining ${RUN_SEC}s, idle ${IDLE_SEC}s."

while [ "$STOPPING" -eq 0 ]; do
    if [ "$IDLE_SEC" -eq 0 ]; then
        start_ts="$(date +%s)"
        start_miner
        rc=0
        wait "$PID" 2>/dev/null || rc=$?
        PID=""
        rm -f "$DIR/miner.pid"
        [ "$STOPPING" -eq 0 ] || break

        uptime=$(( $(date +%s) - start_ts ))
        [ "$uptime" -lt 60 ] || BACKOFF=5
        echo ">> $(date '+%F %T') miner keluar (exit=$rc, uptime=${uptime}s). Restart dalam ${BACKOFF}s..."
        interruptible_sleep "$BACKOFF"
        if [ "$uptime" -lt 60 ]; then
            BACKOFF=$(( BACKOFF * 2 ))
            [ "$BACKOFF" -le 60 ] || BACKOFF=60
        fi
    else
        cycle_end=$(( $(date +%s) + RUN_SEC ))
        while [ "$STOPPING" -eq 0 ]; do
            now="$(date +%s)"
            rem=$(( cycle_end - now ))
            [ "$rem" -gt 0 ] || break

            start_ts="$now"
            start_miner

            while [ "$STOPPING" -eq 0 ]; do
                if ! is_alive "$PID"; then
                    rc=0
                    wait "$PID" 2>/dev/null || rc=$?
                    PID=""
                    rm -f "$DIR/miner.pid"
                    uptime=$(( $(date +%s) - start_ts ))
                    [ "$uptime" -lt 60 ] || BACKOFF=5
                    rem=$(( cycle_end - $(date +%s) ))
                    [ "$rem" -gt 0 ] || break
                    wait_s="$BACKOFF"
                    [ "$wait_s" -le "$rem" ] || wait_s="$rem"
                    echo ">> $(date '+%F %T') miner keluar lebih awal (exit=$rc, uptime=${uptime}s). Restart dalam ${wait_s}s..."
                    interruptible_sleep "$wait_s"
                    if [ "$uptime" -lt 60 ]; then
                        BACKOFF=$(( BACKOFF * 2 ))
                        [ "$BACKOFF" -le 60 ] || BACKOFF=60
                    fi
                    break
                fi

                rem=$(( cycle_end - $(date +%s) ))
                [ "$rem" -gt 0 ] || break
                step=2
                if [ "$rem" -lt "$step" ]; then step="$rem"; fi
                interruptible_sleep "$step"
            done
        done

        [ "$STOPPING" -eq 0 ] || break
        stop_miner
        echo ">> $(date '+%F %T') idle ${IDLE_SEC}s"
        interruptible_sleep "$IDLE_SEC"
    fi
done
