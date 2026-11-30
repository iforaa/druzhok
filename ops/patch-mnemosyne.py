#!/usr/bin/env python3
"""Lets Mnemosyne send the tenant key to the bots' proxy on 127.0.0.1 or 10.77.0.1.

Mnemosyne 4 refuses any credentialed embedding call that is not https, loopback
included, and has no setting for it: recall silently drops to keyword-only and new
rows get no vectors. Bots reach the proxy only on loopback or on the bots' gateway
10.77.0.1, a host address that never leaves the machine (nftables), so https is
not an option. Run after every `uv sync` of a hermes install; safe to rerun, and
an install patched by an older version (loopback only, or the wording that named
druzhok, which a bot on its own root must not read) is moved to this one in place.

usage: patch-mnemosyne.py [--verify] <hermes install dir>
"""
import glob
import os
import py_compile
import sys

OLD = '''    return bool(_OPENAI_API_KEY) and not base_url.startswith("https://")
'''
# The loopback-only patch, before bots had their own network namespace.
PREV = '''    # Druzhok: loopback never leaves the machine (ops/patch-mnemosyne.py).
    from urllib.parse import urlsplit
    if urlsplit(base_url).hostname in ("127.0.0.1", "localhost", "::1"):
        return False
    return bool(_OPENAI_API_KEY) and not base_url.startswith("https://")
'''
# The gateway patch as it was first written, naming druzhok. It works, but a
# bot can read hermes's code (gVisor phase 2): upgraded in place to NEW.
NAMED = '''    # Druzhok: loopback and the bots' gateway never leave the machine (ops/patch-mnemosyne.py).
    from urllib.parse import urlsplit
    if urlsplit(base_url).hostname in ("127.0.0.1", "localhost", "::1", "10.77.0.1"):
        return False
    return bool(_OPENAI_API_KEY) and not base_url.startswith("https://")
'''
NEW = '''    # Bots' proxy: loopback and the bots' gateway never leave the machine.
    from urllib.parse import urlsplit
    if urlsplit(base_url).hostname in ("127.0.0.1", "localhost", "::1", "10.77.0.1"):
        return False
    return bool(_OPENAI_API_KEY) and not base_url.startswith("https://")
'''
# Every patch this script ever wrote starts with one of these.
MARKS = ("    # Druzhok:", "    # Bots' proxy:")


def marks(source):
    return sum(source.count(m) for m in MARKS)


def main(install, verify=False):
    found = glob.glob(os.path.join(
        install, ".venv/lib/python*/site-packages/mnemosyne/core/embeddings.py"))
    if len(found) != 1:
        sys.exit(f"expected one embeddings.py below {install}, found {len(found)}")
    path = found[0]
    with open(path, encoding="utf-8") as f:
        source = f.read()
    if verify:
        # NAMED counts: a tree rolled back to a release patched before the
        # rename still has embeddings that work.
        if (NEW not in source and NAMED not in source) or marks(source) != 1:
            sys.exit(f"{path} is not patched, or patched twice: run ops/patch-mnemosyne.py")
        print("patched")
        return
    if NEW in source and marks(source) == 1:
        print("already patched")
    elif marks(source) == 1 and source.count(NAMED) == 1:
        with open(path, "w", encoding="utf-8") as f:
            f.write(source.replace(NAMED, NEW))
        print("patched (was the old wording)")
    elif marks(source) == 1 and source.count(PREV) == 1:
        with open(path, "w", encoding="utf-8") as f:
            f.write(source.replace(PREV, NEW))
        print("patched (was loopback only)")
    elif marks(source) == 0 and source.count(OLD) == 1:
        with open(path, "w", encoding="utf-8") as f:
            f.write(source.replace(OLD, NEW))
        print("patched")
    else:
        sys.exit("the check changed upstream: read it and update this patch")
    # Bots cannot write __pycache__.
    py_compile.compile(path, doraise=True)


if __name__ == "__main__":
    main(sys.argv[-1], verify="--verify" in sys.argv[1:-1])
