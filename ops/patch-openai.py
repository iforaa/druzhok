#!/usr/bin/env python3
"""Makes the openai SDK in a hermes install load its re-exports on first use.

A plain `import openai` runs every package `__init__.py` under openai/types and
openai/resources, which import every type and API section the SDK has (assistants,
admin, evals, graders, the Responses API...), and the top-level module imports the
Assistants streaming helpers. A bot only chats, embeds, transcribes, speaks and draws:
of the ~1270 modules a chat loads, most are never used, ~27 MB per bot.

What changes:
- every `__init__.py` under openai/types, openai/resources and openai/lib/streaming
  whose body is only relative imports (plus a docstring and `__all__`) keeps its
  `__all__` and gets a table name -> (module, attribute) and a module `__getattr__`
  that imports on first access and caches the value in the module; a name that is
  not in the table but is a submodule is imported as one, as the eager file did as a
  side effect;
- in openai/__init__.py, the import of AssistantEventHandler and
  AsyncAssistantEventHandler from .lib.streaming becomes the same lazy lookup.
`from openai.types import X`, `openai.types.X`, `from openai.resources.chat import
Chat` and `from openai.types import *` behave as before; only the moment of the import
moves. Every other file is untouched.

Files are written as new files and renamed over the old ones: uv hardlinks a venv's
files from its cache, and an in-place write would change the cache, i.e. every other
venv made from it. Each written file is byte-compiled. Safe to rerun: a patched file
carries MARK and is skipped. If the top-level text changed upstream, nothing is
written and the script stops.

usage: patch-openai.py [--verify] <hermes install dir>
--verify: exit 1 unless the top-level patch is in, and print how many package files
are lazy and how many openai modules a plain `import openai` loads (run with the
install's own python).
"""
import ast
import glob
import os
import py_compile
import subprocess
import sys
import tempfile

MARK = "# Lazy re-exports (patch-openai):"

TOP_OLD = '''from .lib.streaming import (
    AssistantEventHandler as AssistantEventHandler,
    AsyncAssistantEventHandler as AsyncAssistantEventHandler,
)
'''
TOP_NEW = MARK + ''' the Assistants streaming helpers import every beta type.
def __getattr__(name):
    if name in ("AssistantEventHandler", "AsyncAssistantEventHandler"):
        from .lib import streaming as _streaming

        value = getattr(_streaming, name)
        globals()[name] = value
        return value
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
'''

LAZY_TAIL = '''

def __getattr__(name):
    try:
        module, attr = _LAZY[name]
    except KeyError:
        if not name.startswith("__") and _importlib_util.find_spec(f"{__name__}.{name}") is not None:
            return _importlib.import_module(f"{__name__}.{name}")
        raise AttributeError(f"module {__name__!r} has no attribute {name!r}") from None
    value = _importlib.import_module(module, __name__)
    if attr is not None:
        value = getattr(value, attr)
    globals()[name] = value
    return value


def __dir__():
    return sorted(set(globals()) | set(_LAZY))
'''


def lazy_source(source, path):
    """The lazy form of a re-export-only package file, or None if it is not one."""
    if MARK in source:
        return None
    tree = ast.parse(source, path)
    table, keep = {}, []
    for node in tree.body:
        if isinstance(node, ast.ImportFrom) and node.module == "__future__":
            keep.append(node)
        elif isinstance(node, ast.ImportFrom) and node.level >= 1:
            if any(a.name == "*" for a in node.names):
                return None
            base = "." * node.level + (node.module or "")
            for a in node.names:
                bound = a.asname or a.name
                if node.module is None:  # from . import x: the submodule itself
                    table[bound] = (base + a.name, None)
                else:
                    table[bound] = (base, a.name)
        elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant):
            keep.append(node)
        elif (isinstance(node, ast.Assign) and len(node.targets) == 1
              and isinstance(node.targets[0], ast.Name) and node.targets[0].id == "__all__"):
            keep.append(node)
        else:
            return None
    if not table:
        return None
    lines = source.splitlines(keepends=True)
    head = "".join("".join(lines[n.lineno - 1:n.end_lineno]) for n in keep if not isinstance(n, ast.Assign))
    alls = "".join("".join(lines[n.lineno - 1:n.end_lineno]) for n in keep if isinstance(n, ast.Assign))
    rows = "".join(f"    {k!r}: ({m!r}, {a!r}),\n" for k, (m, a) in table.items())
    return (head + "\n" + MARK + " imported on first access.\n"
            "import importlib as _importlib\nimport importlib.util as _importlib_util\n\n"
            + alls + ("\n" if alls else "") + "_LAZY = {\n" + rows + "}\n" + LAZY_TAIL)


def write(path, text):
    """Replace path by a new file (never an in-place write: uv hardlinks) and compile it."""
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".patch-openai-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.chmod(tmp, st.st_mode & 0o7777)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except PermissionError:
            pass
        compile(text, path, "exec")
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    py_compile.compile(path, doraise=True, invalidation_mode=py_compile.PycInvalidationMode.CHECKED_HASH)


def package_dir(install):
    found = glob.glob(os.path.join(install, ".venv/lib/python3*/site-packages/openai"))
    if len(found) != 1:
        sys.exit(f"patch-openai: expected one openai package under {install}/.venv, found {found}")
    return found[0]


def init_files(pkg):
    out = [os.path.join(pkg, "lib/streaming/__init__.py")]
    for sub in ("types", "resources"):
        out += sorted(glob.glob(os.path.join(pkg, sub, "**/__init__.py"), recursive=True))
    return out


def verify(install, pkg):
    top = open(os.path.join(pkg, "__init__.py")).read()
    lazy = sum(MARK in open(p).read() for p in init_files(pkg))
    py = os.path.join(install, ".venv/bin/python")
    n = subprocess.run([py, "-I", "-c", "import sys, openai; print(sum(m == 'openai' or m.startswith('openai.') for m in sys.modules))"],
                       capture_output=True, text=True, check=True).stdout.strip()
    print(f"lazy openai: top {'yes' if MARK in top else 'no'}, {lazy} package files, import loads {n} modules")
    sys.exit(0 if MARK in top else 1)


def main(install, check=False):
    pkg = package_dir(install)
    if check:
        verify(install, pkg)
    top_path = os.path.join(pkg, "__init__.py")
    top = open(top_path).read()
    if MARK not in top:
        if top.count(TOP_OLD) != 1:
            sys.exit("patch-openai: openai/__init__.py changed upstream; nothing written")
        top = top.replace(TOP_OLD, TOP_NEW)
    else:
        top = None
    changed = []
    for path in init_files(pkg):
        new = lazy_source(open(path).read(), path)
        if new is not None:
            changed.append((path, new))
    for path, new in changed:
        write(path, new)
    if top is not None:
        write(top_path, top)
    print(f"patch-openai: {len(changed)} package files made lazy, top-level {'patched' if top else 'already patched'}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main(sys.argv[-1], check="--verify" in sys.argv[1:-1])
