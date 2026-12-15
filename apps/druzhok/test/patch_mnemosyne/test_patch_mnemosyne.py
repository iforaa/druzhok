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
from contextlib import redirect_stderr, redirect_stdout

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


HERMES_UPSTREAM = '''registered = []


def register_memory_provider(ctx):
    provider = Provider()
    ctx.register_memory_provider(provider)
    return provider


class Provider:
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
            patch.main(self.dir, verify=verify, tools_check=check or self.fake_check((1, 1)))
        return out.getvalue().strip().splitlines()

    def register(self, ctx):
        ns = {}
        exec(compile(self.read(), self.init, "exec"), ns)
        return ns["register"](ctx)

    def test_upstream_is_patched_once_and_a_rerun_changes_nothing(self):
        self.assertEqual(self.run_script()[-1], "provider tools once: patched")
        text = self.read()
        self.assertEqual(text, HERMES_UPSTREAM.replace(patch.TOOLS_OLD, patch.TOOLS_NEW))
        self.assertEqual(text.count(patch.TOOLS_MARK), 1)
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(self.run_script()[-1], "provider tools once: already patched")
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
        self.assertEqual(self.run_script(verify=True, check=self.fake_check((42, 42)))[-1], "provider tools once: yes")
        self.assertEqual(self.run_script(verify=True, check=self.fake_check((42, 84)))[-1], "provider tools once: no")
        err = io.StringIO()
        with redirect_stderr(err):
            line = self.run_script(verify=True, check=self.fake_check(RuntimeError("no python")))[-1]
        self.assertEqual(line, "provider tools once: no")
        self.assertIn("no python", err.getvalue())
        # The answer comes from the check, not the text: an unpatched file that behaves says yes.
        self.write(HERMES_UPSTREAM)
        self.assertEqual(self.run_script(verify=True, check=self.fake_check((0, 0)))[-1], "provider tools once: yes")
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
