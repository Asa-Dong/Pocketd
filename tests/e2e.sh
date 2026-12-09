#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PK_BIN="${PK_BIN:-$ROOT_DIR/zig-out/bin/pk}"

if [[ ! -x "$PK_BIN" ]]; then
  echo "FAIL: pk binary not found at $PK_BIN" >&2
  exit 1
fi

TMP_RUNTIME="$(mktemp -d /tmp/pocketd-e2e-rt.XXXXXX)"
TMP_STATE="$(mktemp -d /tmp/pocketd-e2e-st.XXXXXX)"
export XDG_RUNTIME_DIR="$TMP_RUNTIME"
export XDG_STATE_HOME="$TMP_STATE"
SOCK="$XDG_RUNTIME_DIR/pocketd/pocketd.sock"
STATE_REV="$XDG_RUNTIME_DIR/pocketd/state.rev"
LOGS_DIR="$XDG_STATE_HOME/pocketd/logs"
DAEMON_PID=""

find_isolated_daemon_pids() {
  python3 - "$TMP_RUNTIME" <<'PY'
import os, sys
target_env = f"XDG_RUNTIME_DIR={sys.argv[1]}".encode("utf-8")
pids = []
for name in os.listdir("/proc"):
    if not name.isdigit():
        continue
    pid = int(name)
    if pid == os.getpid():
        continue
    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            env = f.read().split(b"\x00")
        if target_env not in env:
            continue
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            cmd = f.read().split(b"\x00")
        if b"daemon" in cmd:
            pids.append(pid)
    except OSError:
        pass
for p in sorted(pids):
    print(p)
PY
}

cleanup() {
  local pids
  pids="$(find_isolated_daemon_pids || true)"
  for p in $pids; do
    if kill -0 "$p" 2>/dev/null; then
      kill -TERM "$p" 2>/dev/null || true
    fi
  done
  for p in $pids; do
    for _ in $(seq 1 30); do
      if ! kill -0 "$p" 2>/dev/null; then
        break
      fi
      sleep 0.1
    done
    if kill -0 "$p" 2>/dev/null; then
      kill -KILL "$p" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP_RUNTIME" "$TMP_STATE"
}
trap cleanup EXIT

pass() { echo "  ✓ $1"; }
fail() { echo "  ✖ FAIL: $1" >&2; exit 1; }

echo "==> Running Pocketd E2E tests against $PK_BIN"
echo "    Isolated XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"
echo "    Isolated XDG_STATE_HOME=$XDG_STATE_HOME"

# 1. CLI help, version, and ls before daemon exists
HELP_OUT="$("$PK_BIN" --help)"
[[ "$HELP_OUT" == *"Pocketd (pk)"* ]] || fail "help output missing header"
VER_OUT="$("$PK_BIN" --version)"
[[ "$VER_OUT" == "pk 0.2.0" ]] || fail "unexpected version: $VER_OUT"
LS_EMPTY_JSON="$("$PK_BIN" ls --json)"
python3 - "$LS_EMPTY_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["version"] == "0.2.0"
assert d["running_count"] == 0
assert d["services"] == []
PY
pass "CLI --help, --version, and ls --json before daemon starts"

# 2. Start a service with custom UTF-8 name, env capture, PYTHONUNBUFFERED=1, state.rev, and permissions
POCKETD_TEST_TOKEN="magic-xyz-99" "$PK_BIN" -n "测试服务-Alpha" -- bash -c 'echo "BOOT:$POCKETD_TEST_TOKEN PYBUF:$PYTHONUNBUFFERED"; sleep 60' >/dev/null
sleep 0.2

[[ -S "$SOCK" ]] || fail "daemon socket not created at $SOCK"
[[ -f "$STATE_REV" ]] || fail "state.rev not created at $STATE_REV"
REV_1="$(tr -d '[:space:]' < "$STATE_REV")"
[[ "$REV_1" -ge 1 ]] || fail "expected state.rev >= 1, got $REV_1"

