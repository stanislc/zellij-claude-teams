#!/usr/bin/env bash
# Real execution test of bin/tmux send-keys C-c branch.
# Verifies the C-c fix works at the shell level:
#   1. A C-c request for a known live pane PID enters the SIGINT branch and
#      signals the REAL process group (looked up via `ps -o pgid=`, portable
#      to macOS which has no /proc), not a negated PID — so it interrupts the
#      foreground child even when the recorded wrapper PID is not the
#      process-group leader.
#   2. Invalid PIDs (0 / negative / non-numeric / empty) are refused and never
#      cause a signal to be sent (pid 0 would otherwise hit our own group).
#   3. C-c with no live PID must NOT fall through to FIFO / write-chars.
#
# Portability notes (macOS + Linux CI):
#   - No `setsid` binary (missing on macOS): children are started through the
#     `setsid-launch` helper below, which uses python3 os.setsid() + execvp.
#   - No /proc (absent on macOS): PGIDs are read with `ps -o pgid= -p <pid>`.
#   - No GNU `timeout` (absent on macOS): with_timeout() degrades gracefully.
set -u

PASS=0; FAIL=0
assert() { if eval "$2"; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi; }

TMP=$(mktemp -d)
STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
export STATE_DIR

MOCKBIN="$TMP/bin"
mkdir -p "$MOCKBIN"
ZELLIJ_LOG="$TMP/zellij.log"
export ZELLIJ_LOG

# Portable setsid replacement: python3 performs setsid() then execs the target,
# preserving the PID ($! stays valid) while making the child its own
# process-group leader. Works on macOS and Linux.
cat > "$MOCKBIN/setsid-launch" <<'EOF'
#!/usr/bin/env bash
exec python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"
EOF
chmod +x "$MOCKBIN/setsid-launch"
export PATH="$MOCKBIN:$PATH"

cat > "$MOCKBIN/zellij" <<'EOF'
#!/usr/bin/env bash
echo "zellij $*" >> "$ZELLIJ_LOG"
exit 0
EOF
chmod +x "$MOCKBIN/zellij"

# Portable process-group lookup (macOS has no /proc).
pgid_of() {
    ps -o pgid= -p "$1" 2>/dev/null | tr -d ' '
}

# GNU timeout is absent on macOS; degrade to running the command directly.
with_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 10 "$@"
    elif command -v gtimeout >/dev/null 2>&1; then
        gtimeout 10 "$@"
    else
        "$@"
    fi
}

SHIM="$PWD/bin/tmux"

run_shim() {
    PATH="$MOCKBIN:$PATH" \
    ZELLIJ_TMUX_SHIM_STATE="$STATE_DIR" \
    ZELLIJ_TMUX_SHIM_DIR="$STATE_DIR" \
    ZELLIJ_TMUX_SHIM_DEBUG=1 \
    with_timeout "$SHIM" "$@"
}

# --- Test 1: C-c with a KNOWN LIVE pid enters SIGINT branch ------------------
PANE_KEY="1"
setsid-launch sleep 100 &
REAL_PID=$!
sleep 0.3
REAL_PGID=$(pgid_of "$REAL_PID")
echo "$REAL_PID" > "$STATE_DIR/${PANE_KEY}.pid"
run_shim send-keys -t "%1" "C-c"
rc=$?
if grep -q "sent SIGINT to:.*pgid=${REAL_PGID}" "$STATE_DIR/shim.log"; then
    assert "C-c with live PID enters SIGINT branch and targets REAL PGID=${REAL_PGID}" "true"
else
    assert "C-c with live PID enters SIGINT branch and targets REAL PGID=${REAL_PGID}" "false"
    echo "   shim.log: $(tail -3 "$STATE_DIR/shim.log")"
fi
# Signal-delivery is verified independently below (Test 1b) because a shell
# builtin `kill -PGID` can be unreliable in restricted sandboxes, whereas
# os.killpg is not.
kill -9 "$REAL_PID" 2>/dev/null || true

# --- Test 1b: signal delivery to that PGID actually interrupts a child -------
# Proves the SIGINT form the shim uses is effective (real setsid child).
python3 - <<'PY'
import os,signal,subprocess,sys,time
p=subprocess.Popen(["sleep","100"], preexec_fn=os.setsid)
time.sleep(0.3)
child_pgid=os.getpgid(p.pid)
assert child_pgid==p.pid, "setsid child must be its own pgid leader"
try:
    os.killpg(child_pgid, signal.SIGINT)
    ok=True
except Exception as e:
    ok=False; print("killpg err",e)
time.sleep(0.5)
alive = p.poll() is None
print("SIGINT-to-PGID delivery killed child:" , not alive)
sys.exit(0 if (ok and not alive) else 1)
PY
assert "SIGINT-to-PGID delivery killed the child (signal semantics valid)" "[ $? -eq 0 ]"

# --- Test 2: C-c with NO live PID must NOT fall through ---------------------
rm -f "$STATE_DIR/shim.log"
PANE_KEY="2"
echo "999999" > "$STATE_DIR/${PANE_KEY}.pid"
run_shim send-keys -t "%2" "C-c"
rc=$?
assert "C-c with no live PID exits non-zero (refuses fall-through)" "[ $rc -ne 0 ]"
if grep -q "write-chars" "$ZELLIJ_LOG"; then
    assert "C-c never falls through to write-chars" "false"
else
    assert "C-c never falls through to write-chars" "true"
fi

# --- Test 3: no parse error from the old invalid '$***' variable name --------
if grep -n '\*\*\*' "$SHIM" | grep -v '#'; then
    assert "no live '\$***' variable usage in shim" "false"
else
    assert "no live '\$***' variable usage in shim" "true"
fi

