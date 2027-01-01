#!/usr/bin/env bash

set -eo pipefail

ITERATIONS="${1:-5}"
INTERVAL="${INTERVAL:-0.5}"

# -----------------------------------------------------------------------------
# Deployment configuration
#
# Load the shared config written by the bootstraps so the controller IP and
# node identity are consistent across the three repositories. Values already
# set in the environment win over the config file, so per-run overrides
# (TARGET_DEVICE=... TARGET_NODE_IP=... ./test-...) still work as before.
# -----------------------------------------------------------------------------
QUANTUM_SDN_CONF="${HOME}/.quantum-sdn/config.env"
if [ -f "$QUANTUM_SDN_CONF" ]; then
    while IFS='=' read -r k v; do
        case "$k" in ''|\#*) continue ;; esac
        if [ -z "${!k:-}" ]; then
            printf -v "$k" '%s' "$v"
            export "$k"
        fi
    done < "$QUANTUM_SDN_CONF"
fi

TARGET_DEVICE="${TARGET_DEVICE:-${QUANTUM_NODE_ID:-quantum-node-1}}"
TARGET_NODE_IP="${TARGET_NODE_IP:-${QUANTUM_NODE_IP:-172.21.128.254}}"

# If TARGET_NODE_IP was set to something that is not a dotted-quad IP
# (typically the topo entity name, per the historical convention
# "TARGET_DEVICE=X TARGET_NODE_IP=X ./test-..."), fall back to the
# configured node IP. The gateway would otherwise forward a hostname
# to the southbound adapter, which cannot resolve it inside the
# cluster.
# -----------------------------------------------------------------------------
# Target address resolution
#
# For physical targets (quantum-node-1, etc.), TARGET_NODE_IP is expected to be
# an IP address. If the user passed the topo entity name instead (the historical
# convention "TARGET_DEVICE=X TARGET_NODE_IP=X"), we fall back to the configured
# BeagleBone IP.
#
# For simulator targets (devicesim-1, testdevice-1, ...), TARGET_NODE_IP is
# expected to be the in-cluster service address (e.g. device-simulator:11161).
# We must NOT coerce it to the BeagleBone IP, because then every mode would
# silently measure the wrong device.
# -----------------------------------------------------------------------------
case "$TARGET_DEVICE" in
    devicesim-*|testdevice-*|sim-*|*-sim)
        # Simulator: keep whatever TARGET_NODE_IP the user provided. If it is
        # still the topo entity name, replace it with the known service address.
        if [[ ! "$TARGET_NODE_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$ ]] \
           && [[ "$TARGET_NODE_IP" != *:* ]]; then
            SIM_RESOLVED="device-simulator:11161"
            echo "[*] TARGET_NODE_IP='${TARGET_NODE_IP}' is not a service address; using '${SIM_RESOLVED}'"
            TARGET_NODE_IP="${SIM_RESOLVED}"
        fi
        ;;
    *)
        # Physical device: original coercion logic.
        if [[ ! "$TARGET_NODE_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            RESOLVED="${QUANTUM_NODE_IP:-172.21.128.254}"
            echo "[*] TARGET_NODE_IP='${TARGET_NODE_IP}' is not an IP; using '${RESOLVED}'"
            TARGET_NODE_IP="${RESOLVED}"
        fi
        ;;
esac

# -----------------------------------------------------------------------------
# Simulator detection
#
# The SB probes (sb_probe*.py) point at TARGET_NODE_IP, i.e. the *physical*
# BeagleBone. When the user selects an in-cluster simulator (devicesim-1,
# testdevice-1, ...) there is no matching physical device behind those IPs,
# so the SB columns would either time out or — worse — silently report the
# state of an unrelated BeagleBone. In both cases the numbers are meaningless.
#
# We detect well-known simulator target names and force SB confirmation off
# for the run. The NB columns and Mode 5/6 will then report NB-only timings,
# which is the only thing that is actually being measured against the sim.
# -----------------------------------------------------------------------------
case "$TARGET_DEVICE" in
    devicesim-*|testdevice-*|sim-*|*-sim)
        if [ "$SB_CONFIRM_MODE" != "off" ]; then
            echo "[*] Target '${TARGET_DEVICE}' is a simulator; disabling SB confirmation."
            echo "    (SB probes target TARGET_NODE_IP=${TARGET_NODE_IP}, which is a"
            echo "     physical device, not the simulator. SB columns would be misleading.)"
            SB_CONFIRM_MODE="off"
        fi
        ;;
esac

# CONTROLLER_HOST is set above from the config file (default 172.21.2.23).
# The fallback below only fires if the file does not exist and the shell
# did not export a value.
CONTROLLER_HOST="${CONTROLLER_HOST:-172.21.2.23}"
export CONTROLLER_HOST

# All the modes go through onos-config, by the RESTCONF gateway (TCP 8181) or
# directly by gNMI (TCP 5150).
ONOS_GNMI_TARGET="${CONTROLLER_HOST}:5150"

# --- Southbound confirmation ---
SB_CONFIRM_MODE="${SB_CONFIRM_MODE:-warn}"        # off | warn | strict
SB_CONFIRM_TIMEOUT_MS="${SB_CONFIRM_TIMEOUT_MS:-5000}"
SB_CONFIRM_POLL_MS="${SB_CONFIRM_POLL_MS:-10}"
SB_GNMI_TARGET="${SB_GNMI_TARGET:-${TARGET_NODE_IP}:50051}"

# RESTCONF gateway address (pre-flight check)
RESTCONF_GW_URL="${RESTCONF_GW_URL:-http://${CONTROLLER_HOST}:8181/restconf/data/example-quantum-switching-terminal-service:quantum-services/cross-connect-service}"

RESULTS_FILE="/tmp/sdn_benchmark_raw.txt"
SUMMARY_FILE="/tmp/sdn_benchmark_summary.txt"
FIFO_IN="/tmp/gnmi_fifo_in_$$"
FIFO_OUT="/tmp/gnmi_fifo_out_$$"
FIFO_SB_IN="/tmp/gnmi_sb_fifo_in_$$"
FIFO_SB_OUT="/tmp/gnmi_sb_fifo_out_$$"
GNMI_DEBUG_LOG="/tmp/gnmi_debug.log"

rm -f "$RESULTS_FILE" "$SUMMARY_FILE" "$FIFO_IN" "$FIFO_OUT" \
      "$FIFO_SB_IN" "$FIFO_SB_OUT" "$GNMI_DEBUG_LOG"

# Python binary path setup
PYTHON_BIN="python3"
if [ -f "./.venv/bin/python3" ]; then
    PYTHON_BIN="./.venv/bin/python3"
fi

# -----------------------------------------------------------------------------
# Pre-flight checks
# -----------------------------------------------------------------------------
preflight_failed=0

echo "=================================================================="
echo "  Pre-flight checks"
echo "  gNMI endpoint:     ${ONOS_GNMI_TARGET}"
echo "  RESTCONF endpoint: ${CONTROLLER_HOST}:8181"
echo "=================================================================="

# 1. Python interpreter
if [ ! -x "$PYTHON_BIN" ]; then
    echo "[!] ERROR: Python interpreter not found or not executable: $PYTHON_BIN"
    preflight_failed=1
else
    echo "    [OK] Python: $PYTHON_BIN"
fi

# 2. gNMI stubs (daemon imports gnmi_pb2 / gnmi_pb2_grpc)
if [ "$preflight_failed" -eq 0 ]; then
    if ! "$PYTHON_BIN" -c "import sys; sys.path.insert(0, 'proto'); import gnmi_pb2, gnmi_pb2_grpc" >/dev/null 2>&1; then
        echo "[!] ERROR: gNMI stubs (gnmi_pb2 / gnmi_pb2_grpc) are not importable."
        echo "    Run the bootstrap to generate them:"
        echo "      ./bootstrap-oss-terminal.sh"
        preflight_failed=1
    else
        echo "    [OK] gNMI stubs importable"
    fi
fi

# 3. Client certs of onos-config (mTLS)
if [ "$preflight_failed" -eq 0 ]; then
    for c in /etc/onos/certs/client1.crt \
             /etc/onos/certs/client1.key \
             /etc/onos/certs/tls.cacrt; do
        if [ ! -f "$c" ]; then
            echo "[!] ERROR: missing $c"
            preflight_failed=1
        elif [ ! -r "$c" ]; then
            echo "[!] ERROR: $c is not readable by $USER"
            preflight_failed=1
        else
            echo "    [OK] $c present and readable"
        fi
    done

    # Cert subject sanity check: the client cert must NOT have the server's CN.
    if [ -f /etc/onos/certs/client1.crt ]; then
        cn=$(openssl x509 -in /etc/onos/certs/client1.crt -noout -subject 2>/dev/null \
             | sed -n 's/.*CN *= *\([^,]*\).*/\1/p')
        if [ -z "$cn" ]; then
            echo "[!] ERROR: could not read subject from /etc/onos/certs/client1.crt"
            preflight_failed=1
        elif [[ "$cn" == onos-config* ]]; then
            echo "[!] ERROR: /etc/onos/certs/client1.crt has CN='$cn', which is the SERVER cert, not a client cert."
            preflight_failed=1
        else
            echo "    [OK] client1.crt subject CN=$cn"
        fi

        # Chain check: the client cert must be signed by the local CA.
        if ! openssl verify -CAfile /etc/onos/certs/tls.cacrt \
                            /etc/onos/certs/client1.crt >/dev/null 2>&1; then
            echo "[!] ERROR: client1.crt is NOT signed by tls.cacrt"
            echo "    The client identity does not belong to the CA that onos-config trusts."
            echo "    Re-copy the cert triplet, e.g.:"
            echo "      sudo cp .certs/uonos/client1.crt /etc/onos/certs/client1.crt"
            echo "      sudo cp .certs/uonos/client1.key /etc/onos/certs/client1.key"
            echo "      sudo cp .certs/uonos/tls.cacrt  /etc/onos/certs/tls.cacrt"
            preflight_failed=1
        else
            echo "    [OK] client1.crt verifies against tls.cacrt"
        fi
    fi
fi

# 4. Reachability of the chosen gNMI endpoint
GNMI_HOST="${ONOS_GNMI_TARGET%%:*}"
GNMI_PORT="${ONOS_GNMI_TARGET##*:}"
if nc -z "$GNMI_HOST" "$GNMI_PORT" 2>/dev/null; then
    echo "    [OK] TCP ${ONOS_GNMI_TARGET} reachable"
else
    echo "[!] ERROR: cannot reach ${ONOS_GNMI_TARGET}"
    preflight_failed=1
fi

# 4b. Southbound endpoints: mandatory for physical devices
case "$TARGET_DEVICE" in
    devicesim-*|testdevice-*|sim-*|*-sim)
        echo "    [--] Simulator target: skipping physical node checks"
        ;;
    *)
        for ep in "$SB_GNMI_TARGET" "${TARGET_NODE_IP}:8300"; do
            if nc -z -w 2 "${ep%%:*}" "${ep##*:}" 2>/dev/null; then
                echo "    [OK] SB endpoint ${ep} reachable"
            else
                echo "[!] ERROR: SB endpoint ${ep} unreachable (is ${TARGET_DEVICE} connected?)"
                preflight_failed=1
            fi
        done
        ;;
