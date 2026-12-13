#!/usr/bin/env python3
"""Two independent patches to Mnemosyne's mnemosyne/core/embeddings.py, and a third
to mnemosyne/__init__.py.

1. Lets Mnemosyne send the tenant key to the bots' proxy on 127.0.0.1 or 10.77.0.1.
Mnemosyne 4 refuses any credentialed embedding call that is not https, loopback
included, and has no setting for it: recall silently drops to keyword-only and new
rows get no vectors. Bots reach the proxy only on loopback or on the bots' gateway
10.77.0.1, a host address that never leaves the machine (nftables), so https is
not an option. Run after every `uv sync` of a hermes install; safe to rerun, and
an install patched by an older version (loopback only, or the wording that named
druzhok, which a bot on its own root must not read) is moved to this one in place.

2. Imports fastembed only when something uses it. Upstream imports it at the top of
embeddings.py, which pulls in onnxruntime, tokenizers and huggingface_hub (~56 MB per
bot) although bots embed through the API and never call it. The name TextEmbedding
stays readable (a module __getattr__ imports fastembed on first access, None if that
fails), and the availability checks ask importlib.util.find_spec instead of importing.
Local (fastembed) mode still works for whoever runs it.

Both are applied in one write, or nothing is written: if either upstream text changed
the script stops. --verify fails only when patch 1 is missing (rollback trees patched
before patch 2 still pass) and prints a second line `lazy fastembed: yes|no`.

3. Never imports mcp just to see whether it is installed. mnemosyne/__init__.py does
`import mcp` at import time only to list run_mcp_server, which bots never run; that
loads the whole mcp package (~17 MB per bot, the last thing that still did once the
hosting service's tools moved to the cleohub plugin). It asks importlib.util.find_spec
instead; run_mcp_server is listed exactly as before when mcp is installed. Checked and
written after patches 1 and 2, on its own file; skipped (no line printed) when the
install has no mnemosyne/__init__.py. --verify prints `lazy mcp: yes|no`, never fails on it.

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


# Patch 2. Upstream's top-level import and the two checks built on it.
LAZY_OLD = '''try:
    from fastembed import TextEmbedding
except Exception:
    TextEmbedding = None

def _is_fastembed_available() -> bool:
    """Check if fastembed is available. Evaluates lazily, so a correct
    sys.path ordering at call time won't be shadowed by an early import."""
    return np is not None and TextEmbedding is not None
'''
# Its own mark: not one of MARKS, so the https patch keeps counting exactly one.
LAZY_MARK = "# Lazy fastembed:"
LAZY_NEW = LAZY_MARK + ''' imported on first use of TextEmbedding, not with this
# module: it pulls in onnxruntime and tokenizers, which API embeddings never use.
_TEXT_EMBEDDING_UNSET = object()


def _text_embedding():
    """fastembed's TextEmbedding, imported once on first call; None if that fails."""
    cls = globals().get("TextEmbedding", _TEXT_EMBEDDING_UNSET)
    if cls is _TEXT_EMBEDDING_UNSET:
        try:
            from fastembed import TextEmbedding as cls
        except Exception:
            cls = None
        globals()["TextEmbedding"] = cls
    return cls


def __getattr__(name):
    if name == "TextEmbedding":
        return _text_embedding()
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")


def _is_fastembed_available() -> bool:
    """Check if fastembed is available without importing it. Once it has been
    imported (or failed to), that outcome is the answer."""
    if np is None:
        return False
    cls = globals().get("TextEmbedding", _TEXT_EMBEDDING_UNSET)
    if cls is not _TEXT_EMBEDDING_UNSET:
        return cls is not None
    import importlib.util
    try:
        return importlib.util.find_spec("fastembed") is not None
    except (ImportError, ValueError):
        return False
'''
# _get_model's gate: find_spec cannot see a fastembed whose import fails, so
# the gate also imports it, as upstream's top-level import did (None = no model).
LAZY_GATE_OLD = '''    if not _is_fastembed_available():
        return None
'''
LAZY_GATE_NEW = '''    if not _is_fastembed_available() or _text_embedding() is None:
        return None
