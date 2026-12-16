"""ops/patch-mnemosyne.py against a fake hermes install (stdlib only).

python3 -m unittest discover -s apps/druzhok/test/patch_mnemosyne
"""
import importlib.util
import io
import os
import shutil
import sys
import textwrap
import tempfile
import types
import unittest
from unittest import mock
from contextlib import redirect_stderr, redirect_stdout

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "ops", "patch-mnemosyne.py")
spec = importlib.util.spec_from_file_location("patch_mnemosyne", SCRIPT)
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)

UPSTREAM = '''from __future__ import annotations

import os
from functools import lru_cache
from typing import Optional

np = object()  # numpy, upstream imports it in a try

''' + patch.LAZY_OLD + '''
_FASTEMBED_AVAILABLE = _is_fastembed_available()
_embedding_model = None


def _get_model():
    global _embedding_model
''' + patch.LAZY_GATE_OLD + '''    if _embedding_model is None:
        for attempt in range(1):
            try:
''' + patch.LAZY_CALL_OLD + '''                    model_name="m",
                )
            except Exception:
                raise
    return _embedding_model


def _cfg(key, default=None):
    """Mnemosyne's config read: config, else os.environ (core/config.peek)."""
    if key == "embedding_api_key":
        return "k"
    return default


''' + patch.KEY_DEF_OLD + '''_OPENAI_BASE_URL = "https://openrouter.ai/api/v1"
CALLS = []


def _is_openrouter_url(base_url):
    return "openrouter.ai" in base_url


def _get_prefix(kind):
    return ""


def _embedding_caps():
    return (0, 0)


def _ensure_api_vectors(result, base_url, expected):
    if result is None:
''' + patch.KEY_USES[0] + '''            return "no key"
        return "failed"
    return None


def _embed_api(texts):
    base_url = _OPENAI_BASE_URL
    is_custom = not _is_openrouter_url(base_url)
''' + patch.KEY_USES[1] + '''        return None
    headers = {}
''' + patch.KEY_USES[2] + '''    for attempt in range(1):
        if texts:
''' + patch.KEY_USES[3] + ''' (Authorization would be forwarded).
                return headers, "no redirects"
    return headers, "redirects"


def available():
    if _OPENAI_BASE_URL:
''' + patch.KEY_USES[4] + '''

def available_api():
''' + patch.KEY_USES[5] + '''

def embed_query(text: str) -> Optional[np.ndarray]:
    if not text:
        return None
''' + patch.KEY_PAIRS[-2][0] + '''

@lru_cache(maxsize=512)
''' + patch.KEY_PAIRS[-1][0] + '''    CALLS.append(prefixed)
    return _embed_api([prefixed])


def _refuses(base_url):
    """Mnemosyne 4's check, shortened."""
''' + patch.OLD + '''

def other():
    return 1
'''


def scoped(seen=None):
    """A fake of the --verify key check: what _key() gave in its three cases."""
    return lambda install: patch.KEY_EXPECTED if seen is None else seen


def keyed(text):
    for old, new in patch.KEY_PAIRS:
        text = text.replace(old, new)
    return text


def lazy(text):
    for old, new in patch.LAZY_PAIRS:
        text = text.replace(old, new)
    return text


class PatchMnemosyneTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        pkg = os.path.join(self.dir, ".venv/lib/python3.14/site-packages/mnemosyne/core")
        os.makedirs(pkg)
        self.path = os.path.join(pkg, "embeddings.py")

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, text):
        with open(self.path, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self):
        with open(self.path, encoding="utf-8") as f:
            return f.read()

    def run_script(self, verify=False, key_check=None):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify, key_check=key_check or scoped())
        return out.getvalue().strip()

    def https_line(self, verify=False):
        return self.run_script(verify=verify).splitlines()[0]

    def refuses(self, url):
        ns = {}
        exec(compile(self.read(), self.path, "exec"), ns)
        return ns["_refuses"](url)

    def test_upstream_gets_the_new_block_once(self):
        self.write(UPSTREAM)
        self.assertEqual(self.https_line(), "patched")
        self.assertEqual(patch.marks(self.read()), 1)
        self.assertIn(patch.NEW, self.read())
        self.assertEqual(self.https_line(verify=True), "patched")

    def test_the_loopback_only_patch_is_replaced_in_place(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.PREV))
        self.assertEqual(self.https_line(), "patched (was loopback only)")
        text = self.read()
        self.assertEqual(patch.marks(text), 1)
        self.assertNotIn(patch.PREV, text)
        self.assertEqual(text, keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))

    def test_the_named_wording_is_upgraded_in_place_and_verifies_either_way(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NAMED))
        # A tree rolled back to a release patched with the old wording still verifies.
        self.assertEqual(self.https_line(verify=True), "patched")
        self.assertEqual(self.https_line(), "patched (was the old wording)")
        text = self.read()
        self.assertEqual(text, keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(self.https_line(verify=True), "patched")
        self.assertEqual(self.https_line(), "already patched")

    def test_the_named_wording_twice_is_refused(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NAMED.replace(patch.OLD, patch.NEW)))
        with self.assertRaises(SystemExit):
            self.run_script()
        with self.assertRaises(SystemExit):
            self.run_script(verify=True)

    def test_a_rerun_changes_nothing(self):
        self.write(UPSTREAM)
        self.run_script()
        before = self.read()
        self.assertEqual(self.https_line(), "already patched")
        self.assertEqual(self.read(), before)

    def test_verify_fails_on_the_old_patch_and_on_a_double_block(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.PREV))
        with self.assertRaises(SystemExit):
            self.run_script(verify=True)
        self.write(UPSTREAM.replace(patch.OLD, patch.PREV.replace(patch.OLD, patch.NEW)))
        with self.assertRaises(SystemExit):
            self.run_script(verify=True)

    def test_a_double_block_is_not_patched_again(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.PREV.replace(patch.OLD, patch.NEW)))
        with self.assertRaises(SystemExit):
            self.run_script()

    def test_the_gateway_and_loopback_pass_anything_else_needs_https(self):
        self.write(UPSTREAM)
        self.run_script()
        for url in ["http://10.77.0.1:4000/v1", "http://127.0.0.1:4000/v1", "http://localhost:4000/v1"]:
            self.assertFalse(self.refuses(url), url)
        for url in ["http://10.77.0.2:4000/v1", "http://example.com/v1", "http://10.77.0.1.evil.com/v1"]:
            self.assertTrue(self.refuses(url), url)
        self.assertFalse(self.refuses("https://example.com/v1"))

    # Patch 2: fastembed imported on first use only.

    def load(self, fastembed=None):
        """Import the patched file as a real module (a module __getattr__ needs one),
        with `fastembed` a fake package written to a temp dir: None = not installed,
        "broken" = installed but its import raises."""
        paths = [p for p in sys.path if p != self.dir]
        site = os.path.join(self.dir, "site")
        if fastembed is not None:
            os.makedirs(os.path.join(site, "fastembed"), exist_ok=True)
            body = "raise ImportError('no onnxruntime')" if fastembed == "broken" else textwrap.dedent('''
                class TextEmbedding:
                    def __init__(self, **kw):
                        self.kw = kw
                ''')
            with open(os.path.join(site, "fastembed", "__init__.py"), "w", encoding="utf-8") as f:
                f.write(body)
        saved_path, saved_fastembed = sys.path[:], sys.modules.pop("fastembed", None)
        sys.path[:] = [site] + paths
        if fastembed is None:
            # Not installed, whatever this interpreter has: find_spec answers None, an import fails.
            sys.modules["fastembed"] = None
        self.addCleanup(self.restore, saved_path, saved_fastembed)
        name = "fake_embeddings_%d" % id(self)
        spec = importlib.util.spec_from_file_location(name, self.path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def restore(self, saved_path, saved_fastembed):
        sys.path[:] = saved_path
        sys.modules.pop("fastembed", None)
        if saved_fastembed is not None:
            sys.modules["fastembed"] = saved_fastembed

    def test_upstream_gets_both_patches_and_verify_says_lazy(self):
        self.write(UPSTREAM)
        self.assertEqual(self.run_script(), "patched\nlazy fastembed: patched\nscoped key: patched")
        text = self.read()
        self.assertEqual(text, keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))
        self.assertEqual(text.count(patch.LAZY_MARK), 1)
        self.assertEqual(patch.marks(text), 1)
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(self.run_script(verify=True), "patched\nlazy fastembed: yes\nscoped key: yes")
        self.assertEqual(self.run_script(), "already patched\nlazy fastembed: already patched\nscoped key: already patched")
        self.assertEqual(self.read(), text)

    def test_https_only_gets_the_lazy_patch(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NEW))
        # A tree patched before this patch existed still verifies, and says so.
        self.assertEqual(self.run_script(verify=True, key_check=scoped([])),
                         "patched\nlazy fastembed: no\nscoped key: no")
        self.assertEqual(self.run_script(), "already patched\nlazy fastembed: patched\nscoped key: patched")
        self.assertEqual(self.read(), keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))

    def test_lazy_only_gets_the_https_patch(self):
        self.write(lazy(UPSTREAM))
        with self.assertRaises(SystemExit):
            self.run_script(verify=True)
        self.assertEqual(self.run_script(), "patched\nlazy fastembed: already patched\nscoped key: patched")
        self.assertEqual(self.read(), keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))

    def test_lazy_twice_is_refused_and_nothing_is_written(self):
        twice = lazy(UPSTREAM).replace(patch.LAZY_NEW, patch.LAZY_NEW + patch.LAZY_NEW)
        self.write(twice)
        with self.assertRaises(SystemExit):
            self.run_script()
        self.assertEqual(self.read(), twice)
        # --verify still judges only the https patch.
        self.write(twice.replace(patch.OLD, patch.NEW))
        self.assertEqual(self.run_script(verify=True), "patched\nlazy fastembed: no\nscoped key: yes")

    def test_https_twice_is_refused_and_the_lazy_patch_is_not_written(self):
        twice = UPSTREAM.replace(patch.OLD, patch.PREV.replace(patch.OLD, patch.NEW))
        self.write(twice)
        with self.assertRaises(SystemExit):
            self.run_script()
        self.assertEqual(self.read(), twice)

    def test_a_changed_fastembed_import_is_refused_and_nothing_is_written(self):
        changed = UPSTREAM.replace("except Exception:\n    TextEmbedding = None", "except ImportError:\n    TextEmbedding = None")
        self.assertNotEqual(changed, UPSTREAM)
        self.write(changed)
        with self.assertRaises(SystemExit) as cm:
            self.run_script()
        self.assertIn("read it and update this patch", str(cm.exception))
        self.assertEqual(self.read(), changed)
        # A half-applied lazy patch (any one site left alone) is refused too.
        for left in patch.LAZY_PAIRS:
            half = lazy(UPSTREAM).replace(left[1], left[0])
            self.write(half)
            with self.assertRaises(SystemExit):
                self.run_script()
            self.assertEqual(self.read(), half)

    def test_import_leaves_fastembed_alone_until_text_embedding_is_read(self):
        self.write(UPSTREAM)
        self.run_script()
        mod = self.load(fastembed="ok")
        self.assertNotIn("fastembed", sys.modules)
        self.assertTrue(mod._FASTEMBED_AVAILABLE)
        self.assertTrue(mod._is_fastembed_available())
        self.assertNotIn("fastembed", sys.modules)
        cls = mod.TextEmbedding
        self.assertIn("fastembed", sys.modules)
        self.assertIs(cls, sys.modules["fastembed"].TextEmbedding)
        self.assertIs(mod.TextEmbedding, cls)
        self.assertTrue(mod._is_fastembed_available())

    def test_local_mode_still_builds_the_model(self):
        self.write(UPSTREAM)
        self.run_script()
        mod = self.load(fastembed="ok")
        model = mod._get_model()
        self.assertEqual(model.kw, {"model_name": "m"})
        self.assertIsInstance(model, sys.modules["fastembed"].TextEmbedding)

    def test_no_fastembed_reads_as_none(self):
        self.write(UPSTREAM)
        self.run_script()
        mod = self.load()
        self.assertFalse(mod._FASTEMBED_AVAILABLE)
        self.assertIsNone(mod.TextEmbedding)
        self.assertIsNone(mod._get_model())
        with self.assertRaises(AttributeError):
            mod.NoSuchName

    def test_a_broken_fastembed_reads_as_none_once_tried(self):
        self.write(UPSTREAM)
        self.run_script()
        mod = self.load(fastembed="broken")
        # find_spec sees the package; the import is what fails.
        self.assertTrue(mod._is_fastembed_available())
        # The model is asked for first: no model, as upstream gave, not a raise.
        self.assertIsNone(mod._get_model())
        self.assertIsNone(mod.TextEmbedding)
        self.assertFalse(mod._is_fastembed_available())

    def test_from_import_and_assignment_still_work(self):
        self.write(UPSTREAM)
        self.run_script()
        mod = self.load(fastembed="ok")
        ns = {}
        sys.modules[mod.__name__] = mod
        self.addCleanup(sys.modules.pop, mod.__name__, None)
        exec("from %s import TextEmbedding" % mod.__name__, ns)
        self.assertIs(ns["TextEmbedding"], sys.modules["fastembed"].TextEmbedding)
        # Tests that monkeypatch the name keep working.
        mod.TextEmbedding = None
        self.assertFalse(mod._is_fastembed_available())


