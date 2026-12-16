#!/usr/bin/env python3
"""Independent patches to Mnemosyne: 1, 2 and 5 to mnemosyne/core/embeddings.py, 3 to
mnemosyne/__init__.py and 4 and 6 to mnemosyne_hermes/__init__.py.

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

Both (and patch 5) are applied in one write, or nothing is written: if any upstream text
changed the script stops. --verify fails only when patch 1 is missing (rollback trees patched
before patch 2 still pass) and prints a second line `lazy fastembed: yes|no`.

3. Never imports mcp just to see whether it is installed. mnemosyne/__init__.py does
`import mcp` at import time only to list run_mcp_server, which bots never run; that
loads the whole mcp package (~17 MB per bot, the last thing that still did once the
hosting service's tools moved to the cleohub plugin). It asks importlib.util.find_spec
instead; run_mcp_server is listed exactly as before when mcp is installed. Checked and
written after patches 1 and 2, on its own file; skipped (no line printed) when the
install has no mnemosyne/__init__.py. --verify prints `lazy mcp: yes|no`, never fails on it.

4. Registers the provider's tools once, not on every agent build. Each build loads the
memory provider through Hermes's memory collector, and mnemosyne_hermes's register()
then registers all its tools (~42) into Hermes's global tool registry: every one bumps
the registry's generation, which is part of the cached agent's signature, so the next
message builds the agent again, for ever. Mnemosyne assumes the collector drops those
registrations; Hermes forwards them. The agent already gets the provider's tools through
the memory manager, so register() now returns before its tool loop when ctx is that
collector (the only ctx that keeps the registered provider as `.provider`); the
standalone plugin path registers them as before. A side effect: tool_search no longer
lists the ~42 Mnemosyne tools that bots were never allowed. Checked and written last, on
its own file; skipped (no line printed) when the install has no mnemosyne_hermes. --verify
prints `provider tools once: yes|no` from what the tree does, not from its text: the
tree's own python, in a throwaway HERMES_HOME, loads the mnemosyne provider twice through
Hermes's loader and says yes only when the second load left the registry's generation
alone. Never fails on it.

5. Reads the embedding key per call, from the current profile when one Hermes process
serves several (profile multiplexing). Upstream reads it once at import, so every
profile's embeddings would go out under the process's key, and the query cache, keyed on
the text, would hand one profile another's vector. _key() returns the import-time key
when multiplexing is off (one bot per process, as today, Mnemosyne's own CLI included) or
Hermes is not importable: such a process gets exactly today's key. Under multiplexing it asks Hermes's
get_secret for MNEMOSYNE_EMBEDDING_API_KEY, then OPENAI_API_KEY, else ""; with no profile
bound (UnscopedSecretError) "", so no credentialed call and keyword recall. Never the
process key there, nor _cfg, which falls back to os.environ. Every read of the key goes
through it but patch 1's line, which only asks whether a key exists for a non-https URL
(the same answer for every bot: same proxy, all with keys) and which patch 1's rerun and
--verify match byte for byte. The query cache also takes a short hash of the key (never
the key). Checked with patches 1 and 2, in the same single write; refused when any read
of the key changed or a new one appeared. --verify prints `scoped key: yes|no` from what
the tree does: the tree's python, in a throwaway HERMES_HOME with
MNEMOSYNE_EMBEDDING_API_KEY=host, must give `host` with multiplexing off, "" with it on
and no profile bound, and the profile's own key inside a profile bound as the gateway
binds one. Never fails on it.

6. Gives one chat one session scope whichever Hermes profile serves it. The provider keys
session-scope memories by Hermes's gateway session key, whose second part is the profile:
agent:main:telegram:dm:<id> in a one-profile process, agent:<name>:... when one process
serves several. Recall finds a session-scope memory only under the key it was saved with,
so a bot moved between the two would lose sight of them. The database is already one per
profile home (<hermes_home>/mnemosyne/data/mnemosyne.db, with Mnemosyne's profile_isolation
off, its default: it must stay off), so the profile part separates nothing: both places
that store the key (init and a session switch) pass it through _fork_chat_key, which
rewrites the profile part to main. For a one-profile process, every bot today, that is a
no-op. Keys without the agent: prefix (CLI, cron) and non-strings are left alone. Checked
with patch 4 and written in the same single write, or neither; refused when either line
changed upstream or a new read of the key appeared. --verify prints `chat key: yes|no` from the text, never fails on it.

Every patched file is written as a new file and renamed over the old one (uv hardlinks
venv files from its cache: an in-place write would patch every tree made from it).

usage: patch-mnemosyne.py [--verify] <hermes install dir>
"""
import glob
import json
import os
import py_compile
import subprocess
import sys
import tempfile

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
    write_new(path, source.replace(MCP_OLD, MCP_NEW))
    print("lazy mcp: patched")
    py_compile.compile(path, doraise=True)