esac

# 5. RESTCONF gateway
# Probe the real data URL the benchmark uses, and treat any HTTP reply
# (1xx–5xx) as "reachable". A 404/405 on /restconf/ root is normal and
# does NOT mean the gateway is down.
RESTCONF_PROBE_URL="${RESTCONF_GW_URL}"
HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' "$RESTCONF_PROBE_URL" 2>/dev/null || echo "000")
if [[ "$HTTP_CODE" =~ ^[1-5][0-9][0-9]$ ]]; then
    echo "    [OK] RESTCONF gateway reachable at ${RESTCONF_PROBE_URL} (HTTP ${HTTP_CODE})"
else
    echo "[!] ERROR: RESTCONF gateway not reachable at ${RESTCONF_PROBE_URL} (HTTP ${HTTP_CODE})"
    preflight_failed=1
fi

if [ "$preflight_failed" -ne 0 ]; then
    echo
    echo "[!] Pre-flight checks failed. Aborting."
    exit 1
fi

echo "    All required pre-flight checks passed."
echo

# Native, fork-free microsecond timestamp.
# Bash ≥ 5.0 exposes $EPOCHREALTIME as "sec.usec" (always 6 fractional
# digits). Removing the dot yields an integer in microseconds.
# Fallback to GNU date on older bash; not needed on this box (bash 5.3.9).
if [[ -n "${EPOCHREALTIME:-}" ]]; then
    now_us() { printf '%s' "${EPOCHREALTIME/./}"; }