# Hermes's agent.secret_scope, as far as _key() and the --verify check use it: a process
# flag for multiplexing, a context-local bound scope, a raise when multiplexing reads with
# none bound, os.environ only when multiplexing is off.
FAKE_SECRET_SCOPE = '''import os
from contextvars import ContextVar

_ACTIVE = False
_SCOPE = ContextVar("_SCOPE", default=None)


class UnscopedSecretError(RuntimeError):
    pass


def set_multiplex_active(active):
    global _ACTIVE
    _ACTIVE = bool(active)


def is_multiplex_active():
    return _ACTIVE


def get_secret(name, default=None):
    scope = _SCOPE.get()
    if scope is not None:
        val = scope.get(name)
        if val is not None:
            return val
        return default if _ACTIVE else os.environ.get(name, default)
    if _ACTIVE:
        raise UnscopedSecretError(name)
    return os.environ.get(name, default)
'''
FAKE_RUNTIME_SCOPE = '''import os
from contextlib import contextmanager

from agent.secret_scope import _SCOPE


@contextmanager
def bind_profile_scope(home):
    with open(os.path.join(home, ".env"), encoding="utf-8") as f:
        secrets = dict(line.strip().split("=", 1) for line in f if "=" in line)
    token = _SCOPE.set(secrets)
    try:
        yield
    finally:
        _SCOPE.reset(token)
'''


