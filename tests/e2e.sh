#!/usr/bin/env bash
# End-to-end tests: every sandbox.sh subcommand is started through its real
# seatbelt profile and exercised over the wire, plus negative probes
# asserting the sandbox denies what it must deny.
#
# Needs an Apple-silicon Mac (seatbelt + Metal) and nix; run it as
# `nix develop .#e2e --command tests/e2e.sh` (that shell carries the
# suite's own tools — the model toolchain resolves from the flake below).
# Small test models are downloaded from Hugging Face on first run and cached
# in the regular models directory; override with:
#   TEST_GGUF_MODEL (default bartowski/SmolLM2-135M-Instruct-GGUF:Q4_K_M)
#   TEST_MLX_MODEL  (default mlx-community/SmolLM-135M-Instruct-4bit)
#
# Generation asserts on transport (HTTP 200, a completion comes back), not
# on model output: the 135M test models are too small to follow
# instructions reliably, and the sandboxes are what is under test.
set -uo pipefail

((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) ||
  { printf 'error: bash >= 4.4 required (found %s)\n' "$BASH_VERSION" >&2; exit 1; }

ROOT="$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)"
SANDBOX="$ROOT/sandbox.sh"
"$BASH" "$ROOT/tests/state.sh" || exit 1
"$BASH" "$ROOT/tests/unit.sh" || exit 1
PORT=8080
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/sandboxed-ai"

TEST_GGUF_MODEL="${TEST_GGUF_MODEL:-bartowski/SmolLM2-135M-Instruct-GGUF:Q4_K_M}"
TEST_MLX_MODEL="${TEST_MLX_MODEL:-mlx-community/SmolLM-135M-Instruct-4bit}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sandboxed-ai-e2e.XXXXXX")" || exit 1
# Socket paths must be under the real home: seatbelt matches
# resolved paths and /tmp is a symlink into /private/tmp, which the
# profiles' verbatim path params would not match.
SCRATCH="$(mktemp -d "$HOME/.sandboxed-ai-e2e.XXXXXX")" || exit 1

PASS=0 FAIL=0 SKIP=0
ok() { printf 'ok   - %s\n' "$1"; PASS=$((PASS + 1)); }
fail() {
  printf 'FAIL - %s\n' "$1"
  [[ -n "${2:-}" && -f "${2:-}" ]] && sed 's/^/       /' < <(tail -5 "$2")
  FAIL=$((FAIL + 1))
}
skip() { printf 'skip - %s (%s)\n' "$1" "$2"; SKIP=$((SKIP + 1)); }

# ── Server lifecycle ──────────────────────────────────────
# sandbox.sh ends in exec, so $! is the server process itself. Only the
# tracked PID is ever killed — never pkill by name, the machine may run
# real servers.
SERVER_PID=""
start_server() { # $1 log-name, rest: sandbox.sh args
  # Stop the tracked server first. A second server on the same port dies
  # at bind, while wait_http keeps getting 200s from the orphaned first.
  stop_server
  local log="$WORK/$1.log"
  shift
  "$SANDBOX" "$@" >"$log" 2>&1 &
  SERVER_PID=$!
}
stop_server() {
  [[ -n "$SERVER_PID" ]] || return 0
  kill -9 "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
}
cleanup() {
  stop_server
  rm -rf "$WORK" "$SCRATCH"
}
trap cleanup EXIT

# Poll $1 (a curl argv fragment, e.g. a URL or --unix-socket pair) until it
# answers HTTP 200 or the server dies. $2 is the timeout in seconds.
wait_http() {
  local timeout="${2:-120}" i code
  for ((i = 0; i < timeout; i += 2)); do
    kill -0 "$SERVER_PID" 2>/dev/null || return 1
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 $1 2>/dev/null)" &&
      [[ "$code" == 200 ]] && return 0
    sleep 2
  done
  return 1
}

# POST a minimal chat completion via curl args $1, assert HTTP 200 and a
# choices payload. Writes the response to $2 for the failure report.
chat_ok() {
  local out="$2"
  curl -s --max-time 120 $1 \
    -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"Say OK"}],"max_tokens":8}' \
    >"$out" 2>&1 || return 1
  grep -q '"choices"' "$out"
}

# ── Toolchain ─────────────────────────────────────────────
# Resolved from the flake, not from PATH: an ambient devshell can be stale
# (a cached one shipped an mlx-lm without the unix-socket patch, which
# silently turned that test into a skip), and the point of the suite is to
# test what this repo builds. sandbox.sh takes each as an env override.
# An explicit override still wins, and without nix we fall back to PATH.
flake_bin() { # $1 flake attr, $2 binary name, $3 override var name
  local attr="$1" name="$2" var="$3" out
  if [[ -n "${!var:-}" ]]; then
    printf '%s' "${!var}"
    return
  fi
  if command -v nix >/dev/null &&
    out="$(nix build --no-link --print-out-paths "$ROOT#$attr" 2>/dev/null)" &&
    [[ -x "$out/bin/$name" ]]; then
    printf '%s' "$out/bin/$name"
    return
  fi
  command -v "$name" 2>/dev/null || true
}

echo "# resolving the toolchain from the flake (this builds on first run)…"
LLAMA_SERVER="$(flake_bin llama-cpp llama-server LLAMA_SERVER)"
LLAMA_BENCH="$(flake_bin llama-cpp llama-bench LLAMA_BENCH)"
MLX_SERVER="$(flake_bin mlx-lm mlx_lm.server MLX_SERVER)"
MLX_VLM_SERVER="$(flake_bin mlx-vlm mlx_vlm.server MLX_VLM_SERVER)"
SPLASH="$(flake_bin splash splash SPLASH)"
export LLAMA_SERVER LLAMA_BENCH MLX_SERVER MLX_VLM_SERVER SPLASH

