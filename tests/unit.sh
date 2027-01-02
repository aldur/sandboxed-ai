#!/usr/bin/env bash
# Portable unit checks for sandbox.sh helpers (runs on Linux and macOS).
set -euo pipefail
ROOT="$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)"
# The kernel splits the interpreter path at whitespace in the test shebangs.
tmp=${TMPDIR:-/tmp}
[[ "$tmp" != *[[:space:]]* ]] || tmp=/tmp
work="$(mktemp -d "$tmp/sandboxed-ai-unit.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=sandbox.sh
. "$ROOT/sandbox.sh"

assert_eq() {
  local expected="$1" got="$2" label="$3"
  [[ "$expected" == "$got" ]] || die "$label: expected '$expected', got '$got'"
}

# ── TCP ports ────────────────────────────────────────────
for port in 1 08 65535; do
  set_port "$port"
  assert_eq "$((10#$port))" "$PORT" "TCP port"
done
for port in '' 0 -1 65536 18446744073709551617 8x; do
  if (set_port "$port") 2>/dev/null; then
    die "accepted invalid port: $port"
  fi
done

# ── Download paths ───────────────────────────────────────
valid_hf_repo 'org-name/model.v2' || die 'valid repo rejected'
safe_rel_path 'quant/model file.gguf' || die 'valid filename rejected'
for repo in ../model org/.. ./model org/.; do
  ! valid_hf_repo "$repo" || die "accepted invalid repo: $repo"
done
for file in ../file a/../file ./file a/./file a//file a/ /file $'a\nb'; do
  ! safe_rel_path "$file" || die "accepted invalid filename: $file"
done

# ── pkg_store_for ─────────────────────────────────────────
assert_eq "/nix" "$(pkg_store_for /nix/store/abc-llama/bin/llama-server)" "pkg_store_for nix"
assert_eq "/opt/homebrew" "$(pkg_store_for /opt/homebrew/Cellar/splash/1.9.3/bin/splash)" "pkg_store_for brew"
if (pkg_store_for /usr/local/bin/splash) >/dev/null 2>&1; then
  die "pkg_store_for accepted unrecognized prefix"
fi

# ── splash_package_params ─────────────────────────────────
profile=()
splash_package_params "/nix/store/abc123-splash-1.9.2/libexec"
assert_eq "-D SPLASH_NIX_PACKAGE=/nix/store/abc123-splash-1.9.2" "${profile[*]}" "splash nix params"

profile=()
splash_package_params "/opt/homebrew/Cellar/splash/1.9.3/libexec"
assert_eq \
  "-D SPLASH_BREW_FORMULA=/opt/homebrew/Cellar/splash -D SPLASH_BREW_PACKAGE=/opt/homebrew/Cellar/splash/1.9.3" \
  "${profile[*]}" \
  "splash homebrew params"

profile=()
if (splash_package_params "/opt/homebrew/Cellar/a/b/c/libexec") >/dev/null 2>&1; then
  die "splash_package_params accepted unexpected Homebrew depth"
fi

# ── mlx_supports_socket ───────────────────────────────────
patched_mlx="$work/patched-mlx"
stock_mlx="$work/stock-mlx"
mkdir -p "$patched_mlx/bin" "$patched_mlx/lib/python3.13/site-packages/mlx_lm"
mkdir -p "$stock_mlx/bin" "$stock_mlx/lib/python3.13/site-packages/mlx_lm"
printf '#!/bin/sh\n' >"$patched_mlx/bin/mlx_lm.server"
printf '#!/bin/sh\n' >"$stock_mlx/bin/mlx_lm.server"
printf 'if host.endswith(".sock"):\n    pass\n' >"$patched_mlx/lib/python3.13/site-packages/mlx_lm/server.py"
printf 'server_address = (host, port)\n' >"$stock_mlx/lib/python3.13/site-packages/mlx_lm/server.py"
mlx_supports_socket "$patched_mlx/bin/mlx_lm.server" mlx_lm || die "patched mlx should support sockets"
! mlx_supports_socket "$stock_mlx/bin/mlx_lm.server" mlx_lm || die "stock mlx should not claim socket support"

# ── resolve_model rejects local directories clearly ───────
gguf_dir="$work/models/unsloth/Qwen4-35B-A3B-GGUF/UD-IQ4_XS"
mkdir -p "$gguf_dir"
printf 'GGUF' >"$gguf_dir/model-00001-of-00002.gguf"
out="$(resolve_model "$gguf_dir" 2>&1)" && die "resolve_model unexpectedly succeeded for a directory"
[[ "$out" == *"pass a .gguf file (first shard for split models) or org/repo:QUANT"* ]] ||
  die "unexpected resolve_model error: $out"

# ── resolve_mlx_exec: Nix wrapper chain ───────────────────
nix_bin="$work/nix/bin"
mkdir -p "$nix_bin"
printf '#!/bin/sh\n' >"$nix_bin/bash"
printf '#!/bin/sh\n' >"$nix_bin/python3.13"
printf '#!%s/bash\n' "$nix_bin" >"$nix_bin/mlx_lm.server"
printf '#!%s/python3.13\n' "$nix_bin" >"$nix_bin/.mlx_lm.server-wrapped"
chmod +x "$nix_bin/bash" "$nix_bin/python3.13" "$nix_bin/mlx_lm.server" "$nix_bin/.mlx_lm.server-wrapped"

