"""Check that filelock imports without a temporary directory or a hard link."""

import sys


def deny_probe(event, _args):
    if event in ("tempfile.mkdtemp", "os.link"):
        raise RuntimeError(f"filelock import attempted {event}")


sys.addaudithook(deny_probe)
from filelock import StrictSoftFileLock  # noqa: E402, F401