def write_new(path, text):
    """Replace path by a new file, never an in-place write: uv hardlinks a venv's files
    from its cache, and an in-place write would change the cache and every other venv
    made from it (on the server, every hermes tree, the live one included)."""
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".patch-mnemosyne-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, st.st_mode & 0o7777)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except PermissionError:
            pass
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


# Patch 4. The loop in register() that registers every provider tool into the
# registry it was given.
TOOLS_OLD = '''    for _schema in provider.get_tool_schemas():
'''
TOOLS_MARK = "# Provider tools once:"
TOOLS_NEW = "    " + TOOLS_MARK + ''' Hermes's memory collector keeps the provider as
    # .provider and gives the agent its tools through the memory manager. Registering
    # them here too changes the tool registry, and so the cached agent, on every build.
    if getattr(ctx, "provider", None) is provider:
        return provider

''' + TOOLS_OLD


def tools_state(source):
    """'yes' (patched once), 'no' (upstream as expected), or None (anything else)."""
    if source.count(TOOLS_MARK) == 1 and source.count(TOOLS_NEW) == 1 and source.count(TOOLS_OLD) == 1:
        return "yes"
    if TOOLS_MARK not in source and source.count(TOOLS_OLD) == 1:
        return "no"
    return None


# Run by the tree's own python with the tree as cwd: two loads of the provider through
# Hermes's loader, then the registry's generation after each. Prints "<first> <second>".
TOOLS_CHECK = '''
import sys
sys.path.insert(0, ".")
from plugins.memory import load_memory_provider
from tools.registry import registry
if load_memory_provider("mnemosyne") is None:
    sys.exit("the mnemosyne provider did not load")
first = registry._generation
if load_memory_provider("mnemosyne") is None:
    sys.exit("the mnemosyne provider did not load twice")
print(first, registry._generation)
'''


def run_in_tree(install, script, extra_env=None):
    """The last stdout line of `script` run by the tree's own python with the tree as cwd,
    in a throwaway HERMES_HOME; or raise RuntimeError saying why not."""
    # Absolute: the check runs with the tree as cwd, where a relative path would point elsewhere.
    install = os.path.abspath(install)
    python = os.path.join(install, ".venv", "bin", "python")
    # The throwaway home's own setup and cleanup are part of the check: a failure there is a "no".
    try:
        with tempfile.TemporaryDirectory() as home:
            env = {"PATH": "/usr/bin:/bin", "HOME": home, "HERMES_HOME": os.path.join(home, "hermes"),
                   "HF_HUB_OFFLINE": "1", **(extra_env or {})}
            # -B: no bytecode written into the tree by this check.
            done = subprocess.run([python, "-I", "-B", "-c", script], cwd=install, env=env,
                                  capture_output=True, text=True, timeout=180)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise RuntimeError(str(e)) from e
    lines = done.stdout.strip().splitlines()
    if done.returncode != 0 or not lines:
        err = done.stderr.strip().splitlines()
        raise RuntimeError(err[-1] if err else f"exit {done.returncode}")
    return lines[-1]