resolve_mlx_exec "$nix_bin/mlx_lm.server"
assert_eq "$(realpath "$nix_bin/bash")" "$MLX_INTERP" "nix MLX_INTERP"
assert_eq "$nix_bin/.mlx_lm.server-wrapped" "$MLX_WRAPPED" "nix MLX_WRAPPED"
assert_eq "$(realpath "$nix_bin/python3.13")" "$MLX_WRAPPED_INTERP" "nix MLX_WRAPPED_INTERP"

# ── resolve_mlx_exec: Homebrew Framework Python ───────────
fw_root="$work/brew/Frameworks/Python.framework/Versions/3.13"
mkdir -p "$fw_root/bin" "$fw_root/Resources/Python.app/Contents/MacOS" "$work/brew/venv/bin"
printf '#!/bin/sh\n' >"$fw_root/bin/python3.13"
printf '#!/bin/sh\n' >"$fw_root/Resources/Python.app/Contents/MacOS/Python"
chmod +x "$fw_root/bin/python3.13" "$fw_root/Resources/Python.app/Contents/MacOS/Python"
ln -s "$fw_root/bin/python3.13" "$work/brew/venv/bin/python"
printf '#!%s/brew/venv/bin/python\n' "$work" >"$work/brew/venv/bin/mlx_lm.server"
chmod +x "$work/brew/venv/bin/mlx_lm.server"

resolve_mlx_exec "$work/brew/venv/bin/mlx_lm.server"
assert_eq "$(realpath "$fw_root/bin/python3.13")" "$MLX_INTERP" "brew MLX_INTERP"
assert_eq "/dev/null" "$MLX_WRAPPED" "brew MLX_WRAPPED"
assert_eq "$(realpath "$fw_root/Resources/Python.app/Contents/MacOS/Python")" "$MLX_WRAPPED_INTERP" "brew MLX_WRAPPED_INTERP"

# ── cmd_splash rejects local GGUF directories clearly ─────
for bad_dir in "$gguf_dir" "${gguf_dir%/*}"; do
  out="$(
    splash_profile() {
      root="$work/mock-splash"
      python="/bin/true"
      host="127.0.0.1"
      profile=(true)
    }
    want_help=""
    MODEL="$bad_dir"
    cmd_splash 2>&1
  )" && die "cmd_splash unexpectedly succeeded for GGUF dir: $bad_dir"
  [[ "$out" == *"pass a .gguf file (first shard for split models) or org/repo:QUANT"* ]] ||
    die "unexpected error for $bad_dir: $out"
done

# ── abspath resolves symlinked files ──────────────────────
ln -s "$gguf_dir/model-00001-of-00002.gguf" "$work/linked.gguf"
assert_eq "$(realpath "$gguf_dir/model-00001-of-00002.gguf")" "$(abspath "$work/linked.gguf")" "abspath resolves file symlink"

# ── resolve_hf_file rejects local directories clearly ─────
out="$(resolve_hf_file "$gguf_dir" '\.jinja' 'chat template' 2>&1)" && die "resolve_hf_file accepted a directory"
[[ "$out" == *"chat template must be a file or org/repo:file, not a directory"* ]] ||
  die "unexpected resolve_hf_file error: $out"

# ── mlx-server --socket fails before download on stock mlx-lm ──
chmod +x "$stock_mlx/bin/mlx_lm.server"
# Source the helpers without the macOS entry point. A separate shell keeps errexit active.
check_mlx_socket() {
  MLX_SERVER="$1" MLX_VLM_SERVER="$work/missing" "$BASH" -c '
    source "$1/sandbox.sh"
    cmd=mlx-server
    select_net() { :; }
    resolve_mlx_model() { die "should not download before socket check"; }
    cmd_python_server --socket --model org/repo
  ' bash "$ROOT" 2>&1
}
out="$(check_mlx_socket "$work/missing")" && die "mlx-server --socket succeeded without a server"
[[ "$out" == *"neither mlx_lm.server nor mlx_vlm.server"* ]] || die "unexpected missing server error: $out"
out="$(check_mlx_socket "$stock_mlx/bin/mlx_lm.server")" &&
  die "mlx-server --socket unexpectedly succeeded with stock mlx-lm"
[[ "$out" == *"require the Nix build of mlx-lm"* ]] ||
  die "unexpected mlx-server --socket error: $out"

# ── MODELS_DIR resolves symlinks ──────────────────────────
real_models="$work/real-models"
mkdir -p "$real_models"
ln -s "$real_models" "$work/link-models"
resolved_models="$(SANDBOXED_AI_MODELS="$work/link-models" bash -c '. "$1"; printf "%s" "$MODELS_DIR"' _ "$ROOT/sandbox.sh")"
assert_eq "$(realpath "$real_models")" "$resolved_models" "MODELS_DIR resolves symlink"

printf 'Unit checks passed.\n'