else
    now_us() { date +%s%6N; }
fi

# Kept as a thin alias for compatibility. Fork-free now.
get_time_ms() { printf '%s' "$(( $(now_us) / 1000 ))"; }

# Fork-free millisecond sleep. GNU sleep supports fractional seconds;
# falls back to Python only if that fails (e.g. BusyBox sleep).
sleep_frac_ms() {
    sleep "$(printf '%d.%03d' "$(($1 / 1000))" "$(($1 % 1000))")" 2>/dev/null \
        || "$PYTHON_BIN" -c "import time; time.sleep($1 / 1000.0)"
}

calc_stats() {
    $PYTHON_BIN -c '
import sys, math

raw_input = " ".join(sys.argv[1:])
tokens = [t for t in raw_input.split() if t]
vals = []
failures = 0
na_count = 0
for t in tokens:
    if t == "n/a":
        na_count += 1
        continue
    if t in ("FAILED", "TIMEOUT", "ERR", "-", "DEAD") or t.startswith("ERROR"):
        failures += 1
        continue
    try:
        vals.append(float(t))
    except ValueError:
        failures += 1

# All samples are "n/a": the column does not apply to this run.
if vals == [] and failures == 0 and na_count > 0:
    print("n/a")
    import sys as _sys
    _sys.exit(0)

if not vals:
    print("FAIL|FAIL|FAIL|FAIL")
elif failures:
    avg = sum(vals) / len(vals)
    print(f"{avg:.1f}|FAIL|{min(vals):.1f}|{max(vals):.1f}")
else:
    avg = sum(vals) / len(vals)
    std = math.sqrt(sum((x - avg) ** 2 for x in vals) / len(vals))
    print(f"{avg:.1f}|{std:.1f}|{min(vals):.1f}|{max(vals):.1f}")
' "$@"
}

