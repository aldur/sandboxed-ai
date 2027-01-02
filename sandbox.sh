#!/usr/bin/env bash
# Sandbox local AI tools with macOS seatbelt (sandbox-exec).
#
# Layout: constants → sandbox helpers → Hugging Face downloads → model
# resolution (GGUF, MLX) → one cmd_* per subcommand, each ending in
# `exec env -i … sandbox-exec` with every grant spelled out → dispatch.
# --log tees output on the host; run.sb denies the log directory after each
# tool's full profile, including when broader grants contain that directory.
# The environment is an allowlist, not an inheritance: see sandbox_env.
#
# Subcommand → seatbelt profile (all import common.sb; the servers also
# import net-tcp.sb or net-unix.sb, chosen by a .sock --host):
#   llama-server → llama-server.sb    mlx-server → mlx-server.sb
#   splash → splash.sb
#
# sandbox-exec -D values are literal strings consumed by (param ...) in the
# profiles — they parameterize path/address filters, never profile code.
set -euo pipefail

# ${var,,}, associative arrays, namerefs, and empty arrays under `set -u`
# need a modern bash (nix and homebrew both ship 5.x).
((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) ||
  {
    printf 'error: bash >= 4.4 required (found %s) — install with "brew install bash" or use nix\n' "$BASH_VERSION" >&2
    exit 1
  }
SCRIPT_DIR="$(CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROFILES_DIR="$SCRIPT_DIR/profiles"

# Program name shown in usage/messages. The Nix wrapper sets SANDBOXED_AI_PROG
# so it reads `sandboxed-ai`; run directly it falls back to the script basename.
# ($0 itself must stay the real path — SCRIPT_DIR above depends on it.)
PROG="${SANDBOXED_AI_PROG:-${0##*/}}"

# ── Defaults ──────────────────────────────────────────────
# Give each server a separate home, cache and scratch directory.
PORT=8080
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/sandboxed-ai"
# Existing relocated state may be symlinked; seatbelt grants physical paths.
STATE_DIR="$(realpath "$STATE_DIR" 2>/dev/null || printf '%s' "$STATE_DIR")"
# Parent of the per-server cache dirs (Metal PSO cache, HF hub cache);
# each server appends its own name. Sharing one would let either server
# rewrite what the other loads on its next start — the same channel the
# per-subcommand scratch dirs below close, one trust level up.
CACHE_DIR="$STATE_DIR/cache"
TMPDIR="$STATE_DIR/tmp"
# Weights are large and often belong on another volume; SANDBOXED_AI_MODELS
# relocates them. Resolve symlinks so Seatbelt matches MODEL_DIR.
MODELS_DIR="${SANDBOXED_AI_MODELS:-$STATE_DIR/models}"
MODELS_DIR="$(realpath "$MODELS_DIR" 2>/dev/null || printf '%s' "$MODELS_DIR")"

# The binary that enforces every profile in this repo, by absolute path.
# Never resolved through PATH: PATH is inherited from the caller (and passed
# on through the env allowlist), so a writable entry ahead of /usr/bin —
# ~/.local/bin, a stray ./node_modules/.bin — would let a stub take its
# place and run the tool with no sandbox at all, under a banner that says
# "Starting sandboxed …". The model binaries go through resolve_binary for
# the same reason; this one cannot afford even that much indirection.
# The invoking user's home, resolved before any subcommand re-roots HOME.
# common.sb grants path-traversal metadata on this rather than all of
# /Users: on a shared machine the other users' trees are none of our
# business, and everything this script owns lives under here.
HOME_DIR="$(realpath "$HOME" 2>/dev/null || printf '%s' "$HOME")"
# ...and its parent as a bare literal: sqlite stats every ancestor of the
# database it opens, so /Users must be stat-able even though nothing needs
# to look inside it.
HOME_PARENT="${HOME_DIR%/*}"
[[ -n "$HOME_PARENT" ]] || HOME_PARENT=/

SANDBOX_EXEC=/usr/bin/sandbox-exec
# The other macOS system tools this script runs before any sandbox
# exists, pinned by absolute path for the SANDBOX_EXEC reason above: a
# PATH stub would run them as the real user. All ship with macOS under
# SIP-protected paths.
GETCONF=/usr/bin/getconf
LSOF=/usr/sbin/lsof
# PORT stays writable: the server subcommands take --port.
readonly SCRIPT_DIR PROFILES_DIR PROG STATE_DIR MODELS_DIR HOME_DIR HOME_PARENT SANDBOX_EXEC GETCONF LSOF

# ── Output & usage ────────────────────────────────────────
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}
# Prints to stdout; callers whose stdout is captured redirect to stderr.
info() { printf '  %-14s %s\n' "$1" "$2"; }

# Shared Hugging Face download and resolution machinery (also sourced by
# sandbox-linux.sh). It uses die, info, MODELS_DIR and hf_curl from this
# file.
. "$SCRIPT_DIR/hf.sh"
. "$SCRIPT_DIR/logging.sh"