RT_PERM="$(stat -c '%a' "$XDG_RUNTIME_DIR/pocketd")"
[[ "$RT_PERM" == "700" ]] || fail "expected runtime dir permission 700, got $RT_PERM"
SOCK_PERM="$(stat -c '%a' "$SOCK")"
[[ "$SOCK_PERM" == "600" ]] || fail "expected socket permission 600, got $SOCK_PERM"
LOGS_PERM="$(stat -c '%a' "$LOGS_DIR")"
[[ "$LOGS_PERM" == "700" ]] || fail "expected logs dir permission 700, got $LOGS_PERM"

DAEMON_PID="$(find_isolated_daemon_pids | tail -n 1)"
[[ -n "$DAEMON_PID" ]] || fail "could not locate isolated auto-spawned daemon pid"
pass "Auto-spawned daemon, verified 0700 dirs, 0600 socket, and state.rev=$REV_1"

# 3. Single-instance lock safety: launching a second daemon must fail and NOT disturb existing socket
if "$PK_BIN" daemon 2>/dev/null; then
  fail "second pk daemon unexpectedly succeeded despite flock"
fi
[[ -S "$SOCK" ]] || fail "second pk daemon deleted existing socket"
pass "Single-instance flock rejects concurrent daemon without deleting socket"

# 4. Verify ls table output + JSON fields + log location/mode + PYTHONUNBUFFERED=1
LS_TABLE="$("$PK_BIN" ls)"
[[ "$LS_TABLE" == *"测试服务-Alpha"* ]] || fail "pk ls missing service name"
LS_JSON="$("$PK_BIN" ls --json)"
python3 - "$LS_JSON" "$LOGS_DIR" <<'PY'
import json, os, stat, sys
d = json.loads(sys.argv[1])
logs_dir = sys.argv[2]
assert d["ok"] is True
assert d["version"] == "0.2.0"
assert d["running_count"] == 1
assert d["crashed_count"] == 0
assert d["gpu_state"] in ("active", "sleeping", "unavailable")
assert "total_vram_mb" in d
assert len(d["services"]) == 1
s = d["services"][0]
assert s["id"] == 1
assert s["name"] == "测试服务-Alpha"
assert s["custom_name"] is True
assert s["status"] == "running"
assert s["pid"] > 0
assert s["ram_mb"] > 0
assert s["proc_count"] >= 1
assert s["log_path"].startswith(logs_dir + "/"), f"unexpected log_path: {s['log_path']}"
mode = stat.S_IMODE(os.stat(s["log_path"]).st_mode)
assert mode == 0o600, f"expected log mode 0600, got {oct(mode)}"
with open(s["log_path"], "r", encoding="utf-8") as f:
    content = f.read()
assert "BOOT:magic-xyz-99" in content, f"unexpected log content: {content!r}"
assert "PYBUF:1" in content, f"PYTHONUNBUFFERED=1 not injected: {content!r}"
PY
pass "Service env propagation, PYTHONUNBUFFERED=1, XDG_STATE_HOME 0600 log, and v0.2 JSON fields"

# 5. Synchronous failure detection (missing command & missing cwd) must NOT pollute service list
if "$PK_BIN" -n "bad-cmd" -- definitely_nonexistent_binary_xyz_999 2>/dev/null; then
  fail "starting nonexistent binary should have failed"
fi
python3 - "$SOCK" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
req = {"cmd": "start", "name": "bad-cwd", "cwd": "/definitely/missing/dir/xyz", "argv": ["echo", "hi"]}
s.sendall((json.dumps(req) + "\n").encode("utf-8"))
resp = json.loads(s.recv(4096).decode("utf-8"))
s.close()
assert resp["ok"] is False and "目录" in resp["error"], f"unexpected resp: {resp}"
PY
AFTER_BAD_COUNT="$("$PK_BIN" ls --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["services"]))')"
[[ "$AFTER_BAD_COUNT" == "1" ]] || fail "failed spawns polluted service list (count=$AFTER_BAD_COUNT)"
pass "Missing command and missing cwd fail synchronously without polluting service list"