# --- PERSISTENT CLIENT SETUP ---

PY_DAEMON_SCRIPT="./tests/gnmi_daemon.py"

mkfifo "$FIFO_IN" "$FIFO_OUT"

# The daemon keeps one connection to the RESTCONF gateway and one to onos-config.
$PYTHON_BIN "$PY_DAEMON_SCRIPT" "$CONTROLLER_HOST" "$TARGET_DEVICE" < "$FIFO_IN" > "$FIFO_OUT" &
DAEMON_PID=$!

# Open file descriptors on the created FIFOs
exec 3> "$FIFO_IN"
exec 4< "$FIFO_OUT"

SB_DAEMON_PID=""

cleanup() {
    echo "QUIT" >&3 2>/dev/null || true
    if [ -n "$SB_DAEMON_PID" ]; then
        echo "QUIT" >&5 2>/dev/null || true
    fi
    exec 3>&- 2>/dev/null || true
    exec 4<&- 2>/dev/null || true
    exec 5>&- 2>/dev/null || true
    exec 6<&- 2>/dev/null || true
    rm -f "$FIFO_IN" "$FIFO_OUT" "$FIFO_SB_IN" "$FIFO_SB_OUT"
    if [ -n "$DAEMON_PID" ]; then
        kill "$DAEMON_PID" 2>/dev/null || true
    fi
    if [ -n "$SB_DAEMON_PID" ]; then
        kill "$SB_DAEMON_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

sleep 2

# Check whether the daemon is still alive and whether it printed a FATAL line.
if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    DAEMON_MSG=$(head -n1 "$FIFO_OUT" 2>/dev/null || echo "")
    if [[ "$DAEMON_MSG" == FATAL* ]]; then
        echo
        echo "[!] gNMI daemon failed to start:"
        echo "    ${DAEMON_MSG#FATAL|}"
        echo "    See ${GNMI_DEBUG_LOG} for details."
    else
        echo
        echo "[!] gNMI daemon exited unexpectedly."
        echo "    See ${GNMI_DEBUG_LOG} for details."
    fi
    exit 1
fi

exec_op() {
    local op_type="$1" val_arg="$2" sb_proto="$3" nb_proto="$4"
    if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
        echo "FAILED"
        return
    fi
    echo "${op_type}|${val_arg}|${sb_proto}|${nb_proto}" >&3
    local res
    read -r res <&4 || res="FAILED"
    if [[ "$res" == FATAL* ]]; then
        echo "[!] gNMI daemon reported: ${res#FATAL|}" >&2
        echo "FAILED"
        return
    fi
    echo "$res"
}


# --- SB probe lifecycle -------------------------------------------------

# The node has one state for the three protocols, so the same probe (gNMI,
# straight to the node) confirms all the modes.
SB_EXPECT_CONNECT="enabled"
SB_EXPECT_DISCONNECT="disabled"

start_sb_probe() {
    SB_DAEMON_PID=""

    if [ "$SB_CONFIRM_MODE" = "off" ]; then return 0; fi

    local script="./tests/sb_probe.py"

    if [ ! -f "$script" ]; then
        echo "[!] $script not found; disabling SB confirmation" >&2
        SB_CONFIRM_MODE="off"; return 0
    fi

    mkfifo "$FIFO_SB_IN" "$FIFO_SB_OUT"
    local sb_err="/tmp/sb_probe_err.$$"
    : > "$sb_err"
    "$PYTHON_BIN" "$script" "$SB_GNMI_TARGET" \
        < "$FIFO_SB_IN" > "$FIFO_SB_OUT" 2> "$sb_err" &
    SB_DAEMON_PID=$!
    exec 5> "$FIFO_SB_IN"
    exec 6< "$FIFO_SB_OUT"

    sleep 2
    if ! kill -0 "$SB_DAEMON_PID" 2>/dev/null; then
        local msg; msg=$(head -n3 "$sb_err" 2>/dev/null | tr '\n' ' ' || true)
        echo "[!] SB probe failed to start: ${msg:-<no message>}" >&2
        exec 5>&- 2>/dev/null || true
        exec 6<&- 2>/dev/null || true
        rm -f "$FIFO_SB_IN" "$FIFO_SB_OUT" "$sb_err"
        SB_DAEMON_PID=""
        if [ "$SB_CONFIRM_MODE" = "strict" ]; then exit 1; fi
        SB_CONFIRM_MODE="off"
    fi
}

stop_sb_probe() {
    if [ -n "$SB_DAEMON_PID" ]; then
        echo "QUIT" >&5 2>/dev/null || true
        exec 5>&- || true
        exec 6<&- || true
        kill "$SB_DAEMON_PID" 2>/dev/null || true
        wait "$SB_DAEMON_PID" 2>/dev/null || true
        SB_DAEMON_PID=""
        rm -f "$FIFO_SB_IN" "$FIFO_SB_OUT" /tmp/sb_probe_err.$$
    fi
}

wait_sb_state() {
    local expected="$1"
    local timeout_ms="${2:-$SB_CONFIRM_TIMEOUT_MS}"
    if [ -z "$SB_DAEMON_PID" ] || [ -z "$expected" ]; then echo "n/a"; return 0; fi
    if ! kill -0 "$SB_DAEMON_PID" 2>/dev/null; then echo "DEAD"; return 0; fi
    local start_us end_us elapsed_ms resp
    start_us=$(now_us)
    while :; do
        echo "CHECK|${expected}" >&5
        if ! read -r resp <&6; then echo "ERROR|eof"; return 0; fi
        case "$resp" in
            PRESENT)
                end_us=$(now_us)
                elapsed_ms=$(( (end_us - start_us) / 1000 ))
                echo "$elapsed_ms"; return 0 ;;
            ABSENT)  : ;;
            ERROR*)  echo "ERR"; return 0 ;;
            *)       echo "ERROR|bad-response:${resp}"; return 0 ;;
        esac
        end_us=$(now_us)
        elapsed_ms=$(( (end_us - start_us) / 1000 ))
        if [ "$elapsed_ms" -ge "$timeout_ms" ]; then echo "TIMEOUT"; return 0; fi
        sleep_frac_ms "$SB_CONFIRM_POLL_MS"
    done
}