def behaviour(label, install, check, judge):
    """'yes' when judge(check(install)) holds, else 'no'; a failed check is a 'no', never a failure."""
    try:
        seen = check(install)
    except RuntimeError as e:
        print(f"{label}: check failed: {e}", file=sys.stderr)
        return "no"
    return "yes" if judge(seen) else "no"


def run_tools_check(install):
    """(first generation, second generation), or raise RuntimeError saying why not."""
    line = run_in_tree(install, TOOLS_CHECK)
    try:
        first, second = (int(n) for n in line.split())
    except ValueError:
        raise RuntimeError(f"unexpected output: {line}") from None
    return first, second


def tools_once(install, check=run_tools_check):
    """'yes' when a second provider load left the registry's generation alone, else 'no'."""
    return behaviour("provider tools once", install, check, lambda seen: seen[0] == seen[1])


# Patch 6. Both places the provider stores Hermes's gateway session key: at init, and on a
# session switch. Every later use reads the stored attribute, so it follows.
CHAT_PAIRS = (
    ('''        self._gateway_session_key = kwargs.get("gateway_session_key") or ""
''', '''        self._gateway_session_key = _fork_chat_key(kwargs.get("gateway_session_key") or "")
'''),
    ('''            callback_gateway_key = kwargs.get("gateway_session_key") or ""
''', '''            callback_gateway_key = _fork_chat_key(kwargs.get("gateway_session_key") or "")
'''),
)
CHAT_MARK = "# Chat key:"
# Appended at the end of the module: a module-level function, looked up at call time.
CHAT_HELPER = '''

''' + CHAT_MARK + ''' one chat keeps one session scope whichever Hermes profile serves it.
# The gateway key's second part is the profile (agent:main:... in a one-profile process,
# agent:<name>:... when one process serves several). The database is
# <hermes_home>/mnemosyne/data/mnemosyne.db, already one per profile home, so that part
# separates nothing, and it would hide a chat's session-scope memories after the chat moves
# between processes. Holds only while memory.mnemosyne profile_isolation is off (its
# default): on, each profile gets its own bank file and this does not help. Keep it off.
def _fork_chat_key(key):
    """The gateway session key with main as its profile part; anything else unchanged."""
    if isinstance(key, str):
        import re
        return re.sub(r"^agent:[^:]+:", "agent:main:", key)
    return key
'''


# Every read of the key from Hermes's kwargs: one more means upstream added a path that would
# store it with its profile part. The patched lines still contain it, so the count holds.
CHAT_READ = 'kwargs.get("gateway_session_key")'


def chat_state(source):
    """'yes' (patched once), 'no' (upstream as expected), or None (anything else)."""
    if source.count(CHAT_READ) != len(CHAT_PAIRS):
        return None
    if (source.count(CHAT_MARK) == 1 and source.count(CHAT_HELPER) == 1
            and all(source.count(new) == 1 and old not in source for old, new in CHAT_PAIRS)):
        return "yes"
    if (CHAT_MARK not in source and "_fork_chat_key" not in source
            and all(source.count(old) == 1 for old, _ in CHAT_PAIRS)):
        return "no"
    return None


def patch_hermes(path, install, verify=False, check=run_tools_check):
    """Patches 4 and 6 on mnemosyne_hermes/__init__.py, both checked before one write (or
    none); prints their lines."""
    if not os.path.isfile(path):
        return
    with open(path, encoding="utf-8") as f:
        source = f.read()
    if verify:
        print("provider tools once: " + tools_once(install, check))
        # Not a failure: a tree from before patch 6 works for one profile per process.
        print("chat key: " + ("yes" if chat_state(source) == "yes" else "no"))
        return
    tools, chat = tools_state(source), chat_state(source)
    if tools is None:
        sys.exit("the tool loop in mnemosyne_hermes/__init__.py changed upstream: read it and update this patch")
    if chat is None:
        sys.exit("the gateway session key in mnemosyne_hermes/__init__.py changed upstream: read it and update this patch")
    patched = source
    if tools == "no":
        patched = patched.replace(TOOLS_OLD, TOOLS_NEW)
    if chat == "no":
        for old, new in CHAT_PAIRS:
            patched = patched.replace(old, new)
        patched = patched.rstrip("\n") + "\n" + CHAT_HELPER
    if patched != source:
        write_new(path, patched)
    print("provider tools once: " + ("already patched" if tools == "yes" else "patched"))
    print("chat key: " + ("already patched" if chat == "yes" else "patched"))
    py_compile.compile(path, doraise=True)


