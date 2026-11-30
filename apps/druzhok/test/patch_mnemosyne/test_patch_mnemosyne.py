"""ops/patch-mnemosyne.py against a fake hermes install (stdlib only).

python3 -m unittest discover -s apps/druzhok/test/patch_mnemosyne
"""
import importlib.util
import io
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "ops", "patch-mnemosyne.py")
spec = importlib.util.spec_from_file_location("patch_mnemosyne", SCRIPT)
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)

UPSTREAM = '''_OPENAI_API_KEY = "k"


def _refuses(base_url):
    """Mnemosyne 4's check, shortened."""
''' + patch.OLD + '''

def other():
    return 1
'''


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

    def refuses(self, url):
        ns = {}
        exec(compile(self.read(), self.path, "exec"), ns)
        return ns["_refuses"](url)

    def test_upstream_gets_the_new_block_once(self):
        self.write(UPSTREAM)
        self.assertEqual(self.run_script(), "patched")
        self.assertEqual(patch.marks(self.read()), 1)
        self.assertIn(patch.NEW, self.read())
        self.assertEqual(self.run_script(verify=True), "patched")

    def test_the_loopback_only_patch_is_replaced_in_place(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.PREV))
        self.assertEqual(self.run_script(), "patched (was loopback only)")
        text = self.read()
        self.assertEqual(patch.marks(text), 1)
        self.assertNotIn(patch.PREV, text)
        self.assertEqual(text, UPSTREAM.replace(patch.OLD, patch.NEW))

    def test_the_named_wording_is_upgraded_in_place_and_verifies_either_way(self):
        self.write(UPSTREAM.replace(patch.OLD, patch.NAMED))
        # A tree rolled back to a release patched with the old wording still verifies.
        self.assertEqual(self.run_script(verify=True), "patched")
        self.assertEqual(self.run_script(), "patched (was the old wording)")
        text = self.read()
        self.assertEqual(text, UPSTREAM.replace(patch.OLD, patch.NEW))
        self.assertNotIn("druzhok", text.lower())
        self.assertEqual(self.run_script(verify=True), "patched")
        self.assertEqual(self.run_script(), "already patched")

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
        self.assertEqual(self.run_script(), "already patched")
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


if __name__ == "__main__":
    unittest.main()