check_step() {
    local step_name="$1" result="$2"
    if [ "$result" == "FAILED" ]; then
        echo >&2
        echo "[!] ERROR: ${step_name} failed. Aborting." >&2
        exit 1
    fi
}

# --- PROTOCOL HELPERS ---

exec_connect() {
    exec_op "SET" "enabled" "$2" "$1"
}

exec_status() {
    exec_op "GET" "" "$2" "$1"
}

exec_disconnect() {
    exec_op "SET" "disabled" "$2" "$1"
}

run_lifecycle_benchmark() {
    local mode_id="$1" mode_name="$2" nb_proto="$3" sb_proto="$4"
    echo "=================================================================="
    echo "  Running Benchmark Mode ${mode_id}: ${mode_name}"
    echo "  Target: ${TARGET_DEVICE} (${TARGET_NODE_IP}) | ${ITERATIONS} Full Trials"
    echo "=================================================================="

    start_sb_probe

    # 1. Unmeasured Pre-Warmup Run
    echo -n "[*] Pre-Warmup Lifecycle Run... "
    wp_conn=$(exec_connect "$nb_proto" "$sb_proto")
    check_step "Warmup Connect" "$wp_conn"
    sleep 1 # added sleep to not carry over the measured times in the following process
    
    wp_stat=$(exec_status "$nb_proto" "$sb_proto")
    check_step "Warmup Status" "$wp_stat"

    wp_disc=$(exec_disconnect "$nb_proto" "$sb_proto")
    check_step "Warmup Disconnect" "$wp_disc"
    echo "Done (Conn: ${wp_conn}ms | Stat: ${wp_stat}ms | Disc: ${wp_disc}ms)"
    sleep 2 # added sleep to not carry over the measured times in the following process

    # 2. Measured Iterations
    local conn_list="" stat_list="" disc_list="" total_list=""
    local sb_conn_list="" sb_disc_list="" e2e_list=""

    for ((i=1; i<=ITERATIONS; i++)); do
        t_conn=$(exec_connect "$nb_proto" "$sb_proto")
        
        t_sb_conn=$(wait_sb_state "$SB_EXPECT_CONNECT")

        sleep 1 # added sleep to not carry over the measured times in the following process
        
        t_stat=$(exec_status "$nb_proto" "$sb_proto")

        sleep 1 # added sleep to not carry over the measured times in the following process

        t_disc=$(exec_disconnect "$nb_proto" "$sb_proto")

        t_sb_disc=$(wait_sb_state "$SB_EXPECT_DISCONNECT")

        sleep 3 # added sleep to not carry over the measured times in the following process
        
        local fail_total=0
        [ "$t_conn" = "FAILED" ] && fail_total=1
        [ "$t_stat" = "FAILED" ] && fail_total=1
        [ "$t_disc" = "FAILED" ] && fail_total=1
        if [ "$SB_CONFIRM_MODE" = "strict" ]; then
            case "$t_sb_conn" in TIMEOUT|ERR*|DEAD) fail_total=1 ;; esac
            case "$t_sb_disc" in TIMEOUT|ERR*|DEAD) fail_total=1 ;; esac
        fi

        # When the gateway couldn't do a live read (adapter endpoint
        # missing → X-Cache-Status: stale), t_stat is "n/a" and can't
        # be summed. Report NB Total and E2E as "n/a" rather than
        # computing a bogus number.
        if [ "$fail_total" -ne 0 ]; then
            t_total="FAILED"
            t_e2e="FAILED"
        elif [ "$t_stat" = "n/a" ]; then
            t_total="n/a"
            t_e2e="n/a"
        else
            t_total=$((t_conn + t_stat + t_disc))
            if [[ "$t_sb_conn" =~ ^[0-9]+$ ]] && \
               [[ "$t_sb_disc" =~ ^[0-9]+$ ]]; then
                t_e2e=$((t_conn + t_stat + t_disc + t_sb_conn + t_sb_disc))
            else
                t_e2e="FAILED"
            fi
        fi

        conn_list="${conn_list} ${t_conn}"
        stat_list="${stat_list} ${t_stat}"
        disc_list="${disc_list} ${t_disc}"
        total_list="${total_list} ${t_total}"
        sb_conn_list="${sb_conn_list} ${t_sb_conn}"
        sb_disc_list="${sb_disc_list} ${t_sb_disc}"
        e2e_list="${e2e_list} ${t_e2e}"

        # Build every numeric field as a pre-formatted string so "n/a"
        # (adapter endpoint missing, or simulator SB disabled) doesn't
        # get a bogus "ms" suffix.
        if [ "$t_conn" = "n/a" ] || [ "$t_conn" = "FAILED" ]; then
            conn_field="  n/a"
        else
            conn_field="$(printf '%5s' "$t_conn")ms"
        fi
        if [ "$t_stat" = "n/a" ] || [ "$t_stat" = "FAILED" ]; then
            stat_field="  n/a"
        else
            stat_field="$(printf '%5s' "$t_stat")ms"
        fi
        if [ "$t_disc" = "n/a" ] || [ "$t_disc" = "FAILED" ]; then
            disc_field="  n/a"
        else
            disc_field="$(printf '%5s' "$t_disc")ms"
        fi
        if [ "$t_total" = "n/a" ] || [ "$t_total" = "FAILED" ]; then
            total_field="  n/a"
        else
            total_field="$(printf '%5s' "$t_total")ms"
        fi
        if [ "$t_sb_conn" = "n/a" ]; then
            sb_conn_field="  n/a"
        else
            sb_conn_field="$(printf '%5s' "$t_sb_conn")ms"
        fi
        if [ "$t_sb_disc" = "n/a" ]; then
            sb_disc_field="  n/a"
        else
            sb_disc_field="$(printf '%5s' "$t_sb_disc")ms"
        fi

        if [ -t 1 ]; then
            # Interactive: overwrite the same line with \r + right-pad to
            # erase any trailing characters from the previous longer line.
            printf "\r  [Trial %2d/%2d] Conn: %s | Stat: %s | Disc: %s | SB-C: %s | SB-D: %s | NB Tot: %s" \
                "$i" "$ITERATIONS" "$conn_field" "$stat_field" "$disc_field" "$sb_conn_field" "$sb_disc_field" "$total_field"
        else
            printf "  [Trial %2d/%2d] Conn: %s | Stat: %s | Disc: %s | SB-C: %s | SB-D: %s | NB Tot: %s\n" \
                "$i" "$ITERATIONS" "$conn_field" "$stat_field" "$disc_field" "$sb_conn_field" "$sb_disc_field" "$total_field"
        fi
        sleep "$INTERVAL"
    done

    # Move to a new line after the in-place bar finishes, so the next
    # mode's header starts cleanly.
    if [ -t 1 ]; then
        printf "\n"
    fi
    stop_sb_probe
    IFS='|' read -r c_avg c_sd c_min c_max <<< "$(calc_stats $conn_list)"
    IFS='|' read -r s_avg s_sd s_min s_max <<< "$(calc_stats $stat_list)"
    IFS='|' read -r d_avg d_sd d_min d_max <<< "$(calc_stats $disc_list)"
    IFS='|' read -r b_avg b_sd b_min b_max <<< "$(calc_stats $sb_conn_list)"
    IFS='|' read -r e_avg e_sd e_min e_max <<< "$(calc_stats $sb_disc_list)"
    IFS='|' read -r t_avg t_sd t_min t_max <<< "$(calc_stats $total_list)"
    IFS='|' read -r x_avg x_sd x_min x_max <<< "$(calc_stats $e2e_list)"

    # calc_stats returns bare "n/a" (no "+/-") when all samples in a
    # column were "n/a". The IFS='|' read then leaves s_sd / t_sd / x_sd
    # empty, and the old "avg +/- sd" format would print "n/a +/- " with
    # a dangling separator. Build each string so it becomes a clean "n/a"
    # in that case, and only "avg +/- sd" when both numbers are real.

    s_str="${s_avg} +/- ${s_sd}"
    [ "$s_avg" = "n/a" ] && s_str="n/a"

    t_str="${t_avg} +/- ${t_sd}"
    [ "$t_avg" = "n/a" ] && t_str="n/a"

    if [ "$SB_CONFIRM_MODE" = "off" ] || [ "$b_avg" = "n/a" ]; then
        b_str="n/a"
        e_str="n/a"
        x_str="${t_avg} +/- ${t_sd}"
    else
        b_str="${b_avg} +/- ${b_sd}"
        e_str="${e_avg} +/- ${e_sd}"
        x_str="${x_avg} +/- ${x_sd}"
    fi

    # Same treatment for x_str: collapse to bare n/a if the underlying
    # E2E average collapsed to n/a.
    [ "$x_avg" = "n/a" ] && x_str="n/a"
    [ "$t_avg" = "n/a" ] && x_str="n/a"

    echo "${mode_id}|${mode_name}|${c_avg} +/- ${c_sd}|${s_str}|${d_avg} +/- ${d_sd}|${b_str}|${e_str}|${t_str}|${x_str}" >> "$SUMMARY_FILE"
    echo ""
}