# 6. Process-tree aggregation + stubborn descendant cleanup (parent exits early & child traps SIGTERM)
"$PK_BIN" -n "tree-svc" -- bash -c 'sleep 55 & sleep 56 & wait' >/dev/null
sleep 0.3
TREE_JSON="$("$PK_BIN" ls --json)"
TREE_PID="$(python3 - "$TREE_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
s = [x for x in d["services"] if x["name"] == "tree-svc"][0]
assert s["proc_count"] >= 3, f"expected >=3 procs in tree, got {s['proc_count']}"
print(s["pid"])
PY
)"
CHILD_PIDS="$(ps -eo pid=,pgid= | awk -v pg="$TREE_PID" '$2 == pg {print $1}')"
[[ -n "$CHILD_PIDS" ]] || fail "no processes found in process group $TREE_PID"
"$PK_BIN" stop tree-svc >/dev/null
sleep 0.2
for p in $CHILD_PIDS; do
  if kill -0 "$p" 2>/dev/null; then
    fail "process $p from stopped process group $TREE_PID is still alive"
  fi
done

# Stubborn child: ignores SIGTERM while main shell exits immediately on SIGTERM
STUBBORN_PID_FILE="$TMP_RUNTIME/stubborn.pid"
"$PK_BIN" -n "stubborn-svc" -- bash -c "python3 -c 'import os,signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open(\"$STUBBORN_PID_FILE\",\"w\").write(str(os.getpid())); time.sleep(60)' & wait" >/dev/null
for _ in $(seq 1 30); do
  [[ -s "$STUBBORN_PID_FILE" ]] && break
  sleep 0.1
done
STUBBORN_CHILD_PID="$(cat "$STUBBORN_PID_FILE")"
[[ -n "$STUBBORN_CHILD_PID" ]] || fail "stubborn child did not start"
"$PK_BIN" stop stubborn-svc >/dev/null
sleep 0.2
if kill -0 "$STUBBORN_CHILD_PID" 2>/dev/null; then
  fail "stubborn SIGTERM-ignoring descendant $STUBBORN_CHILD_PID survived pk stop"
fi
pass "Process tree aggregation (proc_count>=3) and stubborn descendant SIGKILL cleanup"

# 7. Resume stopped service & restart service + state.rev increment
REV_BEFORE="$(tr -d '[:space:]' < "$STATE_REV")"
"$PK_BIN" start tree-svc >/dev/null
sleep 0.2
RESUMED_PID="$("$PK_BIN" ls --json | python3 -c 'import json,sys; d=json.load(sys.stdin); s=[x for x in d["services"] if x["name"]=="tree-svc"][0]; assert s["status"]=="running"; assert s["pid"]>0; print(s["pid"])')"

"$PK_BIN" restart tree-svc >/dev/null
sleep 0.2
REV_AFTER="$(tr -d '[:space:]' < "$STATE_REV")"
[[ "$REV_AFTER" -gt "$REV_BEFORE" ]] || fail "expected state.rev to increment ($REV_BEFORE -> $REV_AFTER)"
RESTART_JSON="$("$PK_BIN" ls --json)"
python3 - "$RESUMED_PID" "$RESTART_JSON" <<'PY'
import json, sys
old_pid = int(sys.argv[1])
d = json.loads(sys.argv[2])
s = [x for x in d["services"] if x["name"] == "tree-svc"][0]
assert s["status"] == "running"
assert s["pid"] > 0 and s["pid"] != old_pid
with open(s["log_path"], "r", encoding="utf-8") as f:
    log = f.read()
assert "--- [pocketd] service restarted at" in log
PY
pass "pk start/restart lifecycle, timestamped log marker, and state.rev increment"