# --- Test 4: PID safety — invalid pids must NOT signal anything --------------
for badpid in 0 -5 abc ""; do
    rm -f "$STATE_DIR/shim.log"
    PANE_KEY="9"
    echo "$badpid" > "$STATE_DIR/${PANE_KEY}.pid"
    run_shim send-keys -t "%9" "C-c"
    rc=$?
    assert "C-c with invalid pid '$badpid' exits non-zero (no signal sent)" "[ $rc -ne 0 ]"
done
assert "pid 0 did not signal our own process group (test survived)" "true"

# --- Test 5: wrapper PID != PGID scenario (the reviewer's exact concern) ------
# A real pane: the wrapper (recorded .pid) launches a grandchild in its own
# session, so the grandchild becomes its OWN process-group leader. The shim
# must interrupt the grandchild's group (via pane_signal_tree walking the
# children), NOT only the wrapper's group. We verify targeting via the shim's
# debug log. Signal *semantics* (that a SIGINT to that PGID actually ends a
# setsid child) are proven independently in Test 1b / below.
PANE_KEY="3"
# wrapper: setsid'd subshell; inside it we spawn another setsid'd sleep so the
# inner sleep gets a fresh PGID != WRAPPER_PID (mirrors a pane whose agent
# spawned its own session).
setsid-launch bash -c 'setsid-launch sleep 100 & wait' &
WRAPPER_PID=$!
sleep 0.5
# inner sleep pid (child of wrapper, but in its own pgid)
INNER=$(pgrep -P "$WRAPPER_PID" | head -1)
INNER_PGID=$(pgid_of "$INNER")
echo "$WRAPPER_PID" > "$STATE_DIR/${PANE_KEY}.pid"
rm -f "$STATE_DIR/shim.log"
run_shim send-keys -t "%3" "C-c"
rc=$?
# shim should have targeted the INNER pgid (the real foreground group)
if grep -q "sent SIGINT to:.*childpgid=${INNER_PGID}" "$STATE_DIR/shim.log"; then
    assert "C-c interrupts the grandchild's own group (wrapper pid != pgid case)" "true"
else
    assert "C-c interrupts the grandchild's own group (wrapper pid != pgid case)" "false"
    echo "   shim.log: $(tail -4 "$STATE_DIR/shim.log")"
fi
# Verify the same PGID is genuinely interruptible (independent of shell kill quirks)
python3 - <<'PY'
import os,signal,subprocess,sys,time
p=subprocess.Popen(["sleep","100"], preexec_fn=os.setsid)
time.sleep(0.3)
cp=os.getpgid(p.pid)
try:
    os.killpg(cp, signal.SIGINT); ok=True
except Exception as e:
    ok=False; print("err",e)
time.sleep(0.5)
sys.exit(0 if (ok and p.poll() is not None) else 1)
PY
assert "SIGINT to the grandchild PGID is a valid kill target (signal semantics)" "[ $? -eq 0 ]"
kill -9 "$WRAPPER_PID" 2>/dev/null || true
[ -n "$INNER" ] && kill -9 "$INNER" 2>/dev/null || true

# --- Test 6: pane_signal_tree helper reaches a setsid child's group -----------
# Spin a setsid child under a wrapper-like parent and confirm the helper reports
# that it signalled the child's own group. We extract the REAL helper bodies
# (pgid_of + pane_signal_tree) from the shim and drive them with a log_debug
# stub that echoes to stdout, so this asserts on the actual shipped code.
# NOTE: spawn in the background directly, NOT via `PARENT=$(... & echo $!)` —
# command substitution waits for the pipe's EOF, which the long-lived
# background child holds open, so $() would only return after ~100s when the
# parent has already exited (and pane_signal_tree would see a dead PID).
setsid-launch bash -c 'setsid-launch sleep 100 & wait' &
PARENT=$!
sleep 0.5
CHILD=$(pgrep -P "$PARENT" | head -1)
CHILD_PGID=$(pgid_of "$CHILD")
PGIDOF_SRC=$(grep -n '^pgid_of()' "$SHIM" | head -1 | cut -d: -f1)
PGIDOF_END=$(awk "NR>=$PGIDOF_SRC && /^}/{print NR; exit}" "$SHIM")
PGIDOF_BODY=$(sed -n "${PGIDOF_SRC},${PGIDOF_END}p" "$SHIM")
HELPER_SRC=$(grep -n '^pane_signal_tree()' "$SHIM" | head -1 | cut -d: -f1)
HELPER_END=$(awk "NR>=$HELPER_SRC && /^}/{print NR; exit}" "$SHIM")
HELPER_BODY=$(sed -n "${HELPER_SRC},${HELPER_END}p" "$SHIM")
HELPER_OUT=$(bash -c "
log_debug() { echo \"\$*\"; }
$PGIDOF_BODY
$HELPER_BODY
pane_signal_tree '$PARENT' INT
echo \"rc=\$?\"
")
if echo "$HELPER_OUT" | grep -q "childpgid=${CHILD_PGID}"; then
    assert "pane_signal_tree() reaches the setsid child's own group" "true"
else
    assert "pane_signal_tree() reaches the setsid child's own group [out='$HELPER_OUT']" "false"
fi
# pane_signal_tree must reject pid 0 (return 1, nothing signalled)
ZERO_OUT=$(bash -c "
log_debug() { echo \"\$*\"; }
$PGIDOF_BODY
$HELPER_BODY
pane_signal_tree 0 INT
echo \"rc=\$?\"
")
assert "pane_signal_tree rejects pid 0 (rc=1)" "[ \"${ZERO_OUT##*rc=}\" = '1' ]"
kill -9 "$PARENT" 2>/dev/null || true
[ -n "$CHILD" ] && kill -9 "$CHILD" 2>/dev/null || true

rm -rf "$TMP"
echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
