#!/usr/bin/env bash
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/emu-adb-tailscale"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"; [ -n "${FAKE_ADBD_PID:-}" ] && kill "$FAKE_ADBD_PID" 2>/dev/null; exit' EXIT

mkdir -p "$TMPDIR/bin"

# A minimal adbd that answers the CNXN handshake, so the script's verification
# step exercises a real socket.
cat > "$TMPDIR/fake-adbd.py" <<'PY'
import socket, struct, sys, threading

port = int(sys.argv[1])
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', port))
srv.listen(8)

def frame(cmd, data):
    c = int.from_bytes(cmd, 'little')
    return struct.pack('<6I', c, 0x01000000, 256 * 1024, len(data),
                       sum(data) & 0xFFFFFFFF, c ^ 0xFFFFFFFF) + data

def serve(conn):
    try:
        conn.recv(1024)
        conn.sendall(frame(b'CNXN', b'device::ro.product.model=Pixel_7\x00'))
    except OSError:
        pass
    finally:
        conn.close()

while True:
    c, _ = srv.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
PY

cat > "$TMPDIR/bin/adb" <<'ADB'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "$ADB_LOG"

case "$*" in
  "devices -l")
    cat "$ADB_DEVICES_FILE"
    ;;
  *"shell getprop ro.product.model")
    printf 'Pixel_7\n'
    ;;
  *)
    printf 'unexpected adb args: %s\n' "$*" >&2
    exit 2
    ;;
esac
ADB
chmod +x "$TMPDIR/bin/adb"

cat > "$TMPDIR/tailscale" <<'TAILSCALE'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "$TAILSCALE_LOG"

case "$*" in
  "ip -4")
    printf '100.64.12.34\n'
    ;;
  "status --json")
    printf '{"Self":{"DNSName":"testbox.example.ts.net."}}\n'
    ;;
  "serve status --json")
    cat "$TAILSCALE_SERVE_FILE" 2>/dev/null || printf '{}\n'
    ;;
  "serve --bg --yes --tcp="*)
    port="${1#--tcp=}"
    port="${3#--tcp=}"
    for a in "$@"; do
      case "$a" in --tcp=*) port="${a#--tcp=}" ;; esac
    done
    printf '{"TCP":{"%s":{"TCPForward":"x"}}}\n' "$port" > "$TAILSCALE_SERVE_FILE"
    printf 'Available within your tailnet\n'
    ;;
  "serve --tcp="*" off")
    printf '{}\n' > "$TAILSCALE_SERVE_FILE"
    ;;
  *)
    printf 'unexpected tailscale args: %s\n' "$*" >&2
    exit 2
    ;;
esac
TAILSCALE
chmod +x "$TMPDIR/tailscale"

export PATH="$TMPDIR/bin:$PATH"
export ADB_LOG="$TMPDIR/adb.log"
export TAILSCALE_LOG="$TMPDIR/tailscale.log"
export ADB_DEVICES_FILE="$TMPDIR/devices.txt"
export TAILSCALE_SERVE_FILE="$TMPDIR/serve.json"
export EMU_ADB_TAILSCALE_BIN="$TMPDIR/tailscale"
export EMU_ADB_CONFIG="$TMPDIR/config"
unset EMU_ADB_TUNNEL_TARGET

reset_logs() {
  : > "$ADB_LOG"
  : > "$TAILSCALE_LOG"
}

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

# Pick a free high port for the fake adbd and pretend it belongs to an emulator
# whose console port is one below it.
ADBD_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
CONSOLE_PORT="$((ADBD_PORT - 1))"
python3 "$TMPDIR/fake-adbd.py" "$ADBD_PORT" &
FAKE_ADBD_PID=$!
sleep 1

printf 'List of devices attached\nemulator-%s\tdevice product:sdk model:Pixel_7\n\n' "$CONSOLE_PORT" > "$ADB_DEVICES_FILE"

# --- auto-detection, no serial given ---------------------------------------
reset_logs
output="$("$SCRIPT" --port 5599)"
grep -q "Device:      emulator-$CONSOLE_PORT (Pixel_7)" <<<"$output" || fail "device line: $output"
grep -q "Local adbd:  127.0.0.1:$ADBD_PORT (verified)" <<<"$output" || fail "local line: $output"
grep -qx 'Tailnet:     100.64.12.34:5599' <<<"$output" || fail "tailnet line: $output"
# The peer instruction uses the IP form: a peer may not resolve MagicDNS.
grep -q 'adb connect 100.64.12.34:5599' <<<"$output" || fail "connect line: $output"

