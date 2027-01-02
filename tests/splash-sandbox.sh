#!/usr/bin/env bash
# Test the Splash profile with its packaged Python and no model weights.
set -euo pipefail
ROOT="$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=sandbox.sh
. "$ROOT/sandbox.sh"

if output=$("$ROOT/sandbox.sh" splash --enable-ane --disable-ane --help 2>&1); then
  die "conflicting ANE flags returned success"
fi
[[ "$output" == *"choose either --enable-ane or --disable-ane"* ]] || die "$output"

socket=""
tcp_host=""
select_net ""
splash_profile
scratch="$(mktemp -d "$DARWIN_ANE_CACHE.test.XXXXXX")"
trap 'rmdir "$scratch"' EXIT
cd "$CACHE_DIR"

other_store=""
if [[ "$root" == /nix/* && -e /opt/homebrew ]]; then
  other_store="/opt/homebrew"
elif [[ "$root" == /opt/homebrew/* && -e /nix ]]; then
  other_store="/nix"
fi

for mode in off on; do
  if [[ "$mode" == on ]]; then
    profile+=(-D DARWIN_ANE_CACHE="$scratch")
  fi
  "${profile[@]}" -D MODEL_DIR=/dev/null -D DRAFT_DIR=/dev/null -D MMPROJ=/dev/null \
    -f "$PROFILES_DIR/run.sb" "$python" -I -B - "$root" "$scratch" "$mode" "$other_store" <<'PY'
import errno
import socket
import subprocess
import sys
from pathlib import Path

root, cache = map(Path, sys.argv[1:3])
assert (root / "engine/splash").resolve(strict=True).is_file()

def blocked(action):
    try:
        action()
    except PermissionError:
        return
    raise AssertionError(f"Unexpected access from {action}")

def write_cache():
    temp = cache / "test.partial"
    temp.write_bytes(b"test")
    path = temp.rename(cache / "test")
    assert path.read_bytes() == b"test"
    path.unlink()

if sys.argv[3] == "on":
    write_cache()
else:
    blocked(write_cache)
blocked(lambda: next(cache.parent.iterdir(), None))
blocked(lambda: subprocess.run(["/usr/bin/true"], check=True))
# Ensure Nix and Homebrew ancestor grants stay mutually exclusive.
if sys.argv[4]:
    blocked(lambda: Path(sys.argv[4]).stat())
with socket.socket() as sock:
    assert sock.connect_ex(("127.0.0.1", 1)) in (errno.EPERM, errno.EACCES)
PY
done