# Execute Benchmark Modes
run_lifecycle_benchmark "1" "RESTCONF -> NETCONF" "RESTCONF" "NETCONF"
run_lifecycle_benchmark "2" "RESTCONF -> gNOI"    "RESTCONF" "gNOI"
run_lifecycle_benchmark "3" "gNMI -> NETCONF"     "gNMI"     "NETCONF"
run_lifecycle_benchmark "4" "gNMI -> gNOI"        "gNMI"     "gNOI"
run_lifecycle_benchmark "5" "gNMI -> gNMI"        "gNMI"     "gNMI"
run_lifecycle_benchmark "6" "RESTCONF -> gNMI"    "RESTCONF" "gNMI"

# Summary Output Table
#
# Column layout:
#   Mode       benchmark mode id
#   Path       northbound -> southbound protocol pair
#   NB Conn    NorthBound CONNECT     (RESTCONF POST / gNMI Set, measured at this host)
#   NB Stat    NorthBound STATUS read (RESTCONF GET / gNMI Get, measured at this host)
#   NB Disc    NorthBound DISCONNECT  (RESTCONF POST / gNMI Set, measured at this host)
#   SB Conn    SouthBound confirmation of CONNECT   (device-side probe)
#   SB Disc    SouthBound confirmation of DISCONNECT (device-side probe)
#   NB Total   NB Conn + NB Stat + NB Disc  (northbound work only)
#   E2E        NB Total + SB Conn + SB Disc (full lifecycle, controller -> device)
#
# Force a UTF-8 locale so the '±' character is counted as ONE character by
# printf's %-Ns padding. Under LC_ALL=C the '±' counts as two bytes, which
# makes columns drift right on rows whose values contain it.
export LC_ALL=C.UTF-8