# ── Sandboxed fetch ───────────────────────────────────────
# hf.sh reaches Hugging Face only through this function: curl inside its
# own seatbelt (hf-fetch.sb). It runs unsandboxed nowhere — a hostile
# response that exploits curl gets TLS out and MODELS_DIR, not the user
# account. -q comes first so ~/.curlrc cannot inject options, and the
# empty environment drops the proxy variables for the same reason.
#
# The CA bundle is passed explicitly (--cacert): under `env -i` curl
# cannot see SSL_CERT_FILE, and the profile grants exactly one bundle.
# First match wins: the nix-darwin bundle, a generic override, then the
# system one — present on every macOS.
hf_curl_init() {
  HF_CURL_BIN="$(resolve_binary "${CURL:-}" curl CURL)"
  case "$HF_CURL_BIN" in
  /usr/*) HF_CURL_STORE=/usr ;; # system curl: no package store
  /nix/* | /opt/homebrew/*) HF_CURL_STORE="$(pkg_store_for "$HF_CURL_BIN")" ;;
  # Refuse here, not inside pkg_store_for: hf_curl first runs under
  # `$(hf_listing ...) || ...`, where errexit is off, so a `die` in the
  # `$(...)` ends only the subshell and an empty PKG_STORE reaches
  # sandbox-exec ("empty subpath pattern").
  *) die "cannot determine package store for: $HF_CURL_BIN" ;;
  esac
  local ca
  HF_CA_FILE=""
  for ca in "${NIX_SSL_CERT_FILE:-}" "${SSL_CERT_FILE:-}" /etc/ssl/cert.pem; do
    [[ -n "$ca" && -f "$ca" ]] || continue
    HF_CA_FILE="$(realpath "$ca" 2>/dev/null)" && break
    HF_CA_FILE=""
  done
  [[ -n "$HF_CA_FILE" ]] ||
    die "no CA bundle found for the fetch sandbox (set NIX_SSL_CERT_FILE or SSL_CERT_FILE)"
}

# Transport policy for every fetch, shared with sandbox-linux.sh's hook:
# HTTPS only, redirects included (-L must never land on http:), a bounded
# connect, and a stall abort (< 1 KB/s for 60 s) instead of --max-time —
# a large model legitimately downloads for longer than any sane cap.
readonly -a HF_CURL_OPTS=(
  --proto '=https' --proto-redir '=https'
  --connect-timeout 30 --speed-limit 1024 --speed-time 60
)

hf_curl() {
  [[ -n "${HF_CURL_BIN:-}" ]] || hf_curl_init
  env -i "$SANDBOX_EXEC" \
    -D COMMON_SB="$PROFILES_DIR/common.sb" \
    -D PKG_STORE="$HF_CURL_STORE" \
    -D HOME_DIR="$HOME_DIR" \
    -D HOME_PARENT="$HOME_PARENT" \
    -D STDOUT_PATH=/dev/null \
    -D STDERR_PATH=/dev/null \
    -D CURL="$HF_CURL_BIN" \
    -D MODELS_DIR="$MODELS_DIR" \
    -D CA_FILE="$HF_CA_FILE" \
    -D TOOL_SB="$PROFILES_DIR/hf-fetch.sb" \
    -D LOG_DIR="$(canon "$STATE_DIR")/logs" \
    -f "$PROFILES_DIR/run.sb" \
    "$HF_CURL_BIN" -q "${HF_CURL_OPTS[@]}" --cacert "$HF_CA_FILE" "$@"
}

usage() {
  cat >&2 <<EOF
Usage: $PROG [--log] <command> [options]

Logging (before the command):
  --log                 Save stdout/stderr under $STATE_DIR/logs and keep
                        displaying output.

Commands:
  llama-server  Start the llama-server (sandboxed)
  llama-bench   Run llama-bench (sandboxed, no network)
  mlx-server    Start mlx_lm.server (sandboxed)
  splash        Start Splash (sandboxed)

llama-server options:
  --model SPEC          Local path, HF file (org/repo:file.gguf), or
                        HF quant (org/repo:Q4_K_M). Omit the part after ':'
                        to list available GGUF files. llama-server's
                        -hf/-hfr/--hf-repo are accepted as aliases.
  --model-draft SPEC    Draft model for speculative decoding, same spec
                        grammar (aliases: -md, -hfd, -hfrd, --hf-repo-draft).
  --chat-template-file SPEC
                        Chat template: local path or HF file
                        (org/repo:file.jinja). Omit the part after ':' to
                        list the repo's .jinja files. Pair with --jinja.
  --mmproj SPEC         Multimodal projector for vision models, same spec
                        grammar. Quant labels match only mmproj-*.gguf files.
  --socket              Use a private socket at $STATE_DIR/sockets/llama-server.sock.
  --host ADDR           TCP address to bind (default 127.0.0.1), or a
                        UNIX domain socket when ADDR ends in .sock.
  --port PORT           TCP port to bind (default 8080).
  All other flags are passed through to llama-server.

llama-bench options:
  --model SPEC          Same spec grammar as llama-server (llama-bench's
                        own -m and the -hf aliases also work). The spec
                        resolves and downloads host-side; the bench then
                        runs with no network at all.
  All other flags are passed through to llama-bench (-p, -n, -b, -ub,
  -ngl, -fa, -ctk, -ctv, ...).

mlx-server options:
  --model SPEC          Local model directory or HF repo of an MLX model
                        (e.g. mlx-community/Qwen3-8B-4bit). Vision models
                        (config.json with a vision tower) are served with
                        mlx_vlm.server, text models with mlx_lm.server.
  --socket              Use a private socket at $STATE_DIR/sockets/mlx-server.sock.
  --host ADDR           TCP address to bind (default 127.0.0.1), or a
                        UNIX domain socket when ADDR ends in .sock.
  --port PORT           TCP port to bind (default 8080).
  All other flags are passed through to the server.

splash options:
  --model SPEC          GGUF file, HF repo:QUANT, MLX directory, or MLX repo.
  --draft-model SPEC    Local DFlash2 directory or HF repo (default from metadata).
  --mmproj SPEC         Local GGUF projector or HF repo:file.
  --socket              Use a private socket at $STATE_DIR/sockets/splash.sock.
  --host ADDR           TCP address (default 127.0.0.1) or path ending in .sock.
  --port PORT           TCP port (default 8080).
  --enable-ane          Let Splash use the Neural Engine for dense prefill.
  Other options go to splash serve.

Environment:
  XDG_STATE_HOME     Parent of the per-user dir holding models, caches and
                     each tool's home (default: ~/.local/state)
  SANDBOXED_AI_MODELS
                     Model directory, for weights on another volume
                     (default: \$XDG_STATE_HOME/sandboxed-ai/models)
  SANDBOXED_AI_PROG  Program name shown in this help (set by the Nix wrapper)
  MODEL              Model spec (overridden by --model)
  MMPROJ             Projector spec (overridden by --mmproj)
  LLAMA_SERVER, LLAMA_BENCH, MLX_SERVER, MLX_VLM_SERVER, SPLASH, CURL
                     Explicit binary paths (fallback: PATH lookup)
  NIX_SSL_CERT_FILE  CA bundle granted read-only to the mlx sandbox
EOF
  exit 1
}

# ── Sandbox helpers: exec targets & grants ────────────────
# Everything here produces a value handed to sandbox-exec as a -D parameter
# (or the binary that is exec'd), i.e. the security-relevant inputs.

# Locate the executable for a command. $1 is an explicit override (from the
# env var named $3) and wins over the PATH lookup of $2. Prints an absolute,
# symlink-free path: the profiles grant exec on a literal path and seatbelt
# matches the resolved one, so a symlinked entry point (Homebrew keeps
# bin/* as links into Cellar, nix links python3 → python3.13) would be
# denied if the link path were granted instead.
resolve_binary() {
  local override="$1" name="$2" var="$3" hint="${4:-}" bin

  if [[ -n "$override" ]]; then
    [[ -x "$override" ]] || die "$name not executable: $override (from \$$var)"
    bin="$(abspath "$override")"
  else
    bin="$(command -v "$name")" ||
      die "$name not found on PATH. ${hint:-Install it or set $var.}"
  fi
  realpath "$bin" 2>/dev/null || printf '%s' "$bin"
}

# Package store prefix of a binary: the subtree the profiles grant read +
# execute on (PKG_STORE). Fails closed on an unrecognized location.
pkg_store_for() {
  case "$1" in
  /nix/*) printf '/nix' ;;
  /opt/homebrew/*) printf '/opt/homebrew' ;;
  *) die "cannot determine package store for: $1" ;;
  esac
}

# TMPDIR does not redirect the directories that Apple frameworks get from confstr.
resolve_darwin_dirs() {
  DARWIN_USER_TEMP_DIR="$(realpath "$("$GETCONF" DARWIN_USER_TEMP_DIR)" 2>/dev/null)" ||
    die "cannot resolve DARWIN_USER_TEMP_DIR"
  local cache
  cache="$(realpath "$("$GETCONF" DARWIN_USER_CACHE_DIR)" 2>/dev/null)" ||
    die "cannot resolve DARWIN_USER_CACHE_DIR"
  # Keep the parent cache directory outside the server's write grants.
  DARWIN_ANE_CACHE="$cache/splash-ane"
  DARWIN_METAL_CACHE="$cache/com.apple.metal"
  DARWIN_METALFE_CACHE="$cache/com.apple.metalfe"
  mkdir -p "$DARWIN_METAL_CACHE" "$DARWIN_METALFE_CACHE"
}

# The interpreter named by $1's shebang, resolved and without its
# arguments. Empty when $1 is a real binary (or unreadable).
shebang_interp() {
  local line
  IFS= read -r line <"$1" 2>/dev/null || return 0
  [[ "$line" == '#!'* ]] || return 0
  line="${line#\#!}"
  line="${line#"${line%%[![:space:]]*}"}" # leading space after #!
  line="${line%%[[:space:]]*}"
  # Resolved: seatbelt matches the real path (nix links python3 → python3.13).
  realpath "$line" 2>/dev/null || printf '%s' "$line"
}

# Every file the mlx entry point must exec, so the profile can name them
# instead of allowing the whole package store (which under Homebrew is
# every binary in /opt/homebrew). Two shapes are covered:
#   nix:      bin/x (bash wrapper) → bash → bin/.x-wrapped → python3
#   homebrew: bin/x (python script) → python3 [→ Python.app/Contents/MacOS/Python]
# Sets MLX_INTERP, MLX_WRAPPED and MLX_WRAPPED_INTERP, each /dev/null when
# that link is absent — sandbox-exec errors on a parameter referenced but
# never passed, and /dev/null cannot be exec'd. Nothing deeper is needed:
# the profile denies process-fork, so the server cannot spawn anything
# beyond replacing itself along this chain.
resolve_mlx_exec() {
  local bin="$1"
  MLX_INTERP="$(shebang_interp "$bin")"
  MLX_WRAPPED="${bin%/*}/.${bin##*/}-wrapped"
  MLX_WRAPPED_INTERP=""
  if [[ -x "$MLX_WRAPPED" ]]; then
    MLX_WRAPPED_INTERP="$(shebang_interp "$MLX_WRAPPED")"
  else
    MLX_WRAPPED=""
    # macOS framework builds (Homebrew Python) exec Python.app from bin/python3.*.
    if [[ "$MLX_INTERP" == */Frameworks/Python.framework/Versions/*/bin/* ]]; then
      local fw_dir="${MLX_INTERP%/bin/*}"
      local fw_python="$fw_dir/Resources/Python.app/Contents/MacOS/Python"
      if [[ -x "$fw_python" ]]; then
        fw_python="$(realpath "$fw_python" 2>/dev/null || printf '%s' "$fw_python")"
        if [[ "$fw_python" == "$fw_dir"/* ]]; then
          MLX_WRAPPED_INTERP="$fw_python"
        fi
      fi
    fi
  fi
  : "${MLX_INTERP:=/dev/null}"
  : "${MLX_WRAPPED:=/dev/null}"
  : "${MLX_WRAPPED_INTERP:=/dev/null}"
}

# Check whether the resolved mlx_lm/mlx_vlm package supports --host *.sock.
mlx_supports_socket() {
  local bin="$1" pkg="$2" site
  site="$(cd -P -- "$(dirname -- "$bin")/.." && pwd)"
  grep -Fq 'endswith(".sock")' "$site"/lib/python*/site-packages/"$pkg"/server.py 2>/dev/null
}

# The CA bundle the mlx profile grants read on: huggingface_hub builds an
# SSL context even in offline mode, and nixpkgs' certifi opens
# NIX_SSL_CERT_FILE verbatim (/no-cert-file.crt is its "unset" marker). On
# nix-darwin that path is a symlink chain the sandbox won't traverse, so
# resolve it and hand the real file to both the profile and (re-exported)
# certifi. Sets CA_FILE; /dev/null means "no bundle" — the profile
# references the param unconditionally and sandbox-exec errors on a
# never-passed one.
resolve_ca_file() {
  CA_FILE="/dev/null"
  local ca="${NIX_SSL_CERT_FILE:-/no-cert-file.crt}"
  [[ "$ca" != "/no-cert-file.crt" ]] || return 0
  ca="$(realpath "$ca" 2>/dev/null)" || return 0
  export NIX_SSL_CERT_FILE="$ca"
  CA_FILE="$ca"
}

# Network personality for the server sandboxes, as two mutable globals the
# exec blocks pass through: NET_SB is the profile snippet imported via
# (import (param "NET_SB")), NET_TARGET the one filter value it consumes.
# Default is TCP on $PORT (net-tcp.sb); a .sock --host selects net-unix.sb
# with the socket path as the filter — each personality grants nothing of
# the other's surface. The path must end in .sock (all three servers key
# UNIX-socket mode off that suffix on --host) and is normalized here, to
# absolute with symlinks resolved (seatbelt matches resolved paths).
# Check that an existing socket is stale before removing it; without lsof
# we cannot safely make that decision.
socket_in_use() {
  [[ -x "$LSOF" ]] || die "cannot check an existing socket without $LSOF"
  [[ -n "$("$LSOF" -t -- "$1" 2>/dev/null)" ]]
}

select_net() {
  NET_SB="$PROFILES_DIR/net-tcp.sb"
  NET_TARGET="*:$PORT"

  local sock="${1:-}"
  [[ -n "$sock" ]] || return 0
  [[ "$sock" == *.sock ]] || die "socket path must end in .sock: $sock"
  [[ "$sock" == /* ]] || sock="$PWD/$sock"
  # -m 700 (applied only to a directory we create) and umask 077 below keep
  # the socket owner-only: the servers authenticate nobody, and on macOS
  # connecting to a UNIX socket needs write permission on it, so anything
  # group- or world-writable is an open door to the model. Without the
  # umask the mode is whatever the caller's happens to be — 0755 under the
  # usual 022, but 0775 under 002.
  # ${sock%/*} is empty for a path directly under / ("/x.sock").
  local dir="${sock%/*}"
  [[ -n "$dir" ]] || dir=/
  [[ "$dir" != "$STATE_DIR/sockets" ]] || private_state_dir sockets
  mkdir -m 700 -p "$dir" # the profile grants only the socket path itself

  # Resolve symlinks: on macOS /tmp really is /private/tmp, and seatbelt
  # compares against the resolved path. The profile grant and the server's
  # --host both need the real one, or bind() gets denied.
  dir="$(realpath "$dir" 2>/dev/null || (cd "$dir" && pwd -P))"
  sock="$dir/${sock##*/}"

  # A stale socket file would make bind() fail, so it has to go — but this
  # runs unsandboxed with full user privileges on a path the caller typed,
  # so only ever unlink a socket, and never one something is listening on:
  # a fat-fingered --host /opt/homebrew/var/run/mysqld/mysqld.sock must
  # not take out a live database.
  if [[ -e "$sock" || -L "$sock" ]]; then
    [[ ! -L "$sock" && -S "$sock" && -O "$sock" ]] ||
      die "socket path must be a socket owned by you, not a symlink: $sock"
    ! socket_in_use "$sock" ||
      die "socket path is already served by another process: $sock"
    rm -f "$sock"
  fi
  umask 077
  NET_SB="$PROFILES_DIR/net-unix.sb"
  NET_TARGET="$sock"
}

# ── Subcommands ───────────────────────────────────────────
# Each cmd_* cds into a directory its profile grants read on: getcwd() is
# subject to the sandbox, and Python raises EPERM from it (rich computes
# os.getcwd() at import) anywhere else. That directory is what tmux reports
# as the pane's path while the tool runs. Each ends in `exec sandbox-exec` with every grant
# spelled out at the call site — keep it that way: the full parameter set of
# every sandbox must stay auditable where it is used. run.sb imports the
# selected TOOL_SB, then denies LOG_DIR after all its grants. The -D blocks share a
# fixed order: COMMON_SB, SERVER_SB, NET_*, PKG_STORE,
# DARWIN_USER_*, per-command params, -f, argv.

# Resolve redirected output files for the profile. A pipe or a
# terminal needs none of this. /dev/null stands in for "not a file", since
# the profiles reference the parameters unconditionally.
resolve_stdio() {
  STDOUT_PATH=/dev/null
  STDERR_PATH=/dev/null
  [[ -x "$LSOF" ]] || return 0
  local fd var path
  for fd in 1 2; do
    [[ -f "/dev/fd/$fd" ]] || continue
    path="$("$LSOF" -a -d "$fd" -p $$ -Fn 2>/dev/null | grep '^n' | cut -c2- | head -1)" || continue
    [[ -n "$path" && "$path" == /* ]] || continue
    var="STDOUT_PATH"
    [[ "$fd" == 2 ]] && var="STDERR_PATH"
    printf -v "$var" '%s' "$path"
  done
  return 0
}

# die unless the option $1 is followed by a value.
need_arg() { [[ $# -ge 2 ]] || die "$1 requires an argument"; }

# Variables every sandboxed tool gets: where to find programs, and enough
# terminal/locale context to render output. None carry credentials.
readonly -a ENV_BASE=(PATH TERM TERM_PROGRAM COLORTERM LANG LC_ALL LC_CTYPE TZ NO_COLOR)

# Build the `env -i` prefix for a sandboxed exec into the array named by
# $1, passing through only the variables named in the remaining arguments
# (unset ones are skipped).
#
# Keep credentials and interpreter overrides out of the server environment.
sandbox_env() {
  local -n _env="$1"
  shift
  _env=(env -i)
  local var
  for var in "${ENV_BASE[@]}" "$@"; do
    [[ -n "${!var:-}" ]] && _env+=("$var=${!var}")
  done
  return 0
}

# Canonical form of $1 for comparison, unresolved if it does not exist yet.
canon() { realpath "$1" 2>/dev/null || printf '%s' "${1%/}"; }

cmd_llama() {
  # Consumes --model/--mmproj/--host and the draft/template flags below;
  # everything else passes through.
  # MODEL/MMPROJ are intentionally global: the flags override the env vars.
  local -a extra_args=()
  local socket="" want_help="" host_arg="" tcp_host="" port_arg=""
  local draft_spec="" template_spec=""
  [[ $# -gt 0 ]] || want_help=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
    # -m/-hf/-hfr/--hf-repo are llama-server's own model/HF flags. The sandbox
    # denies network, so the server must never see -hf*: consume them and
    # resolve the spec host-side, like --model.
    -m | --model | -hf | -hfr | --hf-repo)
      need_arg "$@"
      MODEL="$2"
      shift 2
      ;;
    # The draft model (speculative decoding) is a second GGUF the server
    # reads. Consumed for the same reason: resolved host-side, granted
    # read-only, and passed on as a local --model-draft.
    -hfd | -hfrd | --hf-repo-draft | -md | --model-draft)
      need_arg "$@"
      draft_spec="$2"
      shift 2
      ;;
    # A chat template is a single jinja file, local or from HF.
    --chat-template-file)
      need_arg "$@"
      template_spec="$2"
      shift 2
      ;;
    --mmproj)
      need_arg "$@"
      MMPROJ="$2"
      shift 2
      ;;
    --socket)
      socket="$STATE_DIR/sockets/llama-server.sock"
      tcp_host=""
      shift
      ;;
    --host | --host=*)
      # Same rule the servers use: a path ending in .sock means "serve on
      # that unix socket", anything else is a TCP address.
      host_arg="${1#--host}"
      host_arg="${host_arg#=}"
      if [[ -n "$host_arg" ]]; then
        shift
      else
        need_arg "$@"
        host_arg="$2"
        shift 2
      fi
      if [[ "$host_arg" == *.sock ]]; then
        socket="$host_arg"
        tcp_host=""
      else
        tcp_host="$host_arg"
        socket=""
      fi
      ;;
    --port | --port=*)
      # Consumed rather than passed through: the sandbox grant has to name
      # the same port the server binds.
      port_arg="${1#--port}"
      port_arg="${port_arg#=}"
      if [[ -n "$port_arg" ]]; then
        shift
      else
        need_arg "$@"
        port_arg="$2"
        shift 2
      fi
      [[ "$port_arg" =~ ^[0-9]+$ ]] || die "not a port number: $port_arg"
      PORT="$port_arg"
      ;;
    -h | --help)
      want_help=1
      extra_args+=("$1")
      shift
      ;;
    *)
      extra_args+=("$1")
      shift
      ;;
    esac
  done
  local help_only=""
  if [[ -z "${MODEL:-}" ]]; then
    [[ -n "$want_help" ]] || die "no model specified — use --model or set MODEL env var"
    help_only=1
  fi
  # Before the download: a bad --host should not cost a 17 GB fetch first.
  select_net "$socket"

  local model_path="" model_dir=/dev/null model_alias="" llama_server pkg_store
  if [[ -z "$help_only" ]]; then
    model_path="$(resolve_model "$MODEL")"
    model_dir="${model_path%/*}"
    model_alias="${model_dir##*/}"
  fi
  llama_server="$(resolve_binary "${LLAMA_SERVER:-}" llama-server LLAMA_SERVER \
    "Install with 'brew install llama.cpp', use 'nix develop', or set LLAMA_SERVER.")"
  pkg_store="$(pkg_store_for "$llama_server")"

  # A vision model is served from two GGUFs: the model plus a multimodal
  # projector (mmproj-*.gguf). llama-server only auto-fetches the projector
  # on its own `-hf` path, never for a local --model, so it must be resolved
  # and passed explicitly here. Quant labels resolve against projector files
  # only (see select_gguf_files); explicit filenames also work.
  local mmproj_path="" mmproj_dir=""
  if [[ -z "$help_only" && -n "${MMPROJ:-}" ]]; then
    mmproj_path="$(resolve_model "$MMPROJ" mmproj)"
    mmproj_dir="${mmproj_path%/*}"
  fi

  # The draft model resolves with the full spec grammar (quant labels
  # included); the chat template is always an explicit file.
  local draft_path="" draft_dir=""
  if [[ -z "$help_only" && -n "$draft_spec" ]]; then
    draft_path="$(resolve_model "$draft_spec")"
    draft_dir="${draft_path%/*}"
  fi
  local template_path=""
  if [[ -z "$help_only" && -n "$template_spec" ]]; then
    template_path="$(resolve_hf_file "$template_spec" '\.jinja' 'chat template')"
  fi

  TMPDIR="$TMPDIR/llama-server"
  CACHE_DIR="$CACHE_DIR/llama-server"
  mkdir -p "$CACHE_DIR" "$TMPDIR"
  export TMPDIR
  # Root ~-relative lookups inside the writable cache: the real HOME is
  # not granted, and under the env allowlist below nothing else defines it.
  export HOME="$CACHE_DIR"
  resolve_darwin_dirs
  resolve_stdio

  local -a server_args=()
  if [[ -n "$help_only" ]]; then
    server_args=(--help)
    extra_args=()
  else
    server_args=(--model "$model_path" --alias "$model_alias" --port "$PORT")
    [[ -n "$mmproj_path" ]] && server_args+=(--mmproj "$mmproj_path")
    [[ -n "$draft_path" ]] && server_args+=(--model-draft "$draft_path")
    [[ -n "$template_path" ]] && server_args+=(--chat-template-file "$template_path")
    if [[ -n "$socket" ]]; then
      server_args+=(--host "$NET_TARGET")
    elif [[ -n "$tcp_host" ]]; then
      server_args+=(--host "$tcp_host")
    fi

    printf 'Starting sandboxed llama-server:\n'
    info "binary:" "$llama_server"
    info "model:" "$model_path"
    [[ -n "$mmproj_path" ]] && info "mmproj:" "$mmproj_path"
    [[ -n "$draft_path" ]] && info "draft:" "$draft_path"
    [[ -n "$template_path" ]] && info "template:" "$template_path"
    info "alias:" "$model_alias"
    if [[ -n "$socket" ]]; then
      info "socket:" "$NET_TARGET"
    else
      info "port:" "$PORT"
    fi
    info "extra:" "${extra_args[*]:-none}"
    printf '\n'
  fi

  cd "$CACHE_DIR"

  # MMPROJ_DIR falls back to MODEL_DIR when no projector is given:
  # sandbox-exec errors out on profile parameters that were never passed.
  local -a sbx_env
  sandbox_env sbx_env HOME TMPDIR
  exec "${sbx_env[@]}" "$SANDBOX_EXEC" \
    -D COMMON_SB="$PROFILES_DIR/common.sb" \
    -D SERVER_SB="$PROFILES_DIR/server.sb" \
    -D NET_SB="$NET_SB" \
    -D NET_TARGET="$NET_TARGET" \
    -D PKG_STORE="$pkg_store" \
    -D HOME_DIR="$HOME_DIR" \
    -D HOME_PARENT="$HOME_PARENT" \
    -D STDOUT_PATH="$STDOUT_PATH" \
    -D STDERR_PATH="$STDERR_PATH" \
    -D DARWIN_USER_TEMP_DIR="$DARWIN_USER_TEMP_DIR" \
    -D DARWIN_METAL_CACHE="$DARWIN_METAL_CACHE" \
    -D DARWIN_METALFE_CACHE="$DARWIN_METALFE_CACHE" \
    -D LLAMA_SERVER="$llama_server" \
    -D MODEL_DIR="$model_dir" \
    -D MMPROJ_DIR="${mmproj_dir:-$model_dir}" \
    -D DRAFT_DIR="${draft_dir:-$model_dir}" \
    -D CHAT_TEMPLATE_FILE="${template_path:-/dev/null}" \
    -D CACHE_DIR="$CACHE_DIR" \
    -D TMPDIR="$TMPDIR" \
    -D TOOL_SB="$PROFILES_DIR/llama-server.sb" \
    -D LOG_DIR="$(canon "$STATE_DIR")/logs" \
    -f "$PROFILES_DIR/run.sb" \
    "$llama_server" "${server_args[@]}" "${extra_args[@]}"
}

cmd_bench() {
  # Consumes the model flags (llama-bench's own -m plus the -hf aliases),
  # resolved host-side as in cmd_llama; everything else passes through.
  local -a extra_args=()
  local want_help=""
  [[ $# -gt 0 ]] || want_help=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -m | --model | -hf | -hfr | --hf-repo)
      need_arg "$@"
      MODEL="$2"
      shift 2
      ;;
    -h | --help)
      want_help=1
      extra_args+=("$1")
      shift
      ;;
    *)
      extra_args+=("$1")
      shift
      ;;
    esac
  done
  local help_only=""
  if [[ -z "${MODEL:-}" ]]; then
    [[ -n "$want_help" ]] || die "no model specified — use --model or set MODEL env var"
    help_only=1
  fi

  local model_path="" model_dir=/dev/null llama_bench pkg_store
  [[ -n "$help_only" ]] || {
    model_path="$(resolve_model "$MODEL")"
    model_dir="${model_path%/*}"
  }
  llama_bench="$(resolve_binary "${LLAMA_BENCH:-}" llama-bench LLAMA_BENCH \
    "Install with 'brew install llama.cpp', use 'nix develop', or set LLAMA_BENCH.")"
  pkg_store="$(pkg_store_for "$llama_bench")"

  # Own scratch and Metal cache, not llama-server's — see CACHE_DIR above
  # on why the sandboxes must not share a writable path.
  TMPDIR="$TMPDIR/llama-bench"
  CACHE_DIR="$CACHE_DIR/llama-bench"
  mkdir -p "$CACHE_DIR" "$TMPDIR"
  export TMPDIR
  # Root ~-relative lookups inside the writable cache, as in cmd_llama.
  export HOME="$CACHE_DIR"
  resolve_darwin_dirs
  resolve_stdio

  local -a bench_args=()
  if [[ -n "$help_only" ]]; then
    bench_args=(--help)
    extra_args=()
  else
    bench_args=(-m "$model_path")
    # Keep stdout machine-readable for -o json/csv/jsonl.
    {
      printf 'Starting sandboxed llama-bench:\n'
      info "binary:" "$llama_bench"
      info "model:" "$model_path"
      info "extra:" "${extra_args[*]:-none}"
      printf '\n'
    } >&2
  fi

  cd "$CACHE_DIR"

  # No NET_TARGET: net-none.sb consumes none (see its header).
  local -a sbx_env
  sandbox_env sbx_env HOME TMPDIR
  exec "${sbx_env[@]}" "$SANDBOX_EXEC" \
    -D COMMON_SB="$PROFILES_DIR/common.sb" \
    -D SERVER_SB="$PROFILES_DIR/server.sb" \
    -D NET_SB="$PROFILES_DIR/net-none.sb" \
    -D PKG_STORE="$pkg_store" \
    -D HOME_DIR="$HOME_DIR" \
    -D HOME_PARENT="$HOME_PARENT" \
    -D STDOUT_PATH="$STDOUT_PATH" \
    -D STDERR_PATH="$STDERR_PATH" \
    -D DARWIN_USER_TEMP_DIR="$DARWIN_USER_TEMP_DIR" \
    -D DARWIN_METAL_CACHE="$DARWIN_METAL_CACHE" \
    -D DARWIN_METALFE_CACHE="$DARWIN_METALFE_CACHE" \
    -D LLAMA_BENCH="$llama_bench" \
    -D MODEL_DIR="$model_dir" \
    -D CACHE_DIR="$CACHE_DIR" \
    -D TMPDIR="$TMPDIR" \
    -D TOOL_SB="$PROFILES_DIR/llama-bench.sb" \
    -D LOG_DIR="$(canon "$STATE_DIR")/logs" \
    -f "$PROFILES_DIR/run.sb" \
    "$llama_bench" "${bench_args[@]}" "${extra_args[@]}"
}

# Use the same target inspection as Splash's offline launcher.
splash_draft() {
  (cd "$CACHE_DIR" &&
    "${profile[@]}" -D MODEL_DIR="$model_dir" -D DRAFT_DIR=/dev/null -D MMPROJ=/dev/null \
      -f "$PROFILES_DIR/run.sb" "$python" -I -B - "$root" "$target") <<'PYTHON'
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from install import local

try:
    with tempfile.TemporaryDirectory() as scratch, redirect_stdout(sys.stderr):
        _, target = local._inspect(
            Path(sys.argv[2]), mmproj=None, language_only=True, scratch=Path(scratch)
        )
except local.ModelError as error:
    sys.exit(str(error))
print(target.family.draft_repo)
PYTHON
}

# Append Seatbelt ancestor-metadata parameters for Splash's package root.
splash_package_params() {
  local pkg_root="$1"
  if [[ "$pkg_root" =~ ^/nix/store/[^/]+/libexec$ ]]; then
    profile+=(-D SPLASH_NIX_PACKAGE="${pkg_root%/libexec}")
  elif [[ "$pkg_root" =~ ^/opt/homebrew/Cellar/[^/]+/[^/]+/libexec$ ]]; then
    local brew_pkg="${pkg_root%/libexec}"
    profile+=(
      -D SPLASH_BREW_FORMULA="${brew_pkg%/*}"
      -D SPLASH_BREW_PACKAGE="$brew_pkg"
    )
  else
    die "unsupported Splash layout at $pkg_root (expected Nix store or Homebrew Cellar)"
  fi
}

# Set the executable paths and Seatbelt arguments for the launcher and probes.
splash_profile() {
  local bin lock=/dev/null
  bin="$(resolve_binary "${SPLASH:-}" splash SPLASH \
    "Install with 'brew install incoai/tap/splash', use 'nix develop .#splash', or set SPLASH.")"
  pkg_store_for "$bin" >/dev/null
  root="${bin%/bin/splash}/libexec"
  host="${tcp_host:-127.0.0.1}"
  [[ -f "$root/release.json" && -x "$root/engine/splash" && -f "$root/install/launcher.py" ]] ||
    die "expected a packaged Splash CLI at $root. Install with 'brew install incoai/tap/splash' or 'nix develop .#splash'."
  python="$(realpath "$root/python/bin/python3")"
  if [[ -n "$socket" ]]; then
    (LC_ALL=C; ((${#NET_TARGET} <= 103))) || die "socket path exceeds 103 bytes: $NET_TARGET"
    host="unix:$NET_TARGET"
    lock="$NET_TARGET.lock"
  fi

  local -a sbx_env
  CACHE_DIR="$CACHE_DIR/splash"
  export HOME="$CACHE_DIR" TMPDIR="$CACHE_DIR/tmp"
  mkdir -p "$TMPDIR"
  resolve_darwin_dirs
  resolve_stdio
  sandbox_env sbx_env HOME TMPDIR
  profile=("${sbx_env[@]}" "$SANDBOX_EXEC"
    -D COMMON_SB="$PROFILES_DIR/common.sb"
    -D SERVER_SB="$PROFILES_DIR/server.sb"
    -D NET_SB="$NET_SB"
    -D NET_TARGET="$NET_TARGET"
    -D SOCKET_LOCK="$lock"
    -D PKG_STORE="$root"
    -D HOME_DIR="$HOME_DIR"
    -D HOME_PARENT="$HOME_PARENT"
    -D STDOUT_PATH="$STDOUT_PATH"
    -D STDERR_PATH="$STDERR_PATH"
    -D DARWIN_USER_TEMP_DIR="$DARWIN_USER_TEMP_DIR"
    -D DARWIN_METAL_CACHE="$DARWIN_METAL_CACHE"
    -D DARWIN_METALFE_CACHE="$DARWIN_METALFE_CACHE"
    -D SPLASH_PYTHON="$python"
    -D SPLASH_ENGINE="$root/engine/splash"
    -D CACHE_DIR="$CACHE_DIR"
    -D TOOL_SB="$PROFILES_DIR/splash.sb"
    -D LOG_DIR="$(canon "$STATE_DIR")/logs"
  )
  splash_package_params "$root"
}

cmd_splash() {
  local root python host
  local -a profile
  splash_profile
  local target model_dir=/dev/null draft_dir=/dev/null projector=/dev/null id alias
  local -a args=(serve --help)
  if [[ -z "$want_help" ]]; then
    # Check the Mac before a large download. The launcher checks again at startup.
    (cd "$CACHE_DIR" &&
      "${profile[@]}" -D MODEL_DIR=/dev/null -D DRAFT_DIR=/dev/null -D MMPROJ=/dev/null \
        -f "$PROFILES_DIR/run.sb" "$root/engine/splash" device-check)
    if [[ ! -d "$MODEL" && ( -f "$MODEL" || "$MODEL" == *:* || "${MODEL,,}" == *-gguf ) ]]; then
      target="$(resolve_model "$MODEL")"
      target="$(realpath "$target")"
      model_dir="${target%/*}"
    elif [[ -d "$MODEL" && ! -f "$MODEL/config.json" && -n "$(cd -- "$MODEL" 2>/dev/null && find . -maxdepth 2 -name '*.gguf' -print -quit 2>/dev/null)" ]]; then
      die "pass a .gguf file (first shard for split models) or org/repo:QUANT, not a directory: $MODEL"
    else
      target="$(resolve_mlx_model "$MODEL")"
      model_dir="$target"
    fi
    id="${MODEL%%:*}"
    if [[ -e "$MODEL" ]]; then
      id="${target##*/}"
      id="${id//[^a-zA-Z0-9_]/_}"
      id="local/${id:0:96}"
    elif [[ "$MODEL" == *:* && "${MODEL#*:}" =~ ^[[:alnum:]][[:alnum:]_-]{0,63}$ ]]; then
      id="$MODEL"
    fi
    # Pi's openai-compatible/* selector matches one path component.
    alias="${id#*/}"
    alias="${alias//:/-}"
    if [[ -z "$draft" ]]; then
      draft="$(splash_draft)"
      # Only accept a repository ID from the sandbox.
      valid_hf_repo "$draft" && safe_rel_path "$draft" && [[ ! -d "$draft" ]] ||
        die "invalid Splash draft repository. Use --draft-model."
    fi
    draft_dir="$(resolve_mlx_model "$draft")"
    args=(serve --offline --allow-idle-sleep --model "$id" --model-dir "$target"
      --draft-model "$draft_dir" --host "$host" --port "$PORT"
      --served-model-name "$alias" --announce-served-name)
    if [[ "$ane" == --enable-ane ]]; then
      mkdir -p "$DARWIN_ANE_CACHE"
      profile+=(-D DARWIN_ANE_CACHE="$DARWIN_ANE_CACHE")
    else
      args+=(--disable-ane)
    fi
    if [[ -n "${MMPROJ:-}" ]]; then
      projector="$(resolve_model "$MMPROJ" mmproj)"
      projector="$(realpath "$projector")"
      args+=(--mmproj "$projector")
    fi
    args+=("${extra_args[@]}")
    info "model:" "$alias"
    info "draft:" "$draft_dir"
    if [[ -n "$socket" ]]; then info "socket:" "$NET_TARGET"; else info "address:" "$host:$PORT"; fi
  fi

  cd "$CACHE_DIR"
  exec "${profile[@]}" \
    -D MODEL_DIR="$model_dir" \
    -D DRAFT_DIR="$draft_dir" \
    -D MMPROJ="$projector" \
    -f "$PROFILES_DIR/run.sb" \
    "$python" -I -B -u "$root/install/launcher.py" "${args[@]}"
}

cmd_python_server() {
  # Resolve the shared MLX and Splash listener options before downloads.
  # MODEL is intentionally global: the flag overrides the env var.
  local -a extra_args=()
  local socket="" want_help="" host_arg="" tcp_host="" port_arg="" draft="" ane=""
  if [[ "$cmd" == splash && "${1:-}" == serve ]]; then shift; fi
  [[ $# -gt 0 || -n "${MODEL:-}" ]] || want_help=1
  while [[ $# -gt 0 ]]; do
    case "$cmd:$1" in
    splash:--model=* | splash:--draft-model=* | splash:--mmproj=*)
      set -- "${1%%=*}" "${1#*=}" "${@:2}"
      continue
      ;;
    splash:--model-dir | splash:--model-dir=*) die "use --model for local Splash weights" ;;
    splash:--enable-ane | splash:--disable-ane)
      [[ -z "$ane" || "$ane" == "$1" ]] || die "choose either --enable-ane or --disable-ane"
      ane="$1"
      shift
      ;;
    splash:--draft-model)
      need_arg "$@"
      draft="$2"
      shift 2
      ;;
    splash:--mmproj)
      need_arg "$@"
      MMPROJ="$2"
      shift 2
      ;;
    *:--model)
      need_arg "$@"
      MODEL="$2"
      shift 2
      ;;
    *:--socket)
      socket="$STATE_DIR/sockets/$cmd.sock"
      tcp_host=""
      shift
      ;;
    *:--host | *:--host=*)
      # Same as in cmd_llama: .sock means a unix socket, otherwise TCP.
      host_arg="${1#--host}"
      host_arg="${host_arg#=}"
      if [[ -n "$host_arg" ]]; then
        shift
      else
        need_arg "$@"
        host_arg="$2"
        shift 2
      fi
      if [[ "$host_arg" == *.sock ]]; then
        socket="$host_arg"
        tcp_host=""
      else
        tcp_host="$host_arg"
        socket=""
      fi
      ;;
    *:--port | *:--port=*)
      # Consumed rather than passed through, as in cmd_llama.
      port_arg="${1#--port}"
      port_arg="${port_arg#=}"
      if [[ -n "$port_arg" ]]; then
        shift
      else
        need_arg "$@"
        port_arg="$2"
        shift 2
      fi
      [[ "$port_arg" =~ ^[0-9]+$ ]] || die "not a port number: $port_arg"
      PORT="$port_arg"
      ;;
    *:-h | *:--help)
      # Recorded, not consumed: with a model this passes through to the
      # running server's --help; without one it selects help-only mode.
      want_help=1
      extra_args+=("$1")
      shift
      ;;
    *)
      extra_args+=("$1")
      shift
      ;;
    esac
  done
  if [[ "$cmd" == splash ]]; then
    [[ -n "${MODEL:-}" || -n "$want_help" ]] || die "use --model or set MODEL"
    socket="${socket#unix:}"
    select_net "$socket"
    cmd_splash
    return
  fi
  # Help without a model: run the server's own --help under the normal
  # sandbox with nothing to serve — MODEL_DIR becomes /dev/null, which the
  # profile can reference but which grants no file (the CA_FILE
  # convention). With a model, --help still resolves it first and passes
  # through, which the download-integrity e2e test relies on.
  local help_only=""
  if [[ -z "${MODEL:-}" ]]; then
    [[ -n "$want_help" ]] || die "no model specified — use --model or set MODEL env var"
    help_only=1
  fi
  # Before the download: a bad --host should not cost a full repo fetch.
  select_net "$socket"
  if [[ -z "$help_only" && -n "$socket" ]]; then
    local _cand_lm="" _cand_vlm="" _sock_ok=0
    _cand_lm="$(resolve_binary "${MLX_SERVER:-}" mlx_lm.server MLX_SERVER 2>/dev/null)" || _cand_lm=""
    _cand_vlm="$(resolve_binary "${MLX_VLM_SERVER:-}" mlx_vlm.server MLX_VLM_SERVER 2>/dev/null)" || _cand_vlm=""
    if [[ -n "$_cand_lm" ]] && mlx_supports_socket "$_cand_lm" mlx_lm; then _sock_ok=1; fi
    if [[ -n "$_cand_vlm" ]] && mlx_supports_socket "$_cand_vlm" mlx_vlm; then _sock_ok=1; fi
    if (( !_sock_ok )) && [[ -n "$_cand_lm" || -n "$_cand_vlm" ]]; then
      die "UNIX sockets (--socket / --host *.sock) require the Nix build of mlx-lm/mlx-vlm (use 'nix develop .#mlx-lm' or 'nix develop .#mlx-vlm')"
    fi
  fi

  local model_dir=/dev/null
  [[ -n "$help_only" ]] || model_dir="$(resolve_mlx_model "$MODEL")"

  TMPDIR="$TMPDIR/mlx-server"
  CACHE_DIR="$CACHE_DIR/mlx-server"
  mkdir -p "$CACHE_DIR" "$TMPDIR"
  export TMPDIR
  # Root ~-relative state (HF hub cache scans etc.) inside the writable
  # cache. The hub/ subdir must exist even when empty: /v1/models scans it
  # and 500s (CacheNotFound) when it's missing.
  export HOME="$CACHE_DIR/mlx-home"
  export HF_HOME="$HOME/huggingface"
  # Emptied before seeding: /v1/models lists whatever is in this cache, and
  # the sandbox grants MODEL_DIR for the served model alone. Anything else
  # listed is a model a client can ask for and the server may not open.
  rm -rf "$HF_HOME/hub"
  mkdir -p "$HF_HOME/hub"
  # The model is fully local and the sandbox denies outbound network anyway;
  # keep huggingface_hub from even trying.
  export HF_HUB_OFFLINE=1
  # Do not load Python modules from the writable server home.
  export PYTHONNOUSERSITE=1

  # Serve by repo id when the spec is an HF repo: the seeded cache entry
  # lets both servers resolve that id offline and list it on /v1/models, so
  # clients can auto-discover the model and address it by name. A local
  # directory spec has no repo id and is served by path instead.
  local serve_ref="$model_dir"
  if [[ -z "$help_only" && ! -d "$MODEL" ]]; then
    seed_hf_cache "$MODEL" "$model_dir"
    serve_ref="$MODEL"
  fi

  # A config.json carrying a vision tower marks a VLM. mlx_lm.server is
  # text-only, so those go to mlx-vlm's OpenAI-compatible server instead.
  # Unlike llama.cpp there is no separate projector file: the full-repo
  # download above already includes the vision weights. Either way the wire
  # model id must equal what the server was started with (the servers key
  # their model cache on that string).
  # model_id is what clients must send in the OpenAI `model` field — the
  # servers key their model cache on that string. Reported below rather than
  # recorded: /v1/models serves it to clients that discover.
  local mlx_server mlx_pkg="mlx_lm" model_id="$serve_ref"
  if [[ -n "$help_only" ]]; then
    # No config.json to inspect: show the text server's help. (Vision
    # models are served by mlx_vlm.server, whose flags differ.)
    mlx_server="$(resolve_binary "${MLX_SERVER:-}" mlx_lm.server MLX_SERVER \
      "Install with 'brew install mlx-lm', use 'nix develop .#mlx-lm', or set MLX_SERVER.")"
  elif grep -q '"vision_config"' "$model_dir/config.json"; then
    mlx_pkg="mlx_vlm"
    mlx_server="$(resolve_binary "${MLX_VLM_SERVER:-}" mlx_vlm.server MLX_VLM_SERVER \
      "MLX vision models require mlx_vlm.server (use 'nix develop .#mlx-vlm' or set MLX_VLM_SERVER).")"
  else
    mlx_server="$(resolve_binary "${MLX_SERVER:-}" mlx_lm.server MLX_SERVER \
      "Install with 'brew install mlx-lm', use 'nix develop .#mlx-lm', or set MLX_SERVER.")"
    # mlx_lm.server only maps the literal "default_model" to its --model
    # when that is a path (a repo id resolves through the seeded cache).
    [[ "$serve_ref" == "$model_dir" ]] && model_id="default_model"
  fi
  if [[ -z "$help_only" && -n "$socket" ]] && ! mlx_supports_socket "$mlx_server" "$mlx_pkg"; then
    die "UNIX sockets (--socket / --host *.sock) require the Nix build of ${mlx_pkg//_/-} (use 'nix develop .#${mlx_pkg//_/-}')"
  fi

  local pkg_store
  pkg_store="$(pkg_store_for "$mlx_server")"
  resolve_ca_file
  resolve_darwin_dirs
  resolve_stdio
  resolve_mlx_exec "$mlx_server"

  local -a server_args=()
  if [[ -n "$help_only" ]]; then
    server_args=(--help)
    extra_args=()
  else
    printf 'Starting sandboxed %s:\n' "${mlx_server##*/}"
    info "binary:" "$mlx_server"
    info "model:" "$serve_ref"
    info "model id:" "$model_id"
    if [[ -n "$socket" ]]; then
      info "socket:" "$NET_TARGET"
    else
      info "port:" "$PORT"
    fi
    info "extra:" "${extra_args[*]:-none}"
    printf '\n'

    # Unless the caller picked a TCP address, pin mlx_vlm.server to
    # loopback (it defaults to 0.0.0.0; mlx_lm.server already defaults to
    # 127.0.0.1). Both patched servers adopt llama-server's convention of
    # a UNIX socket when --host ends in .sock.
    # Extra args come last so they can override.
    server_args=(--model "$serve_ref" --port "$PORT")
    if [[ -n "$socket" ]]; then
      server_args+=(--host "$NET_TARGET")
    else
      server_args+=(--host "${tcp_host:-127.0.0.1}")
    fi
  fi

  cd "$CACHE_DIR"

  # NIX_SSL_CERT_FILE: nixpkgs' certifi opens it verbatim (see
  # resolve_ca_file); the profile grants read on exactly that path.
  local -a sbx_env
  sandbox_env sbx_env HOME TMPDIR HF_HOME HF_HUB_OFFLINE PYTHONNOUSERSITE NIX_SSL_CERT_FILE
  exec "${sbx_env[@]}" "$SANDBOX_EXEC" \
    -D COMMON_SB="$PROFILES_DIR/common.sb" \
    -D SERVER_SB="$PROFILES_DIR/server.sb" \
    -D NET_SB="$NET_SB" \
    -D NET_TARGET="$NET_TARGET" \
    -D PKG_STORE="$pkg_store" \
    -D HOME_DIR="$HOME_DIR" \
    -D HOME_PARENT="$HOME_PARENT" \
    -D STDOUT_PATH="$STDOUT_PATH" \
    -D STDERR_PATH="$STDERR_PATH" \
    -D DARWIN_USER_TEMP_DIR="$DARWIN_USER_TEMP_DIR" \
    -D DARWIN_METAL_CACHE="$DARWIN_METAL_CACHE" \
    -D DARWIN_METALFE_CACHE="$DARWIN_METALFE_CACHE" \
    -D CA_FILE="$CA_FILE" \
    -D MLX_SERVER="$mlx_server" \
    -D MLX_INTERP="$MLX_INTERP" \
    -D MLX_WRAPPED="$MLX_WRAPPED" \
    -D MLX_WRAPPED_INTERP="$MLX_WRAPPED_INTERP" \
    -D MODEL_DIR="$model_dir" \
    -D CACHE_DIR="$CACHE_DIR" \
    -D TMPDIR="$TMPDIR" \
    -D TOOL_SB="$PROFILES_DIR/mlx-server.sb" \
    -D LOG_DIR="$(canon "$STATE_DIR")/logs" \
    -f "$PROFILES_DIR/run.sb" \
    "$mlx_server" "${server_args[@]}" "${extra_args[@]}"
}

# ── Main ──────────────────────────────────────────────────
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ -x "$SANDBOX_EXEC" ]] ||
  die "$SANDBOX_EXEC not found or not executable — seatbelt is required"
[[ $# -ge 1 ]] || usage

# Only pipes cross into seatbelt; resolve_stdio grants no log file paths.
log_enabled=0
if [[ "$1" == --log ]]; then
  log_enabled=1
  shift
fi
[[ $# -ge 1 ]] || usage
cmd="$1"
shift
case "$cmd" in
llama-server | llama-bench | mlx-server | splash)
  private_state_dir
  if ((log_enabled)); then start_logging "$cmd"; fi
  ;;
esac
case "$cmd" in
llama-server) cmd_llama "$@" ;;
llama-bench) cmd_bench "$@" ;;
mlx-server | splash) cmd_python_server "$@" ;;
-h | --help | help) usage ;;
*) die "unknown command: $cmd" ;;
esac