# 8. TCP listening port detection
PORT_FILE="$TMP_RUNTIME/server.port"
"$PK_BIN" -n "http-svc" -- python3 -c "import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_STREAM); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',0)); s.listen(5); open('$PORT_FILE','w').write(str(s.getsockname()[1])); time.sleep(60)" >/dev/null
for _ in $(seq 1 30); do
  [[ -s "$PORT_FILE" ]] && break
  sleep 0.1
done
LISTEN_PORT="$(cat "$PORT_FILE")"
sleep 0.35
PORT_JSON="$("$PK_BIN" ls --json)"
python3 - "$PORT_JSON" "$LISTEN_PORT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
expected_port = int(sys.argv[2])
s = [x for x in d["services"] if x["name"] == "http-svc"][0]
assert expected_port in s["ports"], f"expected port {expected_port} in {s['ports']}"
PY
pass "TCP listening port detection found :$LISTEN_PORT"

# 9. CPU % sampling over two queries (>300ms apart)
"$PK_BIN" -n "cpu-burner" -- python3 -c 'import time; end=time.time()+10; x=0
while time.time()<end: x+=1' >/dev/null
sleep 0.2
"$PK_BIN" ls --json >/dev/null
sleep 0.45
CPU_JSON="$("$PK_BIN" ls --json)"
python3 - "$CPU_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
s = [x for x in d["services"] if x["name"] == "cpu-burner"][0]
assert s["status"] == "running"
assert s["cpu_pct"] > 0.0, f"expected cpu_pct > 0, got {s['cpu_pct']}"
PY
pass "CPU % measurement > 0% for active CPU workload"

# 10. Crash detection (exit 42) + last_error summary + clean exit (exit 0)
"$PK_BIN" -n "crash-svc" -- bash -c 'echo "FATAL: database connection refused" >&2; exit 42' >/dev/null
"$PK_BIN" -n "ok-exit-svc" -- bash -c 'echo "all done"; exit 0' >/dev/null
sleep 0.4
EXIT_JSON="$("$PK_BIN" ls --json)"
python3 - "$EXIT_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["crashed_count"] == 1, f"expected crashed_count=1, got {d['crashed_count']}"
by_name = {x["name"]: x for x in d["services"]}
assert by_name["crash-svc"]["status"] == "crashed"
assert by_name["crash-svc"]["exit_code"] == 42
assert by_name["crash-svc"]["last_error"] == "FATAL: database connection refused", by_name["crash-svc"]
assert by_name["ok-exit-svc"]["status"] == "exited"
assert by_name["ok-exit-svc"]["exit_code"] == 0
PY
LS_WITH_ERR="$("$PK_BIN" ls)"
[[ "$LS_WITH_ERR" == *"FATAL: database connection refused"* ]] || fail "pk ls missing last_error summary"
pass "Crashed (exit 42) last_error capture and exited (exit 0) status transitions"

# 11. pk logs (--path, --no-follow -n, ID priority over substring, ambiguity protection)
"$PK_BIN" -n "ambig-1" -- bash -c 'echo "line1"; echo "line2"; echo "line3"; sleep 60' >/dev/null
"$PK_BIN" -n "ambig-2" -- bash -c 'echo "other"; sleep 60' >/dev/null
sleep 0.2

LOG_PATH_1="$("$PK_BIN" logs --path 1)"
[[ -f "$LOG_PATH_1" ]] || fail "pk logs --path 1 returned non-existent path: $LOG_PATH_1"
LOG_TAIL="$("$PK_BIN" logs --no-follow -n 2 ambig-1)"
[[ "$LOG_TAIL" == *"line2"* && "$LOG_TAIL" == *"line3"* && "$LOG_TAIL" != *"line1"* ]] || fail "unexpected pk logs -n 2 output: $LOG_TAIL"
if "$PK_BIN" logs --path ambig 2>/dev/null; then
  fail "ambiguous substring 'ambig' should have failed"
fi
pass "pk logs --path, --no-follow -n, resolve priority, and ambiguity error"