if [ "$SB_CONFIRM_MODE" = "off" ]; then
    TARGET_KIND="simulator / SB confirmation disabled"
else
    TARGET_KIND="physical device"
fi

echo "=========================================================================================================="
_trial_word="Trials"; [ "$ITERATIONS" -eq 1 ] && _trial_word="Trial"
echo "                   SDN PROTOCOL BENCHMARK SUMMARY (${ITERATIONS} Full Lifecycle ${_trial_word})                  "
echo "                     Controller: ${CONTROLLER_HOST} (all the modes go through onos-config)"
echo "                     Target: ${TARGET_DEVICE} (${TARGET_NODE_IP}) -- ${TARGET_KIND}"
echo "=========================================================================================================="
if [ "$SB_CONFIRM_MODE" = "off" ]; then
    echo "  NB = Northbound (this host). SB columns are 'n/a' -- no southbound confirmation"
    echo "  was performed for this run (see message above the table for the reason)."
else
    echo "  NB = Northbound (this host)      SB = Southbound (device-side confirmation)"
fi
echo

printf "%-7s | %-20s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s\n" \
    "Mode" "Path" "NB Conn (ms)" "NB Stat (ms)" "NB Disc (ms)" "SB Conn (ms)" "SB Disc (ms)" "NB Total (ms)" "E2E (ms)"

