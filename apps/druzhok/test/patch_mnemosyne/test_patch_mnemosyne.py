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
import unittest
from contextlib import redirect_stdout

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "ops", "patch-mnemosyne.py")
spec = importlib.util.spec_from_file_location("patch_mnemosyne", SCRIPT)
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)

UPSTREAM = '''np = object()  # numpy, upstream imports it in a try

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


_OPENAI_API_KEY = "k"


def _refuses(base_url):
    """Mnemosyne 4's check, shortened."""
''' + patch.OLD + '''

def other():
    return 1
'''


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

    def run_script(self, verify=False):
        out = io.StringIO()
        with redirect_stdout(out):
            patch.main(self.dir, verify=verify)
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
        self.assertEqual(text, lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))

    def test_the_named_wording_is_upgraded_in_place_and_verifies_either_way(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NAMED))
        # A tree rolled back to a release patched with the old wording still verifies.
        self.assertEqual(self.https_line(verify=True), "patched")
        self.assertEqual(self.https_line(), "patched (was the old wording)")
        text = self.read()
        self.assertEqual(text, lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))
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
        self.assertEqual(self.run_script(), "patched\nlazy fastembed: patched")
        text = self.read()
        self.assertEqual(text, lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))
        self.assertEqual(text.count(patch.LAZY_MARK), 1)
        self.assertEqual(patch.marks(text), 1)
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(self.run_script(verify=True), "patched\nlazy fastembed: yes")
        self.assertEqual(self.run_script(), "already patched\nlazy fastembed: already patched")
        self.assertEqual(self.read(), text)

    def test_https_only_gets_the_lazy_patch(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NEW))
        # A tree patched before this patch existed still verifies, and says so.
        self.assertEqual(self.run_script(verify=True), "patched\nlazy fastembed: no")
        self.assertEqual(self.run_script(), "already patched\nlazy fastembed: patched")
        self.assertEqual(self.read(), lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))

    def test_lazy_only_gets_the_https_patch(self):
        self.write(lazy(UPSTREAM))
        with self.assertRaises(SystemExit):
            self.run_script(verify=True)
        self.assertEqual(self.run_script(), "patched\nlazy fastembed: already patched")
        self.assertEqual(self.read(), lazy(UPSTREAM.replace(patch.OLD, patch.NEW)))

    def test_lazy_twice_is_refused_and_nothing_is_written(self):
        twice = lazy(UPSTREAM).replace(patch.LAZY_NEW, patch.LAZY_NEW + patch.LAZY_NEW)
        self.write(twice)
        with self.assertRaises(SystemExit):
            self.run_script()
        self.assertEqual(self.read(), twice)
        # --verify still judges only the https patch.
        self.write(twice.replace(patch.OLD, patch.NEW))
        self.assertEqual(self.run_script(verify=True), "patched\nlazy fastembed: no")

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
            patch.main(self.dir, verify=verify)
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