class PatchMnemosyneKeyTest(unittest.TestCase):
    """Patch 5: the embedding key read per call, from the bound profile under multiplexing."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        pkg = os.path.join(self.dir, ".venv/lib/python3.14/site-packages/mnemosyne/core")
        os.makedirs(pkg)
        self.path = os.path.join(pkg, "embeddings.py")
        self.write(UPSTREAM)

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, text):
        with open(self.path, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self):
        with open(self.path, encoding="utf-8") as f:
            return f.read()

    def run_script(self, verify=False, key_check=None):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify, key_check=key_check or scoped())
        return out.getvalue().strip().splitlines()

    def hermes(self, importable=True):
        """Install a fake agent.secret_scope in sys.modules (None entries: not importable)."""
        saved = {name: sys.modules.get(name) for name in ("agent", "agent.secret_scope")}

        def restore():
            for name, mod in saved.items():
                if mod is None:
                    sys.modules.pop(name, None)
                else:
                    sys.modules[name] = mod
        self.addCleanup(restore)
        if not importable:
            sys.modules["agent"] = None
            sys.modules["agent.secret_scope"] = None
            return None
        agent = types.ModuleType("agent")
        agent.__path__ = []
        scope = types.ModuleType("agent.secret_scope")
        exec(FAKE_SECRET_SCOPE, scope.__dict__)
        agent.secret_scope = scope
        sys.modules["agent"] = agent
        sys.modules["agent.secret_scope"] = scope
        self.addCleanup(scope.set_multiplex_active, False)
        return scope

    def load(self):
        """The patched fake upstream, executed: its import-time key is "k" (from _cfg)."""
        self.run_script()
        ns = {}
        exec(compile(self.read(), self.path, "exec"), ns)
        return ns

    def bound(self, scope, secrets):
        token = scope._SCOPE.set(secrets)
        self.addCleanup(scope._SCOPE.reset, token)

    def test_upstream_is_patched_once_and_a_rerun_changes_nothing(self):
        self.assertEqual(patch.key_state(UPSTREAM), "no")
        self.assertIn("scoped key: patched", self.run_script())
        text = self.read()
        self.assertEqual(text, keyed(lazy(UPSTREAM.replace(patch.OLD, patch.NEW))))
        self.assertEqual(text.count(patch.KEY_MARK), 1)
        self.assertEqual(patch.key_state(text), "yes")
        self.assertNotIn("druzhok", text.lower())
        self.assertIn("scoped key: already patched", self.run_script())
        self.assertEqual(self.read(), text)

    def test_patch_1s_line_is_left_byte_identical_and_still_verifies(self):
        line = '    return bool(_OPENAI_API_KEY) and not base_url.startswith("https://")\n'
        self.assertIn(line, patch.OLD)
        self.run_script()
        text = self.read()
        self.assertEqual(text.count(line), 1)
        self.assertIn(patch.NEW, text)
        self.assertEqual(patch.patch_https(text), (text, "already patched"))
        self.assertEqual(self.run_script(verify=True)[0], "patched")

    def test_a_changed_doubled_or_new_read_is_refused_and_nothing_is_written(self):
        cases = [UPSTREAM.replace(old, old[:-1] + "  " + old[-1:]) for old, _ in patch.KEY_PAIRS]
        cases.append(UPSTREAM + "\n\ndef again():\n" + patch.KEY_USES[1] + "        pass\n")
        cases.append(UPSTREAM + "\n\ndef more():\n    return _OPENAI_API_KEY\n")
        # Patched twice: two _key() definitions.
        once = keyed(UPSTREAM)
        cases.append(once.replace(patch.KEY_DEF_NEW, patch.KEY_DEF_NEW + patch.KEY_DEF_NEW[len(patch.KEY_DEF_OLD):]))
        # Half patched: one read left on the import-time key.
        cases.append(once.replace(patch.KEY_PAIRS[2][1], patch.KEY_PAIRS[2][0]))
        for text in cases:
            self.assertNotEqual(text, UPSTREAM)
            self.write(text)
            with self.assertRaises(SystemExit) as cm:
                self.run_script()
            self.assertIn("embedding key's reads changed upstream", str(cm.exception))
            # Patches 1 and 2 were not written either.
            self.assertEqual(self.read(), text)

    def test_hard_linked_copies_are_never_changed(self):
        cache = os.path.join(self.dir, "cache-embeddings.py")
        os.link(self.path, cache)
        self.run_script()
        with open(cache, encoding="utf-8") as f:
            self.assertEqual(f.read(), UPSTREAM)
        self.assertIn(patch.KEY_MARK, self.read())
        self.assertEqual(os.stat(self.path).st_nlink, 1)

    def test_multiplex_off_gives_the_import_time_key(self):
        scope = self.hermes()
        ns = self.load()
        with mock.patch.dict(os.environ, {"MNEMOSYNE_EMBEDDING_API_KEY": "env"}):
            self.assertEqual(ns["_key"](), "k")
            self.bound(scope, {"MNEMOSYNE_EMBEDDING_API_KEY": "bot"})
            self.assertEqual(ns["_key"](), "k")

    def test_no_hermes_gives_the_import_time_key(self):
        self.hermes(importable=False)
        ns = self.load()
        self.assertEqual(ns["_key"](), "k")
        self.assertTrue(ns["available_api"]())

    def test_multiplex_with_a_bound_profile_gives_its_key_in_order(self):
        scope = self.hermes()
        ns = self.load()
        scope.set_multiplex_active(True)
        self.bound(scope, {"MNEMOSYNE_EMBEDDING_API_KEY": "bot", "OPENAI_API_KEY": "bot-openai"})
        self.assertEqual(ns["_key"](), "bot")
        scope._SCOPE.set({"OPENAI_API_KEY": "bot-openai"})
        self.assertEqual(ns["_key"](), "bot-openai")
        self.assertEqual(ns["_embed_api"](["x"]),
                         ({"Authorization": "Bearer bot-openai"}, "no redirects"))

    def test_multiplex_with_no_profile_bound_gives_no_key(self):
        scope = self.hermes()
        ns = self.load()
        scope.set_multiplex_active(True)
        self.assertEqual(ns["_key"](), "")
        self.assertFalse(ns["available_api"]())
        self.assertFalse(ns["available"]())
        self.assertIsNone(ns["_embed_api"](["x"]))
        self.assertEqual(ns["_ensure_api_vectors"](None, "https://openrouter.ai/api/v1", 1), "no key")

    def test_multiplex_never_returns_the_host_key_from_the_environment(self):
        scope = self.hermes()
        ns = self.load()
        scope.set_multiplex_active(True)
        with mock.patch.dict(os.environ, {"MNEMOSYNE_EMBEDDING_API_KEY": "host", "OPENAI_API_KEY": "host"}):
            self.bound(scope, {})
            self.assertEqual(ns["_key"](), "")
            scope._SCOPE.set({"OPENAI_API_KEY": "bot"})
            self.assertEqual(ns["_key"](), "bot")

    def test_the_query_cache_is_keyed_by_the_key_never_holding_it(self):
        scope = self.hermes()
        ns = self.load()
        scope.set_multiplex_active(True)
        self.bound(scope, {"MNEMOSYNE_EMBEDDING_API_KEY": "bot-a"})
        a = ns["embed_query"]("q")
        self.assertEqual(ns["embed_query"]("q"), a)
        self.assertEqual(len(ns["CALLS"]), 1)
        scope._SCOPE.set({"MNEMOSYNE_EMBEDDING_API_KEY": "bot-b"})
        b = ns["embed_query"]("q")
        self.assertEqual(len(ns["CALLS"]), 2)
        self.assertEqual(a[0], {"Authorization": "Bearer bot-a"})
        self.assertEqual(b[0], {"Authorization": "Bearer bot-b"})
        scope._SCOPE.set({"MNEMOSYNE_EMBEDDING_API_KEY": "bot-a"})
        self.assertEqual(ns["embed_query"]("q"), a)
        self.assertEqual(len(ns["CALLS"]), 2)
        key_id = ns["_key_id"]("bot-a")
        self.assertEqual(len(key_id), 16)
        self.assertNotIn("bot-a", key_id)
        self.assertNotEqual(key_id, ns["_key_id"]("bot-b"))

    def test_verify_says_yes_only_for_the_three_expected_keys_and_never_fails(self):
        self.run_script()
        self.assertEqual(self.run_script(verify=True)[:3], ["patched", "lazy fastembed: yes", "scoped key: yes"])
        for seen in (None, ["host", "host", "bot"], ["host", "", "host"], ["k", "", "bot"]):
            self.assertEqual(self.run_script(verify=True, key_check=lambda i, s=seen: s)[2], "scoped key: no")
        err = io.StringIO()

        def broken(install):
            raise RuntimeError("no python")
        with redirect_stderr(err):
            self.assertEqual(self.run_script(verify=True, key_check=broken)[2], "scoped key: no")
        self.assertIn("no python", err.getvalue())
        # Patch 1's rule alone decides the exit: an unpatched key still verifies.
        self.write(lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))
        self.assertEqual(self.run_script(verify=True, key_check=lambda i: None)[:3],
                         ["patched", "lazy fastembed: yes", "scoped key: no"])

    def fake_tree(self, patched=True):
        """A tree the real check can run: the fake upstream as mnemosyne.core.embeddings and
        Hermes's two scope modules, at the tree's root, and the test's python as its own."""
        source = keyed(UPSTREAM) if patched else UPSTREAM
        files = {"mnemosyne/__init__.py": "", "mnemosyne/core/__init__.py": "",
                 "mnemosyne/core/embeddings.py": source, "agent/__init__.py": "",
                 "agent/secret_scope.py": FAKE_SECRET_SCOPE, "agent/runtime_scope.py": FAKE_RUNTIME_SCOPE}
        for rel, text in files.items():
            os.makedirs(os.path.join(self.dir, os.path.dirname(rel)), exist_ok=True)
            with open(os.path.join(self.dir, rel), "w", encoding="utf-8") as f:
                f.write(text)
        python = os.path.join(self.dir, ".venv/bin/python")
        os.makedirs(os.path.dirname(python), exist_ok=True)
        if not os.path.lexists(python):
            os.symlink(sys.executable, python)

    def test_the_real_check_runs_the_trees_python(self):
        # The fake's import-time key comes from _cfg ("k"), not from the env the check sets.
        self.fake_tree()
        self.assertEqual(patch.run_key_check(self.dir), ["k", "", "bot"])
        self.assertEqual(patch.scoped_key(self.dir), "no")
        emb = os.path.join(self.dir, "mnemosyne/core/embeddings.py")
        with open(emb, encoding="utf-8") as f:
            text = f.read()
        with open(emb, "w", encoding="utf-8") as f:
            f.write(text.replace('return "k"', 'return os.environ.get("MNEMOSYNE_EMBEDDING_API_KEY")'))
        self.assertEqual(patch.run_key_check(self.dir), patch.KEY_EXPECTED)
        self.assertEqual(patch.scoped_key(self.dir), "yes")
        self.assertFalse(os.path.exists(os.path.join(self.dir, "mnemosyne/core/__pycache__")))
        self.fake_tree(patched=False)
        self.assertIsNone(patch.run_key_check(self.dir))
        os.remove(os.path.join(self.dir, ".venv/bin/python"))
        with self.assertRaises(RuntimeError):
            patch.run_key_check(self.dir)
        with redirect_stderr(io.StringIO()):
            self.assertEqual(patch.scoped_key(self.dir), "no")