# Print a separator line as long as the header. Using awk to count the
# header width is more robust than maintaining a hard-coded dash string.
HEADER_WIDTH=$(
  printf "%-7s | %-20s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s" \
    "Mode" "Path" "NB Conn (ms)" "NB Stat (ms)" "NB Disc (ms)" "SB Conn (ms)" "SB Disc (ms)" "NB Total (ms)" "E2E (ms)" \
    | awk '{ print length($0) }'
)
printf -- '-%.0s' $(seq 1 "$HEADER_WIDTH"); echo

while IFS='|' read -r mid mname c_stat s_stat d_stat b_stat e_stat t_stat x_stat; do
    printf "%-7s | %-20s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s | %-15s\n" \
        "Mode ${mid}" "${mname}" "${c_stat}" "${s_stat}" "${d_stat}" "${b_stat}" "${e_stat}" "${t_stat}" "${x_stat}"
done < "$SUMMARY_FILE"

# ---------------------------------------------------------------------------
# Derived comparison. Ranks modes by *observed lifecycle* (E2E) rather
# than by NB ACK. Those are different questions and can rank modes
# differently: on the reference run, Mode 5 had the lowest NB Total
# (108 ms) but Modes 2 and 4 had the lowest E2E (216/224 ms). Without
# this view, a reader comparing only NB Total draws the wrong
# conclusion. Only rendered when SB confirmation actually ran.
# ---------------------------------------------------------------------------
if [ "$SB_CONFIRM_MODE" != "off" ]; then
    echo
    echo "----------------------------------------------------------------------------------------------------------"
    echo "DERIVED COMPARISON  (sorted by E2E -- 'fastest' means fastest observed lifecycle, not fastest ACK)"
    echo "----------------------------------------------------------------------------------------------------------"

    D_HEADER=$(printf "%-7s | %-20s | %-10s | %-10s | %-10s | %-6s | %-14s" \
        "Mode" "Path" "NB Total" "SB Total" "E2E" "SB %" "Dominant leg")
    echo "$D_HEADER"
    printf -- '-%.0s' $(seq 1 "${#D_HEADER}"); echo

    _d_tmp=$(mktemp)
    while IFS='|' read -r mid mname c_stat s_stat d_stat b_stat e_stat t_stat x_stat; do
        nb_mean=$(echo "$t_stat" | awk '{print $1}')
        sc_mean=$(echo "$b_stat" | awk '{print $1}')
        sd_mean=$(echo "$e_stat" | awk '{print $1}')
        e2e_mean=$(echo "$x_stat" | awk '{print $1}')
        if [[ "$nb_mean"  =~ ^[0-9.]+$ ]] && \
           [[ "$sc_mean"  =~ ^[0-9.]+$ ]] && \
           [[ "$sd_mean"  =~ ^[0-9.]+$ ]] && \
           [[ "$e2e_mean" =~ ^[0-9.]+$ ]]; then
            sb_total=$(awk -v a="$sc_mean" -v b="$sd_mean" 'BEGIN{printf "%.0f", a+b}')
            sb_pct=$(awk   -v s="$sb_total" -v e="$e2e_mean" \
                           'BEGIN{if(e>0) printf "%.0f", (s/e)*100; else print "?"}')
            dominant=$(awk -v n="$nb_mean" -v s="$sb_total" \
                           'BEGIN{print (s>n ? "SB confirmation" : "NB ack")}')
            printf '%s\t%s\t%s\t%s\t%s\t%s%%\t%s\n' \
                "$mid" "$mname" "$nb_mean" "$sb_total" "$e2e_mean" "$sb_pct" "$dominant" >> "$_d_tmp"
        fi
    done < "$SUMMARY_FILE"

    sort -t$'\t' -k5,5n "$_d_tmp" | \
    while IFS=$'\t' read -r mid mname nb sb e2e pct dom; do
        printf "%-7s | %-20s | %-10s | %-10s | %-10s | %-6s | %-14s\n" \
            "Mode ${mid}" "${mname}" "${nb}" "${sb}" "${e2e}" "${pct}" "${dom}"
    done
    rm -f "$_d_tmp"

    echo "----------------------------------------------------------------------------------------------------------"
fi

echo "=========================================================================================================="
echo
echo "Column legend:"
echo "  NB Conn    Northbound CONNECT      (RESTCONF POST / gNMI Set -- measured at this host)"
echo "  NB Stat    Northbound STATUS read  (RESTCONF GET / gNMI Get -- measured at this host)"
echo "  NB Disc    Northbound DISCONNECT   (RESTCONF POST / gNMI Set -- measured at this host)"
echo "  SB Conn    Southbound confirmation: time until the device reports 'connected'"
echo "  SB Disc    Southbound confirmation: time until the device reports 'disconnected'"
echo "  NB Total   Sum of the three northbound operations (no southbound leg)"
echo "  E2E        NB Total + SB Conn + SB Disc  (full controller-to-device lifecycle)"