'''
# _get_model reads the bare global, which a module __getattr__ does not serve.
LAZY_CALL_OLD = '''                _embedding_model = TextEmbedding(
'''
LAZY_CALL_NEW = '''                _embedding_model = _text_embedding()(
'''
LAZY_PAIRS = ((LAZY_OLD, LAZY_NEW), (LAZY_GATE_OLD, LAZY_GATE_NEW), (LAZY_CALL_OLD, LAZY_CALL_NEW))


def lazy_state(source):
    """'yes' (patched once), 'no' (upstream as expected), or None (anything else)."""
    n = source.count(LAZY_MARK)
    if n == 1 and all(source.count(new) == 1 and old not in source for old, new in LAZY_PAIRS):
        return "yes"
    if n == 0 and all(source.count(old) == 1 for old, _ in LAZY_PAIRS):
        return "no"
    return None


MCP_OLD = '''try:
    import mcp  # noqa: F401

    _lazy_exports["run_mcp_server"] = (".mcp_server", "run_mcp_server")
    __all__.append("run_mcp_server")
except ImportError:
    pass  # MCP is optional \u2014 core works without it
'''
MCP_MARK = "# Lazy mcp:"
MCP_NEW = MCP_MARK + ''' asks whether the package is installed instead of importing it
# (the whole SDK, for a name bots never use).
import importlib.util as _mcp_importlib_util

if _mcp_importlib_util.find_spec("mcp") is not None:
    _lazy_exports["run_mcp_server"] = (".mcp_server", "run_mcp_server")
    __all__.append("run_mcp_server")
'''


def mcp_state(source):
    """'yes' (patched once), 'no' (upstream as expected), or None (anything else)."""
    if source.count(MCP_MARK) == 1 and source.count(MCP_NEW) == 1 and MCP_OLD not in source:
        return "yes"
    if MCP_MARK not in source and source.count(MCP_OLD) == 1:
        return "no"
    return None


def patch_mcp(path, verify=False):
    """Patch 3 on mnemosyne/__init__.py next to embeddings.py's package; prints its line."""
    if not os.path.isfile(path):
        return
    with open(path, encoding="utf-8") as f:
        source = f.read()
    state = mcp_state(source)
    if verify:
        print("lazy mcp: " + ("yes" if state == "yes" else "no"))
        return
    if state == "yes":
        print("lazy mcp: already patched")
        return
    if state is None:
        sys.exit("the mcp import in mnemosyne/__init__.py changed upstream: read it and update this patch")
    with open(path, "w", encoding="utf-8") as f:
        f.write(source.replace(MCP_OLD, MCP_NEW))
    print("lazy mcp: patched")
    py_compile.compile(path, doraise=True)


def patch_https(source):
    """(new source, message), or exit when the upstream check changed."""
    if NEW in source and marks(source) == 1:
        return source, "already patched"
    if marks(source) == 1 and source.count(NAMED) == 1:
        return source.replace(NAMED, NEW), "patched (was the old wording)"
    if marks(source) == 1 and source.count(PREV) == 1:
        return source.replace(PREV, NEW), "patched (was loopback only)"
    if marks(source) == 0 and source.count(OLD) == 1:
        return source.replace(OLD, NEW), "patched"
    sys.exit("the check changed upstream: read it and update this patch")


def patch_lazy(source):
    """(new source, message), or exit when the fastembed import changed upstream."""
    state = lazy_state(source)
    if state == "yes":
        return source, "lazy fastembed: already patched"
    if state == "no":
        for old, new in LAZY_PAIRS:
            source = source.replace(old, new)
        return source, "lazy fastembed: patched"
    sys.exit("the fastembed import changed upstream: read it and update this patch")


def main(install, verify=False):
    found = glob.glob(os.path.join(
        install, ".venv/lib/python*/site-packages/mnemosyne/core/embeddings.py"))
    if len(found) != 1:
        sys.exit(f"expected one embeddings.py below {install}, found {len(found)}")
    path = found[0]
    init_path = os.path.join(os.path.dirname(os.path.dirname(path)), "__init__.py")
    with open(path, encoding="utf-8") as f:
        source = f.read()
    if verify:
        # NAMED counts: a tree rolled back to a release patched before the
        # rename still has embeddings that work.
        if (NEW not in source and NAMED not in source) or marks(source) != 1:
            sys.exit(f"{path} is not patched, or patched twice: run ops/patch-mnemosyne.py")
        print("patched")
        # Not a failure: a tree from before patch 2 still works, only heavier.
        print("lazy fastembed: " + ("yes" if lazy_state(source) == "yes" else "no"))
        patch_mcp(init_path, verify=True)
        return
    # Both checked before anything is written: never half a patch.
    patched, https_msg = patch_https(source)
    patched, lazy_msg = patch_lazy(patched)
    if patched != source:
        with open(path, "w", encoding="utf-8") as f:
            f.write(patched)
    print(https_msg)
    print(lazy_msg)
    # Bots cannot write __pycache__.
    py_compile.compile(path, doraise=True)
    patch_mcp(init_path)


if __name__ == "__main__":
    main(sys.argv[-1], verify="--verify" in sys.argv[1:-1])