if __name__ == "__main__":
    unittest.main()


INIT_UPSTREAM = '''_lazy_exports = {"Mnemosyne": (".core", "Mnemosyne")}


def __getattr__(name):
    raise AttributeError(name)


__all__ = list(_lazy_exports.keys())

# Conditionally expose MCP server if mcp package is installed
''' + patch.MCP_OLD


class PatchMnemosyneMcpTest(unittest.TestCase):
    """Patch 3: mnemosyne/__init__.py asks find_spec instead of importing mcp."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.site = os.path.join(self.dir, ".venv/lib/python3.14/site-packages")
        os.makedirs(os.path.join(self.site, "mnemosyne/core"))
        with open(os.path.join(self.site, "mnemosyne/core/embeddings.py"), "w", encoding="utf-8") as f:
            f.write(lazy(UPSTREAM).replace(patch.OLD, patch.NEW))
        self.init = os.path.join(self.site, "mnemosyne/__init__.py")
        self.write(INIT_UPSTREAM)

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, text):
        with open(self.init, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self):
        with open(self.init, encoding="utf-8") as f:
            return f.read()

    def run_script(self, verify=False):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify, key_check=scoped())
        return out.getvalue().strip().splitlines()

    def test_upstream_is_patched_once_and_verifies(self):
        self.assertEqual(self.run_script(verify=True)[-1], "lazy mcp: no")
        self.assertEqual(self.run_script()[-1], "lazy mcp: patched")
        self.assertNotIn("import mcp", self.read())
        self.assertEqual(self.read().count(patch.MCP_MARK), 1)
        self.assertEqual(self.run_script(verify=True)[-1], "lazy mcp: yes")
        before = self.read()
        self.assertEqual(self.run_script()[-1], "lazy mcp: already patched")
        self.assertEqual(self.read(), before)

    def test_a_changed_upstream_import_is_refused_and_not_written(self):
        changed = INIT_UPSTREAM.replace("import mcp  # noqa: F401", "import mcp.server  # noqa: F401")
        self.write(changed)
        with self.assertRaises(SystemExit):
            self.run_script()
        self.assertEqual(self.read(), changed)
        self.assertEqual(self.run_script(verify=True)[-1], "lazy mcp: no")

    def test_patched_module_lists_run_mcp_server_only_when_mcp_is_installed_and_never_imports_it(self):
        self.run_script()
        for installed in (False, True):
            saved = sys.modules.pop("mcp", None)
            extra = tempfile.mkdtemp()
            self.addCleanup(shutil.rmtree, extra)
            if installed:
                os.makedirs(os.path.join(extra, "mcp"))
                with open(os.path.join(extra, "mcp", "__init__.py"), "w", encoding="utf-8") as f:
                    f.write("raise RuntimeError('imported')\n")
            sys.path.insert(0, extra)
            if not installed and importlib.util.find_spec("mcp") is not None:
                sys.path.remove(extra)
                continue  # this interpreter has its own mcp: the "not installed" half cannot run here
            try:
                ns = {}
                exec(compile(self.read(), self.init, "exec"), ns)
                self.assertEqual("run_mcp_server" in ns["__all__"], installed)
                self.assertNotIn("mcp", sys.modules)
            finally:
                sys.path.remove(extra)
                sys.modules.pop("mcp", None)
                if saved is not None:
                    sys.modules["mcp"] = saved


HERMES_UPSTREAM = '''registered = []


def register_memory_provider(ctx):
    provider = Provider()
    ctx.register_memory_provider(provider)
    return provider


class Provider:
    def initialize(self, session_id, **kwargs):
''' + patch.CHAT_PAIRS[0][0] + '''
    def on_session_switch(self, new_session_id, **kwargs):
        if True:
''' + patch.CHAT_PAIRS[1][0] + '''            if callback_gateway_key:
                self._gateway_session_key = callback_gateway_key

    def get_tool_schemas(self):
        return [{"name": "mnemosyne_remember"}, {"name": "mnemosyne_recall"}, {"name": "mnemosyne_sync_push"}]

    def handle_tool_call(self, name, args):
        return name


def register(ctx):
    """Called by Hermes plugin loader to register CLI commands and tools."""
    provider = register_memory_provider(ctx)

    from functools import partial

''' + patch.TOOLS_OLD + '''        _name = _schema["name"]
        ctx.register_tool(
            name=_name,
            toolset="memory",
            schema=_schema,
            handler=partial(provider.handle_tool_call, _name),
        )
'''


def chat(text):
    """Patch 6 as the script writes it: both lines, then the helper at the end."""
    for old, new in patch.CHAT_PAIRS:
        text = text.replace(old, new)
    return text.rstrip("\n") + "\n" + patch.CHAT_HELPER


def line(lines, prefix):
    """The one printed line that starts with prefix."""
    found = [l for l in lines if l.startswith(prefix)]
    assert len(found) == 1, (prefix, lines)
    return found[0]


class Collector:
    """Hermes's memory-provider collector: keeps the provider as .provider, forwards tools."""

    def __init__(self):
        self.provider = None
        self.tools = []

    def register_memory_provider(self, provider):
        self.provider = provider

    def register_tool(self, name, **kwargs):
        self.tools.append(name)