# Patch 5. The key's import-time definition, after which _key() goes; every other read of
# it (patch 1's line keeps the process key: it only asks whether a key exists at all); and
# the query cache, which gets the key's identity.
KEY_DEF_OLD = '''_OPENAI_API_KEY = (
    _cfg("embedding_api_key")
    or os.environ.get("MNEMOSYNE_EMBEDDING_API_KEY")
    or os.environ.get("OPENAI_API_KEY", "")
)
'''
KEY_MARK = "# Scoped key:"
KEY_DEF_NEW = KEY_DEF_OLD + '''

''' + KEY_MARK + ''' in a process that serves several profiles the key is the
# current profile's, read on every call; in a one-profile process it is the one above.
def _key() -> str:
    """The embedding key for this call. Under profile multiplexing only the bound
    profile's secrets count: never _cfg (it falls back to os.environ) nor the value
    above, the process's own key. No profile bound: "" (no credentialed call)."""
    try:
        from agent.secret_scope import UnscopedSecretError, get_secret, is_multiplex_active
    except ImportError:
        return _OPENAI_API_KEY
    if not is_multiplex_active():
        return _OPENAI_API_KEY
    try:
        return (get_secret("MNEMOSYNE_EMBEDDING_API_KEY")
                or get_secret("OPENAI_API_KEY")
                or "")
    except UnscopedSecretError:
        return ""


def _key_id(key: str) -> str:
    """A short hash of the key for cache keys: the key itself is never stored there."""
    import hashlib
    return hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]


'''
KEY_USES = (
    '''        if _is_openrouter_url(base_url) and not _OPENAI_API_KEY:
''',
    '''    if not is_custom and not _OPENAI_API_KEY:
''',
    '''    if _OPENAI_API_KEY:
        headers["Authorization"] = f"Bearer {_OPENAI_API_KEY}"
''',
    '''            if _OPENAI_API_KEY:
                # Credentialed: refuse redirects''',
    '''        return bool(_OPENAI_API_KEY)
    return _FASTEMBED_AVAILABLE
''',
    '''    """Check if API-based embeddings are available."""
    return bool(_OPENAI_API_KEY)
''',
)
KEY_PAIRS = ((KEY_DEF_OLD, KEY_DEF_NEW),) + tuple(
    (old, old.replace("_OPENAI_API_KEY", "_key()")) for old in KEY_USES) + (
    ('''    return _embed_query_cached(_get_prefix("query") + text, _embedding_caps())
''', '''    return _embed_query_cached(_get_prefix("query") + text, _embedding_caps(), _key_id(_key()))
'''),
    ('''def _embed_query_cached(prefixed: str, _caps: tuple = (0, 0)) -> Optional[np.ndarray]:
''', '''def _embed_query_cached(prefixed: str, _caps: tuple = (0, 0), _key_hash: str = "") -> Optional[np.ndarray]:
'''),
)
# Reads of the import-time key left once patched: its definition and _key()'s, and patch 1's
# line. One more means upstream added a read this patch would leave on the process key.
KEY_READS = KEY_DEF_NEW.count("_OPENAI_API_KEY") + 1