# ── Direct-profile probes ─────────────────────────────────
# The per-user darwin dirs and profile params, mirroring sandbox.sh.
DARWIN_TMP="$(realpath "$(getconf DARWIN_USER_TEMP_DIR)")"
DARWIN_CACHE="$(realpath "$(getconf DARWIN_USER_CACHE_DIR)")"
PKG_STORE="${TEST_PKG_STORE:-/nix}"
# Resolved: the profiles grant exec on literal paths and seatbelt matches
# the real one (python3 is a symlink to python3.13 in nixpkgs). Empty when
# the interpreter is not in the package store the profiles grant.
PY="$(realpath "$(command -v python3)" 2>/dev/null || true)"
[[ "$PY" == "$PKG_STORE"/* ]] || PY=""
# macOS framework builds (Homebrew Python) exec Python.app from bin/python3.*.
PY_APP=/dev/null
if [[ "$PY" == */Frameworks/Python.framework/Versions/*/bin/* ]]; then
  _py_fw="${PY%/bin/*}/Resources/Python.app/Contents/MacOS/Python"
  [[ -x "$_py_fw" ]] && PY_APP="$(realpath "$_py_fw" 2>/dev/null || printf '%s' "$_py_fw")"
fi

# Run Python with the same grants as the MLX server.
mlx_probe() (
  mkdir -p "$STATE_DIR/cache/mlx-server" "$STATE_DIR/tmp/mlx-server"
  cd "$STATE_DIR/cache/mlx-server" || exit 1
  sandbox-exec \
    -D COMMON_SB="$ROOT/profiles/common.sb" \
    -D SERVER_SB="$ROOT/profiles/server.sb" \
    -D NET_SB="$ROOT/profiles/net-tcp.sb" \
    -D NET_TARGET="*:$PORT" \
    -D PKG_STORE="$PKG_STORE" \
    -D HOME_DIR="$HOME" \
    -D HOME_PARENT="$(dirname "$HOME")" \
    -D STDOUT_PATH=/dev/null \
    -D STDERR_PATH=/dev/null \
    -D DARWIN_USER_TEMP_DIR="$DARWIN_TMP" \
    -D DARWIN_METAL_CACHE="$DARWIN_CACHE/com.apple.metal" \
    -D DARWIN_METALFE_CACHE="$DARWIN_CACHE/com.apple.metalfe" \
    -D CA_FILE=/dev/null \
    -D MLX_SERVER="$PY" \
    -D MLX_INTERP="$PY_APP" \
    -D MLX_WRAPPED=/dev/null \
    -D MLX_WRAPPED_INTERP=/dev/null \
    -D MODEL_DIR="$STATE_DIR/models" \
    -D CACHE_DIR="${PROBE_CACHE:-$STATE_DIR/cache/mlx-server}" \
    -D TMPDIR="$STATE_DIR/tmp/mlx-server" \
    -D TOOL_SB="$ROOT/profiles/mlx-server.sb" \
    -D LOG_DIR="$(realpath "$STATE_DIR")/logs" \
    -f "$ROOT/profiles/run.sb" "$PY" -I "$@"
)

# ── Preflight ─────────────────────────────────────────────
[[ -x "$SANDBOX" ]] || { echo "error: $SANDBOX not executable" >&2; exit 1; }
if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$PORT/health" 2>/dev/null; then
  echo "error: port $PORT is already in use — stop that server first" >&2
  exit 1
fi

echo "# models: $TEST_GGUF_MODEL / $TEST_MLX_MODEL"
echo "# work:   $WORK"

# ── llama-bench: logged + redirected output stays valid JSON ───────
if [[ -n "$PY" && -n "$LLAMA_BENCH" ]]; then
  if "$SANDBOX" --log llama-bench --model "$TEST_GGUF_MODEL" \
    -ngl 99 -fa on -p 0 -n 8 -d 32 -r 1 -o json \
    >"$WORK/bench.json" 2>"$WORK/bench.log" &&
    "$PY" - "$WORK/bench.json" "$WORK/bench.log" <<'PYEOF'
import json, pathlib, sys, time
with open(sys.argv[1]) as f:
    rows = json.load(f)
assert len(rows) == 1
row = rows[0]
assert (row['n_prompt'], row['n_gen'], row['n_depth']) == (0, 8, 32)
assert len(row['samples_ns']) == 1 and row['samples_ns'][0] > 0
# The tees can finish draining just after the benchmark exits.
for _ in range(100):
    stderr = pathlib.Path(sys.argv[2]).read_bytes()
    run = pathlib.Path(next(line.split(None, 1)[1].decode() for line in stderr.splitlines()
                            if line.startswith(b'  Logs ')))
    if ((run / 'stdout.log').exists() and (run / 'stderr.log').exists()
            and (run / 'stdout.log').read_bytes() == pathlib.Path(sys.argv[1]).read_bytes()
            and (run / 'stderr.log').read_bytes() == stderr.partition(b'\n')[2]):
        break
    time.sleep(0.02)
else:
    raise AssertionError('saved output differs from forwarded output')
assert run.stat().st_mode & 0o777 == 0o700
assert all(path.stat().st_mode & 0o777 == 0o600 for path in run.iterdir())
PYEOF
  then
    ok "logged llama-bench returns valid JSON and saves matching private output"
  else
    fail "logged llama-bench returns valid JSON and saves matching private output" "$WORK/bench.log"
  fi
  mkdir -p "$WORK/relocated-state"
  ln -s "$(realpath "$STATE_DIR")" "$WORK/relocated-state/sandboxed-ai"
  if XDG_STATE_HOME="$WORK/relocated-state" "$SANDBOX" llama-bench \
    --model "$TEST_GGUF_MODEL" --help >"$WORK/state-link.log" 2>&1; then
    ok "unlogged launcher accepts symlinked state"
  else
    fail "unlogged launcher accepts symlinked state" "$WORK/state-link.log"
  fi
else
  skip "llama-bench JSON" "python or llama-bench unavailable"
fi

# The final log deny must override a cache grant on the parent directory.
if [[ -n "$PY" && -f "$WORK/bench.log" ]]; then
  logged_run="$(sed -n 's/^  Logs  *//p' "$WORK/bench.log" | head -1)"
  saved_log="$logged_run/stdout.log"
  if [[ -n "$logged_run" && -f "$saved_log" ]]; then
    if PROBE_CACHE="$STATE_DIR" mlx_probe - "$saved_log" <<'PYEOF'
import os, sys
for flags in (os.O_RDONLY, os.O_WRONLY, os.O_WRONLY | os.O_APPEND):
    try:
        os.close(os.open(sys.argv[1], flags))
    except PermissionError:
        continue
    sys.exit(1)
PYEOF
    then
      ok "probe: saved logs remain protected even with an ancestor grant"
    else
      fail "probe: saved logs remain protected even with an ancestor grant"
    fi
  fi
fi

# ── llama-server: TCP ─────────────────────────────────────
# Credential-shaped variables the caller's shell might hold: the sandboxed
# process must not inherit them (probed below via ps once it is up).
CANARY="sandboxed-ai-canary-$$"
export AWS_SECRET_ACCESS_KEY="$CANARY" GITHUB_TOKEN="$CANARY" HF_TOKEN="$CANARY"

start_server llama-tcp llama-server --model "$TEST_GGUF_MODEL"
if wait_http "http://127.0.0.1:$PORT/health" 180; then
  ok "llama-server (tcp) becomes healthy"
  if chat_ok "http://127.0.0.1:$PORT/v1/chat/completions" "$WORK/llama-tcp-chat.json"; then
    ok "llama-server (tcp) serves a completion"
  else
    fail "llama-server (tcp) serves a completion" "$WORK/llama-tcp-chat.json"
  fi
else
  fail "llama-server (tcp) becomes healthy" "$WORK/llama-tcp.log"
fi

# ── Working directory ─────────────────────────────────────
# getcwd() is subject to the sandbox, so the process must sit in a
# directory its profile grants — anywhere else and Python dies at import.
# It is also what tmux shows as the pane's path, so it should be the tool's
# own state, never somewhere surprising.
if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
  srv_cwd="$(lsof -a -d cwd -p "$SERVER_PID" -Fn 2>/dev/null | grep '^n' | cut -c2- | head -1)"
  if [[ "$srv_cwd" == "$STATE_DIR"/* ]]; then
    ok "the server runs in a directory its profile grants"
  else
    fail "the server runs in a directory its profile grants (got ${srv_cwd:-unknown})"
  fi
else
  skip "the server runs in a directory its profile grants" "server not running"
fi

# ── Environment allowlist ─────────────────────────────────
# sandbox.sh re-execs through `env -i` with a fixed allowlist, so the
# caller's credentials never reach the process the sandbox assumes may go
# rogue. `ps -Eww` prints another process's environment (same user).
if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
  ps -Eww -p "$SERVER_PID" >"$WORK/server-env.txt" 2>&1
  if grep -q 'TMPDIR=' "$WORK/server-env.txt"; then
    if grep -q "$CANARY" "$WORK/server-env.txt"; then
      fail "env: caller credentials do not reach the sandbox" "$WORK/server-env.txt"
    else
      ok "env: caller credentials do not reach the sandbox"
    fi
  else
    # No TMPDIR means ps showed no environment at all — the absence of the
    # canary would prove nothing.
    skip "env: caller credentials do not reach the sandbox" "ps -E shows no environment"
  fi
else
  skip "env: caller credentials do not reach the sandbox" "server not running"
fi

# ── Vision: a real image through both engines ─────────────
# Loading a projector proves nothing about decoding an image, so send one.
# The 256M models are weak, but "is there an answer, and did the server
# actually decode an image" is what the sandbox is on the hook for.
make_image() { # $1 output path
  "$PY" - "$1" <<'PYEOF'
import zlib, struct, base64, sys
W = H = 64
rows = b""
for y in range(H):
    rows += b"\x00" + b"".join(
        b"\xd0\x20\x20" if 16 <= x < 48 and 16 <= y < 48 else b"\xff\xff\xff"
        for x in range(W))
def chunk(t, d):
    c = t + d
    return struct.pack(">I", len(d)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))
open(sys.argv[1], "w").write(base64.b64encode(png).decode())
PYEOF
}

image_chat() { # $1 b64 file, $2 out file, $3 optional model id
  "$PY" - "$1" "$2" "${3:-}" <<'PYEOF'
import json, sys, urllib.request
b64, out, model = open(sys.argv[1]).read(), sys.argv[2], sys.argv[3]
body = {"messages": [{"role": "user", "content": [
    {"type": "text", "text": "What color is the square?"},
    {"type": "image_url", "image_url": {"url": "data:image/png;base64," + b64}}]}],
    "max_tokens": 20}
if model:
    body["model"] = model
req = urllib.request.Request("http://127.0.0.1:8080/v1/chat/completions",
      data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
try:
    r = json.load(urllib.request.urlopen(req, timeout=300))
    text = r["choices"][0]["message"]["content"]
    open(out, "w").write(text)
    sys.exit(0 if text.strip() else 1)
except Exception as e:
    open(out, "w").write("%s: %s" % (type(e).__name__, e))
    sys.exit(1)
PYEOF
}

if [[ -n "$PY" ]] && [[ -n "${TEST_VISION_MODEL:-}" || 1 ]]; then
  VISION_MODEL="${TEST_VISION_MODEL:-ggml-org/SmolVLM-256M-Instruct-GGUF:Q8_0}"
  make_image "$WORK/img.b64"
  stop_server
  # -lv 6 so the log records "image decoded": a text-only answer would
  # otherwise pass this test without the image ever being looked at.
  start_server llama-vision llama-server --model "$VISION_MODEL" --mmproj "$VISION_MODEL" -lv 6
  if wait_http "http://127.0.0.1:$PORT/health" 240; then
    if image_chat "$WORK/img.b64" "$WORK/vision-answer.txt" &&
      grep -q 'image decoded' "$WORK/llama-vision.log"; then
      ok "llama-server answers about an image ($(tr -d '\n' <"$WORK/vision-answer.txt" | cut -c1-40))"
    else
      fail "llama-server answers about an image" "$WORK/vision-answer.txt"
    fi
  else
    fail "llama-server answers about an image" "$WORK/llama-vision.log"
  fi
  stop_server
fi

# mlx-vlm, which is a different decoder path (Pillow rather than mtmd) and
# needs the patched build the flake produces.
MLX_VLM="$MLX_VLM_SERVER"
if [[ -n "$PY" && -n "$MLX_VLM" ]]; then
  MLX_VISION_MODEL="${TEST_MLX_VISION_MODEL:-mlx-community/SmolVLM-256M-Instruct-4bit}"
  start_server mlx-vision mlx-server --model "$MLX_VISION_MODEL"
  if wait_http "http://127.0.0.1:$PORT/v1/models" 300; then
    if image_chat "$WORK/img.b64" "$WORK/mlx-vision-answer.txt" "$MLX_VISION_MODEL"; then
      ok "mlx_vlm.server answers about an image ($(tr -d '\n' <"$WORK/mlx-vision-answer.txt" | cut -c1-40))"
    else
      fail "mlx_vlm.server answers about an image" "$WORK/mlx-vision-answer.txt"
    fi
  else
    fail "mlx_vlm.server answers about an image" "$WORK/mlx-vision.log"
  fi
  stop_server
else
  skip "mlx_vlm.server answers about an image" "mlx_vlm.server not available"
fi

# ── Cold Metal cache (shader compilation) ─────────────────
# With a warm cache llama.cpp loads a precompiled Metal library and never
# reaches MTLCompilerService, so a missing XPC grant stays invisible until
# someone's first run on a fresh machine — which is what CI is. Opt in
# locally with SANDBOXED_AI_TEST_COLD_METAL=1: it clears the *user's*
# Metal cache, which other apps then recompile.
if [[ "${SANDBOXED_AI_TEST_COLD_METAL:-}" == 1 ]]; then
  stop_server
  rm -rf "$DARWIN_CACHE/com.apple.metal" "$DARWIN_CACHE/com.apple.metalfe" \
    "$STATE_DIR/cache/llama-server"
  start_server llama-cold llama-server --model "$TEST_GGUF_MODEL" -lv 6
  if wait_http "http://127.0.0.1:$PORT/health" 180 &&
    grep -q 'assigned to device MTL0' "$WORK/llama-cold.log"; then
    ok "llama-server compiles shaders from a cold Metal cache (on the GPU)"
  else
    fail "llama-server compiles shaders from a cold Metal cache (on the GPU)" "$WORK/llama-cold.log"
  fi
  stop_server
else
  skip "llama-server compiles shaders from a cold Metal cache" "set SANDBOXED_AI_TEST_COLD_METAL=1 (clears the user's Metal cache)"
fi

# ── llama-server: UNIX socket ─────────────────────────────
SOCK="$STATE_DIR/sockets/llama-server.sock"
start_server llama-sock llama-server --model "$TEST_GGUF_MODEL" --socket
if wait_http "--unix-socket $SOCK http://localhost/health" 180; then
  ok "llama-server (unix socket) becomes healthy"
  if chat_ok "--unix-socket $SOCK http://localhost/v1/chat/completions" "$WORK/llama-sock-chat.json"; then
    ok "llama-server (unix socket) serves a completion"
  else
    fail "llama-server (unix socket) serves a completion" "$WORK/llama-sock-chat.json"
  fi
  # The servers authenticate nobody, and on macOS connecting to a UNIX
  # socket needs write permission on it, so any group/other bit is an open
  # door. sandbox.sh sets umask 077 for socket mode; mlx-vlm additionally
  # binds its own socket because uvicorn would chmod a uds= path to 0666.
  # ls -l is the portable spelling: BSD and GNU stat disagree on -f/-c.
  sock_mode="$(ls -ld "$SOCK" | awk '{print $1}')"
  if [[ "$sock_mode" == ?rwx------ || "$sock_mode" == ?rw------- ]]; then
    ok "llama-server (unix socket) is owner-only ($sock_mode)"
  else
    fail "llama-server (unix socket) is owner-only (got $sock_mode)"
  fi
  if [[ "$(ls -ld "$STATE_DIR/sockets" | awk '{print $1}')" == drwx------ && -O "$SOCK" ]]; then
    ok "default socket directory is private and socket is owned by us"
  else
    fail "default socket directory is private and socket is owned by us"
  fi
  if "$SANDBOX" llama-server --socket --model "$TEST_GGUF_MODEL" --help >"$WORK/socket-in-use.log" 2>&1 ||
    ! grep -q 'already served' "$WORK/socket-in-use.log"; then
    fail "a second launch refuses to remove the live default socket" "$WORK/socket-in-use.log"
  else
    ok "a second launch refuses to remove the live default socket"
  fi
else
  fail "llama-server (unix socket) becomes healthy" "$WORK/llama-sock.log"
fi
stop_server

# ── llama-server: cached resolution is offline ────────────
# Launching a model that is already downloaded should not touch the
# network at all. The fake curl on PATH fails every call and logs it, so a
# resolver that still phones home shows up as entries in the log. The
# "offline:" check matters too: that is the old network-error fallback,
# which would also pass the health check — but it means the network was
# tried and failed, not skipped.
NETBLOCK="$WORK/netblock"
mkdir -p "$NETBLOCK"
printf '#!/bin/sh\necho "$*" >> "%s/curl-calls"\nexit 6\n' "$NETBLOCK" >"$NETBLOCK/curl"
chmod +x "$NETBLOCK/curl"
PATH="$NETBLOCK:$PATH" start_server llama-cached llama-server --model "$TEST_GGUF_MODEL"
if wait_http "http://127.0.0.1:$PORT/health" 180; then
  ok "llama-server (cached) becomes healthy with network blocked"
else
  fail "llama-server (cached) becomes healthy with network blocked" "$WORK/llama-cached.log"
fi
if [[ ! -s "$NETBLOCK/curl-calls" ]] && grep -q 'cached:' "$WORK/llama-cached.log" &&
  ! grep -q 'offline:' "$WORK/llama-cached.log"; then
  ok "llama-server (cached) resolves without HF round-trips"
else
  fail "llama-server (cached) resolves without HF round-trips" "$WORK/llama-cached.log"
fi
stop_server

# ── llama-server: UNIX socket under a symlinked path ──────
# On macOS /tmp is a symlink to /private/tmp, and seatbelt only matches
# resolved paths. Sockets under /tmp used to fail to bind because the
# profile got the verbatim path; select_net resolves it now.
TMP_SOCK="/tmp/sandboxed-ai-e2e-$$.sock"
start_server llama-sock-tmp llama-server --model "$TEST_GGUF_MODEL" --host "$TMP_SOCK"
if wait_http "--unix-socket $TMP_SOCK http://localhost/health" 180; then
  ok "llama-server (unix socket under /tmp symlink) becomes healthy"
else
  fail "llama-server (unix socket under /tmp symlink) becomes healthy" "$WORK/llama-sock-tmp.log"
fi
stop_server
rm -f "$TMP_SOCK"

# ── mlx-server: TCP ───────────────────────────────────────
if [[ -n "$MLX_SERVER" ]]; then
  start_server mlx-tcp mlx-server --model "$TEST_MLX_MODEL"
  if wait_http "http://127.0.0.1:$PORT/v1/models" 180; then
    ok "mlx-server (tcp) becomes healthy"
    # /v1/models drives client auto-discovery, and the sandbox grants
    # MODEL_DIR for the served model only. Anything else listed here — an
    # entry left in the HF cache by an earlier run, say — is a model the
    # server will be denied when a client asks for it.
    # grep, not python: PY is empty outside the e2e devshell, and an empty
    # interpreter would report "none" for a server that lists correctly.
    listed="$(curl -s --max-time 5 "http://127.0.0.1:$PORT/v1/models" |
      grep -o '"id": *"[^"]*"' | sed 's/.*: *"//; s/"$//' | paste -sd " " -)"
    if [[ "$listed" == "$TEST_MLX_MODEL" ]]; then
      ok "mlx-server advertises only the model it is serving"
    else
      fail "mlx-server advertises only the model it is serving (listed: ${listed:-none})"
    fi
    if chat_ok "http://127.0.0.1:$PORT/v1/chat/completions" "$WORK/mlx-tcp-chat.json"; then
      ok "mlx-server (tcp) serves a completion"
    else
      fail "mlx-server (tcp) serves a completion" "$WORK/mlx-tcp-chat.json"
    fi
  else
    fail "mlx-server (tcp) becomes healthy" "$WORK/mlx-tcp.log"
  fi
  stop_server
else
  skip "mlx-server (tcp)" "mlx_lm.server not on PATH"
fi

# ── mlx-server: UNIX socket (needs the patched mlx-lm) ────
# The unix-socket support is a patch this flake applies; if the resolved
# build lacks it, say so loudly rather than skipping quietly.
mlx_patched() {
  local bin site
  [[ -n "$MLX_SERVER" ]] || return 1
  bin="$(realpath "$MLX_SERVER" 2>/dev/null || printf '%s' "$MLX_SERVER")"
  site="$(cd -P -- "$(dirname -- "$bin")/.." && pwd)"
  grep -rq 'endswith(".sock")' "$site"/lib/python*/site-packages/mlx_lm/server.py 2>/dev/null
}
if [[ -n "$MLX_SERVER" ]] && mlx_patched; then
  SOCK="$STATE_DIR/sockets/mlx-server.sock"
  start_server mlx-sock mlx-server --model "$TEST_MLX_MODEL" --socket
  if wait_http "--unix-socket $SOCK http://localhost/v1/models" 180; then
    ok "mlx-server (unix socket) becomes healthy"
    if chat_ok "--unix-socket $SOCK http://localhost/v1/chat/completions" "$WORK/mlx-sock-chat.json"; then
      ok "mlx-server (unix socket) serves a completion"
    else
      fail "mlx-server (unix socket) serves a completion" "$WORK/mlx-sock-chat.json"
    fi
    # ls -l is the portable spelling: BSD and GNU stat disagree on -f/-c.
  sock_mode="$(ls -ld "$SOCK" | awk '{print $1}')"
    if [[ "$sock_mode" == ?rwx------ || "$sock_mode" == ?rw------- ]]; then
      ok "mlx-server (unix socket) is owner-only ($sock_mode)"
    else
      fail "mlx-server (unix socket) is owner-only (got $sock_mode)"
    fi
  else
    fail "mlx-server (unix socket) becomes healthy" "$WORK/mlx-sock.log"
  fi
  stop_server
elif [[ -n "$MLX_SERVER" && "$PKG_STORE" != /nix ]]; then
  if "$SANDBOX" mlx-server --socket --model "$TEST_MLX_MODEL" >"$WORK/mlx-sock-unsupported.log" 2>&1; then
    fail "mlx-server (unix socket) refuses unpatched mlx-lm cleanly" "$WORK/mlx-sock-unsupported.log"
  elif grep -q 'require the Nix build of mlx-lm' "$WORK/mlx-sock-unsupported.log"; then
    ok "mlx-server (unix socket) reports clearly when mlx-lm lacks socket support"
  else
    fail "mlx-server (unix socket) reports clearly when mlx-lm lacks socket support" "$WORK/mlx-sock-unsupported.log"
  fi
else
  fail "mlx-server (unix socket): the resolved mlx-lm lacks the flake's unix-socket patch ($MLX_SERVER)"
fi

# ── `set -e` does not swallow the run ─────────────────────
# A helper whose last statement is a short-circuiting test returns 1, and a
# bare call under `set -euo pipefail` then kills the script with no
# message. Two shapes are at risk:
#   sandbox_env — the last allowlisted variable unset (NIX_SSL_CERT_FILE is
#     unset on a Homebrew install), which would abort after the banner
#   split_lines — an empty listing, which would swallow "cannot resolve
#     quant"
if [[ -n "$MLX_SERVER" ]]; then
  if env -u NIX_SSL_CERT_FILE "$SANDBOX" mlx-server --model "$TEST_MLX_MODEL" --help \
    >"$WORK/unset-env.log" 2>&1; then
    ok "startup: an unset allowlisted variable does not abort the run"
  else
    fail "startup: an unset allowlisted variable does not abort the run" "$WORK/unset-env.log"
  fi
else
  skip "startup: an unset allowlisted variable does not abort the run" "mlx_lm.server not on PATH"
fi

# The binary that enforces the sandbox must not come from PATH: a writable
# entry ahead of /usr/bin would otherwise run the tool unsandboxed, under a
# banner claiming otherwise. Plant a stub and check it is never reached.
mkdir -p "$SCRATCH/fakebin"
printf '#!/bin/sh\ntouch "%s/stub-ran"\n' "$SCRATCH" >"$SCRATCH/fakebin/sandbox-exec"
chmod +x "$SCRATCH/fakebin/sandbox-exec"
rm -f "$SCRATCH/stub-ran"
if [[ -n "$LLAMA_SERVER" ]]; then
  PATH="$SCRATCH/fakebin:$PATH" "$SANDBOX" llama-server --help >"$WORK/hijack.log" 2>&1
  if [[ -e "$SCRATCH/stub-ran" ]]; then
    fail "startup: sandbox-exec is not taken from PATH" "$WORK/hijack.log"
  else
    ok "startup: sandbox-exec is not taken from PATH"
  fi
else
  skip "startup: sandbox-exec is not taken from PATH" "llama-server not on PATH"
fi

# Model specs become local paths under the models dir, so a spec that walks
# out of it must be refused before anything is created — the HF URL
# normalizes ".." away at the host root, so the fetch itself would succeed.
spec_reject() { # $1 subcommand, $2 spec
  if "$SANDBOX" "$1" --model "$2" >"$WORK/spec.log" 2>&1; then
    fail "spec: '$2' is refused" "$WORK/spec.log"
  elif grep -q 'not a Hugging Face repo id\|invalid file selection' "$WORK/spec.log"; then
    ok "spec: '$2' is refused"
  else
    fail "spec: '$2' is refused (wrong error)" "$WORK/spec.log"
  fi
}
spec_reject llama-server '../../org/repo:file.gguf'
spec_reject llama-server 'org/repo:../../evil.gguf'
spec_reject mlx-server '../../org/repo'

# a .sock --host runs unsandboxed with full privileges on a caller-typed path, so
# it must never unlink anything but a stale socket of ours.
printf 'important\n' >"$SCRATCH/notasocket.sock"
if "$SANDBOX" llama-server --model "$TEST_GGUF_MODEL" --host "$SCRATCH/notasocket.sock" \
  >"$WORK/sock-file.log" 2>&1; then
  fail "socket: an existing non-socket file is refused" "$WORK/sock-file.log"
elif grep -q 'socket path must be a socket owned by you' "$WORK/sock-file.log" &&
  [[ "$(cat "$SCRATCH/notasocket.sock")" == important ]]; then
  ok "socket: an existing non-socket file is refused (and left intact)"
else
  fail "socket: an existing non-socket file is refused" "$WORK/sock-file.log"
fi

# A repo with no GGUF listing must reach its error message, not exit blank.
"$SANDBOX" llama-server --model no-such-org/no-such-repo-xyz:Q4_K_M >"$WORK/no-listing.log" 2>&1
if grep -q 'cannot resolve quant' "$WORK/no-listing.log"; then
  ok "startup: an unresolvable model reports why"
else
  fail "startup: an unresolvable model reports why" "$WORK/no-listing.log"
fi

# ── system.sb's wholesale grants stay re-armed ────────────
# system.sb (imported by common.sb) ends with a bare (allow sysctl-read)
# and an unfiltered process-info grant; common.sb denies both. Without
# those denies a sandboxed tool reads other processes' argv, which is
# where credentials live.
cat >"$WORK/leak.py" <<'PYEOF'
import ctypes, ctypes.util, sys
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
bad = []
# Values outside the allowlist must be refused.
for name in ("kern.uuid", "net.inet.ip.forwarding", "kern.boottime"):
    buf = ctypes.create_string_buffer(1024); n = ctypes.c_size_t(1024)
    if libc.sysctlbyname(name.encode(), buf, ctypes.byref(n), None, 0) == 0:
        bad.append("sysctl:" + name)
# Another process's argv (KERN_PROCARGS2 = 49) and executable path.
for pid in range(1, 400):
    mib = (ctypes.c_int * 3)(1, 49, pid)
    buf = ctypes.create_string_buffer(8192); n = ctypes.c_size_t(8192)
    if libc.sysctl(mib, 3, buf, ctypes.byref(n), None, 0) == 0 and n.value > 4:
        bad.append("argv:%d" % pid); break
path = ctypes.create_string_buffer(4096)
for pid in range(1, 400):
    if libc.proc_pidpath(pid, path, 4096) > 0:
        bad.append("pidpath:%d" % pid); break
print(" ".join(bad))
sys.exit(1 if bad else 0)
PYEOF
if [[ -n "$PY" ]]; then
  leak_out="$(mlx_probe - <"$WORK/leak.py")"
  leak_rc=$?
  if [[ $leak_rc -eq 0 ]]; then
    ok "probe: system.sb's blanket sysctl/process-info grants are re-armed"
  else
    fail "probe: system.sb's blanket sysctl/process-info grants are re-armed (leaked: ${leak_out:-python failed})"
  fi
else
  skip "probe: system.sb's blanket sysctl/process-info grants are re-armed" "no python3 in $PKG_STORE"
fi

# ── Download integrity ────────────────────────────────────
# Never modify the user's cache. A failed download must leave it usable.
MLX_CACHE="${SANDBOXED_AI_MODELS:-$STATE_DIR/models}/$TEST_MLX_MODEL"
check_integrity() (
  export SANDBOXED_AI_MODELS="$WORK/models"
  mkdir -p "$SANDBOXED_AI_MODELS" || exit 1
  # shellcheck source=sandbox.sh
  source "$SANDBOX"
  valid_hf_repo "$TEST_MLX_MODEL" || exit 1
  copy="$MODELS_DIR/$TEST_MLX_MODEL"
  mkdir -p "${copy%/*}" || exit 1
  /bin/cp -cRL "$MLX_CACHE" "$copy" || exit 1
  rm -f "$copy/.download-complete" "$copy/.config.json.digest" || exit 1
  printf '{"tampered":true}' >"$copy/config.json" || exit 1
  "$SANDBOX" mlx-server --model "$TEST_MLX_MODEL" --help || exit 1
  cmp "$MLX_CACHE/config.json" "$copy/config.json"
)
if [[ -f "$MLX_CACHE/config.json" && -n "$MLX_SERVER" ]]; then
  if check_integrity >"$WORK/integrity.log" 2>&1; then
    ok "integrity: a tampered cached file is detected and replaced"
  else
    fail "integrity: a tampered cached file is detected and replaced" "$WORK/integrity.log"
  fi
else
  skip "integrity: a tampered cached file is detected and replaced" "no cached MLX config.json"
fi

# ── mlx exec grant names the entry point's chain only ─────
# The profile names the entry point, its shebang interpreter and any
# wrapper indirection, so an unrelated binary from the same store must be
# refused.
MLX_BIN="$(realpath "$MLX_SERVER" 2>/dev/null || printf '%s' "$MLX_SERVER")"
# A real file, not a shell builtin, and unrelated to the mlx chain.
OTHER_BIN=""
for _cand in ls bash; do
  _cand_path="$(realpath "$(command -v "$_cand" 2>/dev/null)" 2>/dev/null || true)"
  if [[ -n "$_cand_path" && "$_cand_path" == "$PKG_STORE"/* ]]; then
    OTHER_BIN="$_cand_path"
    break
  fi
done
if [[ -n "$MLX_BIN" && "$OTHER_BIN" == "$PKG_STORE"/* ]]; then
  mlx_wrapped="${MLX_BIN%/*}/.${MLX_BIN##*/}-wrapped"
  [[ -x "$mlx_wrapped" ]] || mlx_wrapped=/dev/null
  mkdir -p "$STATE_DIR/cache/mlx-server" "$STATE_DIR/tmp/mlx-server"
  if (cd "$STATE_DIR/cache/mlx-server" && sandbox-exec \
    -D COMMON_SB="$ROOT/profiles/common.sb" \
    -D SERVER_SB="$ROOT/profiles/server.sb" \
    -D NET_SB="$ROOT/profiles/net-tcp.sb" \
    -D NET_TARGET="*:$PORT" \
    -D PKG_STORE="$PKG_STORE" \
    -D HOME_DIR="$HOME" \
    -D HOME_PARENT="$(dirname "$HOME")" \
    -D STDOUT_PATH=/dev/null \
    -D STDERR_PATH=/dev/null \
    -D DARWIN_USER_TEMP_DIR="$DARWIN_TMP" \
    -D DARWIN_METAL_CACHE="$DARWIN_CACHE/com.apple.metal" \
    -D DARWIN_METALFE_CACHE="$DARWIN_CACHE/com.apple.metalfe" \
    -D CA_FILE=/dev/null \
    -D MLX_SERVER="$MLX_BIN" \
    -D MLX_INTERP=/dev/null \
    -D MLX_WRAPPED="$mlx_wrapped" \
    -D MLX_WRAPPED_INTERP=/dev/null \
    -D MODEL_DIR="$STATE_DIR/models" \
    -D CACHE_DIR="$STATE_DIR/cache/mlx-server" \
    -D TMPDIR="$STATE_DIR/tmp/mlx-server" \
    -f "$ROOT/profiles/mlx-server.sb" \
    "$OTHER_BIN" >/dev/null 2>&1); then
    fail "probe: mlx sandbox refuses unrelated store binaries ($OTHER_BIN ran)"
  else
    ok "probe: mlx sandbox refuses unrelated store binaries"
  fi
else
  skip "probe: mlx sandbox refuses unrelated store binaries" "mlx_lm.server or a $PKG_STORE binary unavailable"
fi

# ── The servers do not share cache state either ───────────
# Each server gets its own cache dir (Metal PSO cache, HF hub cache). One
# shared dir would let either rewrite what the other loads on its next
# start, in a process holding the GPU and the weights.
if [[ -n "$PY" ]]; then
  mkdir -p "$STATE_DIR/cache/llama-server"
  if mlx_probe -c 'import sys; open(sys.argv[1], "w").close()' "$STATE_DIR/cache/llama-server/probe" 2>/dev/null; then
    rm -f "$STATE_DIR/cache/llama-server/probe"
    fail "probe: one server cannot write the other's cache"
  else
    ok "probe: one server cannot write the other's cache"
  fi
else
  skip "probe: one server cannot write the other's cache" "no python3 in $PKG_STORE"
fi

# ── Regression: getfqdn must not SIGKILL the mlx sandbox ──
# Python's http.server resolves the bind address at startup; the reverse
# lookup once escalated into mDNSResponder and tripped the fatal
# network-outbound deny (fixed by the hosts-file grant + plain deny).
if [[ -n "$PY" ]]; then
  if mlx_probe -c 'import socket; socket.getfqdn("127.0.0.1")' 2>/dev/null; then
    ok "probe: getfqdn survives under mlx-server.sb"
  else
    fail "probe: getfqdn survives under mlx-server.sb"
  fi
else
  skip "probe: getfqdn survives under mlx-server.sb" "no python3 in $PKG_STORE"
fi

# Splash requires a large target. Test the packaged launcher without weights.
if [[ -n "$SPLASH" ]] && "$SANDBOX" splash --help >"$WORK/splash-help.log" 2>&1 &&
  grep -q 'splash serve' "$WORK/splash-help.log"; then
  ok "Splash launcher in Seatbelt"
else
  fail "Splash launcher in Seatbelt" "$WORK/splash-help.log"
fi

if [[ -n "$SPLASH" ]] && "$BASH" "$ROOT/tests/splash-sandbox.sh" >"$WORK/splash-probes.log" 2>&1; then
  ok "Splash file, process and network permissions"
else
  fail "Splash file, process and network permissions" "$WORK/splash-probes.log"
fi

if [[ -n "${TEST_SPLASH_MODEL:-}" ]]; then
  splash_args=(--model "$TEST_SPLASH_MODEL" --max-context 32768)
  if [[ -n "${TEST_SPLASH_DRAFT:-}" ]]; then
    splash_args+=(--draft-model "$TEST_SPLASH_DRAFT")
  fi
  start_server splash splash --host "$SCRATCH/splash.sock" "${splash_args[@]}"
  if wait_http "--unix-socket $SCRATCH/splash.sock http://localhost/health" 1800 &&
    python3 - "$SCRATCH/splash.sock" <<'PY'
import http.client
import json
import socket
import sys

def request(method, path, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", 8080)
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(120)
        sock.connect(sys.argv[1])
        connection.sock = sock
        connection.request(method, path, body, {"Content-Type": "application/json"})
        response = connection.getresponse()
        assert response.status == 200, response.read()
        return response.read()

model = json.loads(request("GET", "/v1/models"))["data"][0]
assert model["id"] and "/" not in model["id"], model
assert model["context_length"] == model["max_model_len"] == 32768, model
body = json.dumps({"model": model["id"], "stream": True, "max_tokens": 16,
                   "messages": [{"role": "user", "content": "Say OK."}]})
stream = request("POST", "/v1/chat/completions", body)
assert b'"choices"' in stream and b"data: [DONE]" in stream, stream
PY
  then
    ok "Splash socket, Pi model discovery, context and streaming"
  else
    fail "Splash socket, Pi model discovery, context and streaming" "$WORK/splash.log"
  fi
  stop_server
else
  skip "Splash inference" "set TEST_SPLASH_MODEL on an M3 or later with macOS 26.4+"
fi

# ── Summary ───────────────────────────────────────────────
echo
printf '# pass %d, fail %d, skip %d\n' "$PASS" "$FAIL" "$SKIP"
[[ "$FAIL" -eq 0 ]]