class PluginContext:
    """Hermes's general plugin context: keeps the provider under another name."""

    def __init__(self):
        self._memory_provider = None
        self.tools = []

    def register_memory_provider(self, provider):
        self._memory_provider = provider

    def register_tool(self, name, **kwargs):
        self.tools.append(name)


# The fake tree's loader and registry for the real check: each load bumps the
# generation by BUMP (0 = a patched Mnemosyne), or fails when BUMP is None.
FAKE_MEMORY = '''import os
from tools.registry import registry
BUMP = {bump!r}


def load_memory_provider(name):
    # The check must run in a throwaway home, never the caller's.
    home = os.environ["HERMES_HOME"]
    assert home.startswith(os.environ["HOME"] + os.sep), home
    assert os.path.realpath(home).startswith({tmp!r}), home
    assert os.environ["HOME"] != {real_home!r}, home
    if BUMP is None:
        return None
    registry._generation += BUMP
    return object()
'''
FAKE_REGISTRY = '''class _Registry:
    _generation = 0


registry = _Registry()
'''


class PatchMnemosyneToolsTest(unittest.TestCase):
    """Patch 4: mnemosyne_hermes's register() leaves the tool loop to the standalone path."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.site = os.path.join(self.dir, ".venv/lib/python3.14/site-packages")
        os.makedirs(os.path.join(self.site, "mnemosyne/core"))
        with open(os.path.join(self.site, "mnemosyne/core/embeddings.py"), "w", encoding="utf-8") as f:
            f.write(lazy(UPSTREAM).replace(patch.OLD, patch.NEW))
        os.makedirs(os.path.join(self.site, "mnemosyne_hermes"))
        self.init = os.path.join(self.site, "mnemosyne_hermes/__init__.py")
        self.write(HERMES_UPSTREAM)
        self.checks = []

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, text):
        with open(self.init, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self):
        with open(self.init, encoding="utf-8") as f:
            return f.read()

    def fake_check(self, result):
        def check(install):
            self.checks.append(install)
            if isinstance(result, Exception):
                raise result
            return result
        return check

    def run_script(self, verify=False, check=None):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify, tools_check=check or self.fake_check((1, 1)),
                       key_check=scoped())
        return out.getvalue().strip().splitlines()

    def register(self, ctx):
        ns = {}
        exec(compile(self.read(), self.init, "exec"), ns)
        return ns["register"](ctx)

    def test_upstream_is_patched_once_and_a_rerun_changes_nothing(self):
        self.assertEqual(line(self.run_script(), "provider tools once"), "provider tools once: patched")
        text = self.read()
        self.assertEqual(text, chat(HERMES_UPSTREAM.replace(patch.TOOLS_OLD, patch.TOOLS_NEW)))
        self.assertEqual(text.count(patch.TOOLS_MARK), 1)
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(line(self.run_script(), "provider tools once"), "provider tools once: already patched")
        self.assertEqual(self.read(), text)
        self.assertEqual(self.checks, [])

    def test_hard_linked_copies_are_never_changed(self):
        # uv hardlinks every venv's files from its cache: patching one tree must not patch the others.
        emb = os.path.join(self.site, "mnemosyne/core/embeddings.py")
        with open(emb, "w", encoding="utf-8") as f:
            f.write(UPSTREAM)
        init_mnemo = os.path.join(self.site, "mnemosyne/__init__.py")
        cache = os.path.join(self.dir, "cache")
        os.makedirs(cache)
        links = {}
        for path in (emb, self.init):
            link = os.path.join(cache, os.path.basename(os.path.dirname(path)) + "-" + os.path.basename(path))
            os.link(path, link)
            with open(link, encoding="utf-8") as f:
                links[link] = f.read()
        self.run_script()
        for link, before in links.items():
            with open(link, encoding="utf-8") as f:
                self.assertEqual(f.read(), before, link)
        self.assertIn(patch.TOOLS_MARK, self.read())
        self.assertEqual(os.stat(self.init).st_nlink, 1)
        self.assertFalse(os.path.exists(init_mnemo))

    def test_a_missing_or_doubled_anchor_is_refused_and_nothing_is_written(self):
        missing = HERMES_UPSTREAM.replace("provider.get_tool_schemas()", "provider.tool_schemas()")
        doubled = HERMES_UPSTREAM + "\n\ndef again(ctx, provider):\n" + patch.TOOLS_OLD + "        pass\n"
        patched_twice = HERMES_UPSTREAM.replace(patch.TOOLS_OLD, patch.TOOLS_NEW.replace(patch.TOOLS_OLD, patch.TOOLS_NEW))
        for text in (missing, doubled, patched_twice):
            self.write(text)
            with self.assertRaises(SystemExit) as cm:
                self.run_script()
            self.assertIn("mnemosyne_hermes/__init__.py changed upstream", str(cm.exception))
            self.assertEqual(self.read(), text)

    def test_the_collector_gets_the_provider_and_no_tools(self):
        self.run_script()
        ctx = Collector()
        provider = self.register(ctx)
        self.assertIsNotNone(provider)
        self.assertIs(ctx.provider, provider)
        self.assertEqual(ctx.tools, [])

    def test_a_plain_plugin_context_still_gets_every_tool(self):
        self.run_script()
        ctx = PluginContext()
        self.register(ctx)
        self.assertIsNotNone(ctx._memory_provider)
        self.assertEqual(ctx.tools, ["mnemosyne_remember", "mnemosyne_recall", "mnemosyne_sync_push"])

    def test_verify_says_yes_only_when_the_generation_is_stable_and_never_fails(self):
        self.run_script()
        self.assertEqual(line(self.run_script(verify=True, check=self.fake_check((42, 42))), "provider tools once"), "provider tools once: yes")
        self.assertEqual(line(self.run_script(verify=True, check=self.fake_check((42, 84))), "provider tools once"), "provider tools once: no")
        err = io.StringIO()
        with redirect_stderr(err):
            seen = line(self.run_script(verify=True, check=self.fake_check(RuntimeError("no python"))), "provider tools once")
        self.assertEqual(seen, "provider tools once: no")
        self.assertIn("no python", err.getvalue())
        # The answer comes from the check, not the text: an unpatched file that behaves says yes.
        self.write(HERMES_UPSTREAM)
        self.assertEqual(line(self.run_script(verify=True, check=self.fake_check((0, 0))), "provider tools once"), "provider tools once: yes")
        self.assertEqual(self.checks, [self.dir] * 4)

    def test_no_mnemosyne_hermes_prints_no_line(self):
        os.remove(self.init)
        self.assertFalse(any(l.startswith("provider tools once") for l in self.run_script()))
        self.assertFalse(any(l.startswith("provider tools once") for l in self.run_script(verify=True)))
        self.assertEqual(self.checks, [])

    def fake_tree(self, bump):
        """The real check against a tree whose loader bumps the generation by `bump`."""
        os.makedirs(os.path.join(self.dir, "plugins/memory"), exist_ok=True)
        os.makedirs(os.path.join(self.dir, "tools"), exist_ok=True)
        memory = FAKE_MEMORY.format(bump=bump, real_home=os.path.expanduser("~"),
                                    tmp=os.path.realpath(tempfile.gettempdir()))
        for rel, text in (("plugins/__init__.py", ""), ("plugins/memory/__init__.py", memory),
                          ("tools/__init__.py", ""), ("tools/registry.py", FAKE_REGISTRY)):
            with open(os.path.join(self.dir, rel), "w", encoding="utf-8") as f:
                f.write(text)
        python = os.path.join(self.dir, ".venv/bin/python")
        os.makedirs(os.path.dirname(python), exist_ok=True)
        if not os.path.lexists(python):
            os.symlink(sys.executable, python)

    def test_the_real_check_runs_the_trees_loader_twice(self):
        self.fake_tree(0)
        self.assertEqual(patch.run_tools_check(self.dir), (0, 0))
        self.assertEqual(patch.tools_once(self.dir), "yes")
        self.fake_tree(42)
        self.assertEqual(patch.run_tools_check(self.dir), (42, 84))
        self.assertEqual(patch.tools_once(self.dir), "no")
        self.fake_tree(None)
        with self.assertRaises(RuntimeError) as cm:
            patch.run_tools_check(self.dir)
        self.assertIn("did not load", str(cm.exception))
        # No bytecode left in the tree by the check.
        self.assertFalse(os.path.exists(os.path.join(self.dir, "tools/__pycache__")))
        # A relative install path works as well as an absolute one.
        self.fake_tree(0)
        here = os.getcwd()
        os.chdir(os.path.dirname(self.dir))
        try:
            self.assertEqual(patch.run_tools_check(os.path.basename(self.dir)), (0, 0))
        finally:
            os.chdir(here)
        os.remove(os.path.join(self.dir, ".venv/bin/python"))
        with self.assertRaises(RuntimeError):
            patch.run_tools_check(self.dir)
        # A throwaway home that cannot be made is a "no", never a crash of --verify.
        def no_tmp(*args, **kwargs):
            raise OSError("no space left")
        saved = patch.tempfile.TemporaryDirectory
        patch.tempfile.TemporaryDirectory = no_tmp
        try:
            with self.assertRaises(RuntimeError):
                patch.run_tools_check(self.dir)
            with redirect_stderr(io.StringIO()):
                self.assertEqual(patch.tools_once(self.dir), "no")
        finally:
            patch.tempfile.TemporaryDirectory = saved


class PatchMnemosyneChatKeyTest(unittest.TestCase):
    """Patch 6: the provider stores the gateway session key with main as its profile part."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.site = os.path.join(self.dir, ".venv/lib/python3.14/site-packages")
        os.makedirs(os.path.join(self.site, "mnemosyne/core"))
        with open(os.path.join(self.site, "mnemosyne/core/embeddings.py"), "w", encoding="utf-8") as f:
            f.write(lazy(UPSTREAM).replace(patch.OLD, patch.NEW))
        os.makedirs(os.path.join(self.site, "mnemosyne_hermes"))
        self.init = os.path.join(self.site, "mnemosyne_hermes/__init__.py")
        self.write(HERMES_UPSTREAM)

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, text):
        with open(self.init, "w", encoding="utf-8") as f:
            f.write(text)

    def read(self):
        with open(self.init, encoding="utf-8") as f:
            return f.read()

    def run_script(self, verify=False):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify, tools_check=lambda install: (1, 1), key_check=scoped())
        return out.getvalue().strip().splitlines()

    def module(self):
        ns = {}
        exec(compile(self.read(), self.init, "exec"), ns)
        return ns

    def test_upstream_is_patched_once_and_a_rerun_changes_nothing(self):
        self.assertEqual(line(self.run_script(), "chat key"), "chat key: patched")
        text = self.read()
        self.assertEqual(text.count(patch.CHAT_MARK), 1)
        self.assertEqual(text.count("_fork_chat_key("), 3)
        for old, new in patch.CHAT_PAIRS:
            self.assertNotIn(old, text)
            self.assertEqual(text.count(new), 1)
        self.assertIn("profile_isolation", text)
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(line(self.run_script(), "chat key"), "chat key: already patched")
        self.assertEqual(self.read(), text)

    def test_either_patch_alone_is_completed_by_a_rerun(self):
        # A tree patched by the previous script (patch 4 only) gets patch 6, and the reverse.
        tools_only = HERMES_UPSTREAM.replace(patch.TOOLS_OLD, patch.TOOLS_NEW)
        both = chat(tools_only)
        for start, tools_line, chat_line in ((tools_only, "already patched", "patched"),
                                             (chat(HERMES_UPSTREAM), "patched", "already patched")):
            self.write(start)
            lines = self.run_script()
            self.assertEqual(line(lines, "provider tools once"), "provider tools once: " + tools_line)
            self.assertEqual(line(lines, "chat key"), "chat key: " + chat_line)
            self.assertEqual(self.read(), both)

    def test_the_helper_rewrites_only_the_profile_part_of_a_gateway_key(self):
        self.run_script()
        key = self.module()["_fork_chat_key"]
        self.assertEqual(key("agent:alpha:telegram:dm:1"), "agent:main:telegram:dm:1")
        self.assertEqual(key("agent:main~:telegram:dm:1"), "agent:main:telegram:dm:1")
        for same in ("agent:main:telegram:dm:1", "", None, "20261216_101010_abcd", "cron_job_1", 7):
            self.assertEqual(key(same), same)

    def test_init_and_a_session_switch_store_the_main_key(self):
        self.run_script()
        provider = self.module()["Provider"]()
        provider.initialize("s1", gateway_session_key="agent:alpha:telegram:dm:1")
        self.assertEqual(provider._gateway_session_key, "agent:main:telegram:dm:1")
        provider.initialize("s1")
        self.assertEqual(provider._gateway_session_key, "")
        provider.on_session_switch("s2", gateway_session_key="agent:beta:telegram:dm:2")
        self.assertEqual(provider._gateway_session_key, "agent:main:telegram:dm:2")
        # No key on a switch keeps the stored one, as upstream does.
        provider.on_session_switch("s3")
        self.assertEqual(provider._gateway_session_key, "agent:main:telegram:dm:2")

    def test_a_changed_source_is_refused_and_nothing_is_written(self):
        first, second = (old for old, _ in patch.CHAT_PAIRS)
        missing = HERMES_UPSTREAM.replace(first, first.replace(' or ""', ""))
        missing_switch = HERMES_UPSTREAM.replace(second, second.replace("callback_gateway_key", "gateway_key"))
        doubled = HERMES_UPSTREAM + "\n\nclass Other:\n    def initialize(self, **kwargs):\n" + first
        half = HERMES_UPSTREAM.replace(*patch.CHAT_PAIRS[0])
        named = HERMES_UPSTREAM + "\n\ndef _fork_chat_key(key):\n    return key\n"
        patched_twice = chat(chat(HERMES_UPSTREAM).replace(patch.CHAT_PAIRS[0][1], first))
        # A third read of the key: a path this patch would leave on the profile's key.
        third = ("\n\nclass Other:\n    def on_session_start(self, **kwargs):\n"
                 "        self.key = " + patch.CHAT_READ + "\n")
        new_read = HERMES_UPSTREAM + third
        new_read_patched = chat(HERMES_UPSTREAM) + third
        for text in (missing, missing_switch, doubled, half, named, patched_twice, new_read, new_read_patched):
            self.write(text)
            with self.assertRaises(SystemExit) as cm:
                self.run_script()
            self.assertIn("gateway session key in mnemosyne_hermes/__init__.py changed upstream", str(cm.exception))
            # Patch 4 is not written either: never half the file's patches.
            self.assertEqual(self.read(), text)
            self.assertEqual(line(self.run_script(verify=True), "chat key"), "chat key: no")

    def test_verify_says_yes_only_when_patched(self):
        self.assertEqual(line(self.run_script(verify=True), "chat key"), "chat key: no")
        self.assertEqual(self.read(), HERMES_UPSTREAM)
        self.run_script()
        self.assertEqual(line(self.run_script(verify=True), "chat key"), "chat key: yes")

    def test_hard_linked_copies_are_never_changed(self):
        link = os.path.join(self.dir, "cache-init.py")
        os.link(self.init, link)
        self.run_script()
        with open(link, encoding="utf-8") as f:
            self.assertEqual(f.read(), HERMES_UPSTREAM)
        self.assertIn(patch.CHAT_MARK, self.read())
        self.assertEqual(os.stat(self.init).st_nlink, 1)

    def test_no_mnemosyne_hermes_prints_no_line(self):
        os.remove(self.init)
        self.assertFalse(any(l.startswith("chat key") for l in self.run_script()))
        self.assertFalse(any(l.startswith("chat key") for l in self.run_script(verify=True)))