# The emulator's adbd is already published on host loopback, so the tool must
# not restart it with `adb tcpip`, and must not add an `adb connect` transport.
grep -q 'tcpip' "$ADB_LOG" && fail "adb tcpip must not run for an emulator"
grep -q 'connect' "$ADB_LOG" && fail "adb connect must not run"

# The serve target must be the derived adbd port and an IP literal.
grep -qx "serve --bg --yes --tcp=5599 tcp://127.0.0.1:$ADBD_PORT" "$TAILSCALE_LOG" \
  || fail "serve args: $(cat "$TAILSCALE_LOG")"

# --- a stale 127.0.0.1 transport for the same emulator is not a second device
reset_logs
printf 'List of devices attached\n127.0.0.1:%s\tdevice\nemulator-%s\tdevice\n\n' \
  "$ADBD_PORT" "$CONSOLE_PORT" > "$ADB_DEVICES_FILE"
output="$("$SCRIPT" --port 5599)"
grep -q "Device:      emulator-$CONSOLE_PORT" <<<"$output" || fail "dedup picked wrong serial: $output"

# --- two genuinely different devices must be refused ------------------------
reset_logs
printf 'List of devices attached\nemulator-%s\tdevice\nemulator-5600\tdevice\n\n' \
  "$CONSOLE_PORT" > "$ADB_DEVICES_FILE"
if "$SCRIPT" --port 5599 >/dev/null 2>"$TMPDIR/err"; then
  fail "expected a failure when two devices are ready"
fi
grep -q 'pass --serial' "$TMPDIR/err" || fail "error text: $(cat "$TMPDIR/err")"

# --- a dead local endpoint must not be published ----------------------------
reset_logs
printf 'List of devices attached\nemulator-5600\tdevice\n\n' > "$ADB_DEVICES_FILE"
if "$SCRIPT" --port 5599 >/dev/null 2>"$TMPDIR/err"; then
  fail "expected a failure when nothing listens on the adbd port"
fi
grep -q 'did not answer an ADB handshake' "$TMPDIR/err" || fail "error text: $(cat "$TMPDIR/err")"
grep -q 'serve --bg' "$TAILSCALE_LOG" && fail "serve must not be configured after a failed check"

# --- teardown ---------------------------------------------------------------
reset_logs
output="$("$SCRIPT" --off --port 5599)"
grep -qx 'Removed tailnet exposure on port 5599' <<<"$output" || fail "off output: $output"
grep -qx 'serve --tcp=5599 off' "$TAILSCALE_LOG" || fail "off args: $(cat "$TAILSCALE_LOG")"

# --- tunnel target: config file, then environment, then command line --------
printf 'List of devices attached\nemulator-%s\tdevice\n\n' "$CONSOLE_PORT" > "$ADB_DEVICES_FILE"
if "$SCRIPT" --tunnel --status >/dev/null 2>"$TMPDIR/err"; then
  fail "expected a failure with no tunnel target"
fi
grep -q 'no tunnel target' "$TMPDIR/err" || fail "error text: $(cat "$TMPDIR/err")"
printf '# comment\r\nEMU_ADB_TUNNEL_TARGET=user@file-host\r\n' > "$EMU_ADB_CONFIG"
output="$(XDG_STATE_HOME="$TMPDIR/state" "$SCRIPT" --tunnel --status)"
grep -q 'Tunnel:      down (user@file-host port 5555)' <<<"$output" \
  || fail "config tunnel target: $output"
output="$(EMU_ADB_TUNNEL_TARGET=user@env-host XDG_STATE_HOME="$TMPDIR/state" "$SCRIPT" --tunnel --status)"
grep -q 'Tunnel:      down (user@env-host port 5555)' <<<"$output" \
  || fail "environment tunnel target: $output"
output="$(EMU_ADB_TUNNEL_TARGET=user@env-host XDG_STATE_HOME="$TMPDIR/state" "$SCRIPT" --tunnel user@cli-host --status)"
grep -q 'Tunnel:      down (user@cli-host port 5555)' <<<"$output" \
  || fail "CLI tunnel target: $output"

printf 'all tests passed\n'