# 12. pk -- <subcommand-name>, multi-target stop/rm, pk clean, pk stop --all
"$PK_BIN" -- echo "hosted-via-double-dash" >/dev/null
sleep 0.2
"$PK_BIN" stop ambig-1 ambig-2 >/dev/null
"$PK_BIN" rm ambig-1 ambig-2 >/dev/null
"$PK_BIN" clean >/dev/null
CLEAN_JSON="$("$PK_BIN" ls --json)"
python3 - "$CLEAN_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
statuses = {x["name"]: x["status"] for x in d["services"]}
assert "ok-exit-svc" not in statuses, "clean should remove exited service"
assert "stubborn-svc" not in statuses, "clean should remove stopped service"
assert "crash-svc" in statuses, "clean must preserve crashed service for inspection"
PY
pass "pk -- echo, multi-target stop/rm, and pk clean (preserves crashed)"

# 13. Remove running service kills process and deletes log file
BURNER_INFO="$("$PK_BIN" ls --json | python3 -c 'import json,sys; d=json.load(sys.stdin); s=[x for x in d["services"] if x["name"]=="cpu-burner"][0]; print(s["pid"], s["log_path"])')"
BURNER_PID="${BURNER_INFO%% *}"
BURNER_LOG="${BURNER_INFO#* }"
[[ -f "$BURNER_LOG" ]] || fail "expected log file $BURNER_LOG to exist"
"$PK_BIN" rm cpu-burner >/dev/null
sleep 0.1
if kill -0 "$BURNER_PID" 2>/dev/null; then
  fail "removed service process $BURNER_PID still alive"
fi
[[ ! -f "$BURNER_LOG" ]] || fail "log file $BURNER_LOG should have been deleted on rm"
pass "pk rm kills running process and deletes log file"

# 14. Raw Unix socket protocol tests + pk stop --all
python3 - "$SOCK" <<'PY'
import json, socket, sys

def send(sock_path, raw):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(3)
    s.connect(sock_path)
    s.sendall((raw + "\n").encode("utf-8"))
    data = b""
    while not data.endswith(b"\n"):
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    s.close()
    return json.loads(data.decode("utf-8"))

sock = sys.argv[1]
r = send(sock, json.dumps({"cmd": "ping"}))
assert r["ok"] is True and r["message"] == "pong"

r = send(sock, json.dumps({"cmd": "list", "metrics": False}))
assert r["ok"] is True and r["running_count"] >= 1

r = send(sock, json.dumps({"cmd": "resolve", "target": "1"}))
assert r["ok"] is True and r["id"] == 1 and r["log_path"]

r = send(sock, "{not valid json")
assert r["ok"] is False and "invalid json" in r["error"]

r = send(sock, json.dumps({"cmd": "unknown_xyz"}))
assert r["ok"] is False and "unknown command" in r["error"]
PY
"$PK_BIN" stop --all >/dev/null
ALL_STOPPED="$("$PK_BIN" ls --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["running_count"])')"
[[ "$ALL_STOPPED" == "0" ]] || fail "expected running_count=0 after pk stop --all, got $ALL_STOPPED"
pass "Raw Unix socket protocol (ping, list metrics=false, resolve, invalid json) and pk stop --all"

# 15. Regression: early client disconnect during start (both success & failure) must not double-free or crash daemon
python3 - "$SOCK" <<'PY'
import json, socket, sys

sock_path = sys.argv[1]
for req in [
    {"cmd": "start", "name": "drop-ok", "cwd": "/tmp", "argv": ["sleep", "30"]},
    {"cmd": "start", "name": "drop-fail", "cwd": "/tmp", "argv": ["definitely_no_such_bin_drop_xyz"]},
]:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.sendall((json.dumps(req) + "\n").encode("utf-8"))
    # Immediately close socket before reading response to trigger BrokenPipe on daemon writeJsonLine
    s.close()