def key_state(source):
    """'yes' (patched once), 'no' (upstream as expected), or None (anything else)."""
    n = source.count(KEY_MARK)
    if (n == 1 and source.count("_OPENAI_API_KEY") == KEY_READS
            and all(source.count(new) == 1 and source.count(old) == new.count(old) for old, new in KEY_PAIRS)):
        return "yes"
    if n == 0 and all(source.count(old) == 1 for old, _ in KEY_PAIRS):
        unpatched = KEY_DEF_OLD.count("_OPENAI_API_KEY") + 1 + sum(o.count("_OPENAI_API_KEY") for o in KEY_USES)
        if source.count("_OPENAI_API_KEY") == unpatched:
            return "no"
    return None


def patch_key(source):
    """(new source, message), or exit when the key's reads changed upstream."""
    state = key_state(source)
    if state == "yes":
        return source, "scoped key: already patched"
    if state == "no":
        for old, new in KEY_PAIRS:
            source = source.replace(old, new)
        return source, "scoped key: patched"
    sys.exit("the embedding key's reads changed upstream: read them and update this patch")


# Run by the tree's own python with the tree as cwd and MNEMOSYNE_EMBEDDING_API_KEY=host in
# the env: _key() with multiplexing off, on with no profile bound, and inside a profile bound
# the way the gateway binds one (its .env holds the bot's key). Prints them as JSON.
KEY_CHECK = '''
import json, os, sys
sys.path.insert(0, ".")
from mnemosyne.core import embeddings
if not hasattr(embeddings, "_key"):
    print(json.dumps(None))
    sys.exit(0)
from agent.runtime_scope import bind_profile_scope
from agent.secret_scope import set_multiplex_active
home = os.path.join(os.environ["HERMES_HOME"], "profiles", "bot")
os.makedirs(home)
with open(os.path.join(home, ".env"), "w", encoding="utf-8") as f:
    f.write("MNEMOSYNE_EMBEDDING_API_KEY=bot\\n")
seen = [embeddings._key()]
set_multiplex_active(True)
try:
    seen.append(embeddings._key())
    with bind_profile_scope(home):
        seen.append(embeddings._key())
finally:
    set_multiplex_active(False)
print(json.dumps(seen))
'''
KEY_EXPECTED = ["host", "", "bot"]


def run_key_check(install):
    """What _key() gave in the three cases (None: the tree has no _key), or raise RuntimeError."""
    line = run_in_tree(install, KEY_CHECK, {"MNEMOSYNE_EMBEDDING_API_KEY": "host"})
    try:
        return json.loads(line)
    except ValueError:
        raise RuntimeError(f"unexpected output: {line}") from None


def scoped_key(install, check=run_key_check):
    """'yes' when _key() gave the host key, "" and the bound key, else 'no'."""
    return behaviour("scoped key", install, check, lambda seen: seen == KEY_EXPECTED)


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


def main(install, verify=False, tools_check=run_tools_check, key_check=run_key_check):
    found = glob.glob(os.path.join(
        install, ".venv/lib/python*/site-packages/mnemosyne/core/embeddings.py"))
    if len(found) != 1:
        sys.exit(f"expected one embeddings.py below {install}, found {len(found)}")
    path = found[0]
    init_path = os.path.join(os.path.dirname(os.path.dirname(path)), "__init__.py")
    hermes_path = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(path))),
                               "mnemosyne_hermes", "__init__.py")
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
        # Not a failure either: from what the tree does, not from its text.
        print("scoped key: " + scoped_key(install, key_check))
        patch_mcp(init_path, verify=True)
        patch_hermes(hermes_path, install, verify=True, check=tools_check)
        return
    # All checked before anything is written: never half a patch.
    patched, https_msg = patch_https(source)
    patched, lazy_msg = patch_lazy(patched)
    patched, key_msg = patch_key(patched)
    if patched != source:
        write_new(path, patched)
    print(https_msg)
    print(lazy_msg)
    print(key_msg)
    # Bots cannot write __pycache__.
    py_compile.compile(path, doraise=True)
    patch_mcp(init_path)
    patch_hermes(hermes_path, install)


if __name__ == "__main__":
    main(sys.argv[-1], verify="--verify" in sys.argv[1:-1])