PY
sleep 0.3
DROP_JSON="$("$PK_BIN" ls --json)"
python3 - "$DROP_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
names = [x["name"] for x in d["services"]]
assert "drop-ok" in names, f"expected drop-ok in {names}"
assert "drop-fail" not in names, f"failed drop-fail must not be in {names}"
s = [x for x in d["services"] if x["name"] == "drop-ok"][0]
assert s["cmd"] == "sleep 30" and s["cwd"] == "/tmp"
PY
pass "Regression: early disconnect on start (success & fail) causes no double-free/UAF"

# 16. Regression: crashed service with >4KB multibyte UTF-8 log and invalid binary bytes produces valid JSON string last_error
"$PK_BIN" -n "dirty-crash" -- python3 -c 'import sys; sys.stdout.buffer.write(("中文日志测试" * 900).encode("utf-8") + b"\xff\xfe\x80BAD_BIN_\xe4\xb8\xad\xe6\x96\n"); sys.stdout.buffer.flush(); sys.exit(9)' >/dev/null
sleep 0.4
DIRTY_JSON="$("$PK_BIN" ls --json)"
python3 - "$DIRTY_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
s = [x for x in d["services"] if x["name"] == "dirty-crash"][0]
assert s["status"] == "crashed"
assert isinstance(s["last_error"], str), f"last_error must be str, got {type(s['last_error'])}: {s['last_error']!r}"
assert len(s["last_error"]) > 0
PY
pass "Regression: >4KB multibyte UTF-8 & invalid binary crash log yields valid JSON str last_error"

# 17. Regression: CLI edge cases (empty target, missing cmd after -n, unknown ls arg, logs -f / --)
if "$PK_BIN" stop "" 2>/dev/null; then
  fail "pk stop '' should fail"
fi
if "$PK_BIN" -n "missing-cmd-only" 2>/dev/null; then
  fail "pk -n 'missing-cmd-only' without command should fail"
fi
if "$PK_BIN" ls --bogus-flag 2>/dev/null; then
  fail "pk ls --bogus-flag should fail"
fi
LOG_PATH_DASH="$("$PK_BIN" logs -f --path -- 1)"
[[ -f "$LOG_PATH_DASH" ]] || fail "pk logs -f --path -- 1 failed: $LOG_PATH_DASH"
pass "Regression: pk stop '', pk -n without cmd, pk ls --bogus, and pk logs -f --"

# 18. Regression: repeated pk ls --json (bypassing 300ms debounce) does not leak daemon FDs (e.g. NVML eventfd)
"$PK_BIN" ls --json >/dev/null
sleep 0.35
FD_BEFORE="$(ls -1 "/proc/$DAEMON_PID/fd" | wc -l)"
for _ in $(seq 1 6); do
  "$PK_BIN" ls --json >/dev/null
  sleep 0.35
done
FD_AFTER="$(ls -1 "/proc/$DAEMON_PID/fd" | wc -l)"
FD_DELTA=$((FD_AFTER - FD_BEFORE))
if [[ "$FD_DELTA" -gt 2 ]]; then
  fail "daemon FD count grew from $FD_BEFORE to $FD_AFTER (+$FD_DELTA) across 6 metric samples"
fi
pass "Regression: daemon FD count stable across 6 full metric samples ($FD_BEFORE -> $FD_AFTER)"

# 19. Stop remaining services before shutdown check
"$PK_BIN" stop --all >/dev/null

# 20. Graceful daemon shutdown on SIGTERM cleans up socket and state.rev
kill -TERM "$DAEMON_PID"
for _ in $(seq 1 30); do
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if kill -0 "$DAEMON_PID" 2>/dev/null; then
  fail "daemon did not exit gracefully on SIGTERM"
fi
DAEMON_PID=""
[[ ! -e "$SOCK" ]] || fail "daemon did not remove socket on graceful shutdown"
[[ ! -e "$STATE_REV" ]] || fail "daemon did not remove state.rev on graceful shutdown"
pass "Daemon exits gracefully on SIGTERM (via signalfd) and removes socket + state.rev"

echo "==> All 20 E2E test suites passed!"
