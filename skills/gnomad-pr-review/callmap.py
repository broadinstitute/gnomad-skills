"""Map which functions in each review area are called from other areas.

Used by the gnomad-pr-review skill to tell each reviewer agent who calls its
functions and which other areas it depends on.

Usage (run from the repo root of the PR being reviewed):

    python callmap.py FILE [FILE ...] [--split FILE:LINE[,LINE...]] [--callers GLOB ...]

- FILE: source files under review. Each file is one area. Write one whose
  name starts with ``-`` as ``./-name.py``, here and in ``--split``, or it is
  read as an option.
- --split: break a large file into areas at the given line numbers, e.g.
  ``--split pkg/utils/constraint.py:825,1544`` gives areas [A] lines 1-824,
  [B] 825-1543, [C] 1544-end. Split at function boundaries. The file must be
  one of the FILEs.
- --callers: extra files (e.g. tests) that are scanned for calls but are not
  areas themselves. Default: every git-tracked ``.py`` file under the current
  directory (``**/*.py`` outside git). Pass ``--callers`` with no globs to
  scan only the FILEs.

Paths can be given in any spelling (``./x.py``, ``x.py``, absolute); they are
normalized relative to the current directory.

A FILE or a default caller that resolves outside the current directory, for
example through a symlink, is skipped with a note on stderr: in a review those
names come from the pull request. Only a ``--callers`` glob that itself points
outside the current directory (``../other_repo/**/*.py``) may name files
elsewhere; a match under the current directory that a symlink takes outside it
is skipped like the others, however the glob spells the way there.

A FILE or a caller whose path holds a control character, a line break or bytes
that are not valid text is skipped the same way, wherever it was named, so
that no file name can add lines to the output and every name printed can be
typed back into a command.

A file that cannot be read or parsed is skipped with a note on stderr, and the
map is built from the rest. A file whose code is nested too deeply to walk is
scanned as far as it goes, also with a note, so calls later in it can be
missing. A FILE that does not exist is an error.

One case ends the run with no map: a file with an expression nested so deeply
(hundreds of thousands of levels) that the interpreter itself dies in the
parser, which nothing here can catch. The exit status shows it; an empty
output with a non-zero status is "no map", not "no calls".

Output: one line per function or module-level name that is used from a
different area, with every caller as ``path:line(enclosing_function)``. A
function that uses the name more than once is listed once, at its first use,
followed by the number of uses (``x3``). A path is always one token: one that
holds anything other than ASCII letters, digits, ``.``, ``_``, ``/`` and ``-``
is printed as a JSON string (``"my dir/test_a.py":12(test_x)``), much as git
quotes such a path. That covers the characters this format uses itself
(``:``, ``(``, ``)``, ``,``), so a file name cannot pass for a second caller.
"""

import argparse
import ast
import collections
import glob
import json
import os
import re
import subprocess
import sys
import unicodedata
from typing import Dict, List, Optional, Set, Tuple


def _norm(path: str) -> str:
    """Return a path normalized relative to the current directory."""
    return os.path.relpath(os.path.realpath(path))


# The characters a path can hold and still be printed as it is.
_PLAIN_PATH = re.compile(r"[A-Za-z0-9._/-]+")


def _named_under_cwd(path: str) -> bool:
    """
    Report whether a path, as it is spelled, passes through the current directory.

    That is so when one of its parent directories is the current directory or
    lies under it, once that parent's own links are followed. The path's last
    part is not followed, so a link under the current directory that leads out
    of it still counts as named under it.
    """
    cwd = os.path.realpath(os.curdir)
    parent = os.path.dirname(os.path.abspath(path))
    while True:
        real = os.path.realpath(parent)
        if os.path.commonpath([cwd, real]) == cwd:
            return True
        up = os.path.dirname(parent)
        if up == parent:
            return False
        parent = up


def _quoted(path: str) -> str:
    """
    Return a path as one token on one line, for printing.

    A path of ASCII letters, digits, ``.``, ``_``, ``/`` and ``-`` comes back
    as it is. Any other comes back as a JSON string, so it cannot pass for
    separate words or lines of the output, or for the ``:``, ``(``, ``)`` and
    ``,`` that set one caller apart from the next: in a review the pull
    request chooses the name.
    """
    # On Windows the separator is a backslash, which is as plain there as "/".
    if _PLAIN_PATH.fullmatch(path.replace(os.sep, "/")):
        return path
    return json.dumps(path)


def _skip_unprintable(path: str) -> bool:
    """
    Report whether a normalized path holds a character that can't be printed.

    That is a control character, a line break, or a lone surrogate, which is
    how a byte that isn't valid text in the file system's encoding comes back
    from ``os.fsdecode``. A path that does is noted on stderr, so the caller
    only has to skip it.
    """
    if any(unicodedata.category(ch) in ("Cc", "Cs", "Zl", "Zp") for ch in path):
        print(
            f"# skipped {_quoted(path)}: control character, line break or"
            " invalid text in the path",
            file=sys.stderr,
        )
        return True
    return False


def _outside_cwd(path: str) -> bool:
    """Report whether a path relative to the current directory lies outside it."""
    return path == os.pardir or path.startswith(os.pardir + os.sep)


def _skip_outside_cwd(path: str) -> bool:
    """
    Report whether a normalized path lies outside the current directory.

    A path that does is noted on stderr, so the caller only has to skip it.
    """
    if _outside_cwd(path):
        print(
            f"# skipped {_quoted(path)}: outside the current directory",
            file=sys.stderr,
        )
        return True
    return False


def _parse(path: str) -> Optional[ast.Module]:
    """
    Return a file's syntax tree, or None if it can't be read or parsed.

    A file that can't is noted on stderr, so the caller only has to skip it.
    The note names the kind of failure and not the error's own text, which can
    quote the file.
    """
    try:
        # Read as bytes, so that Python's own rules for source files apply:
        # UTF-8 unless a byte-order mark or a coding line says otherwise, and
        # never the locale's encoding.
        with open(path, "rb") as fh:
            return ast.parse(fh.read())
    except OSError as e:
        reason = e.strerror or "cannot be read"
    except SyntaxError as e:
        reason = f"syntax error at line {e.lineno}"
    except RecursionError:
        reason = "nested too deeply to parse"
    except (ValueError, MemoryError) as e:
        # A NUL byte in the source is a ValueError.
        reason = type(e).__name__
    print(f"# skipped {_quoted(path)}: {reason}", file=sys.stderr)
    return None


def _defs(tree: ast.Module) -> Dict[str, int]:
    """Return a module's top-level function and assigned names with their lines."""
    out = {}
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            out[node.name] = node.lineno
        elif isinstance(node, ast.Assign):
            for t in node.targets:
                if isinstance(t, ast.Name):
                    out.setdefault(t.id, node.lineno)
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            out.setdefault(node.target.id, node.lineno)
    return out


def _module_stem(src: str, module: Optional[str], level: int) -> str:
    """
    Return the path (without ``.py``) that an import refers to.

    Absolute imports resolve from the current directory; relative imports
    (``level`` > 0) resolve from the importing file's package.
    """
    base = ""
    if level:
        base = os.path.dirname(src)
        for _ in range(level - 1):
            base = os.path.dirname(base)
    parts = module.split(".") if module else []
    return os.path.join(base, *parts) if (base or parts) else "."


def _dotted(node: ast.AST) -> Optional[str]:
    """Return ``a.b.c`` for a Name/Attribute chain, else None."""
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        inner = _dotted(node.value)
        return f"{inner}.{node.attr}" if inner else None
    return None


def _local_names(fn: ast.AST) -> Set[str]:
    """Return a function's parameters and assigned names, skipping nested scopes."""
    a = fn.args
    names = {
        x.arg for x in a.posonlyargs + a.args + a.kwonlyargs + [a.vararg, a.kwarg] if x
    }
    todo = list(ast.iter_child_nodes(fn))
    while todo:
        n = todo.pop()
        if isinstance(n, ast.Name) and not isinstance(n.ctx, ast.Load):
            names.add(n.id)
        elif not isinstance(
            n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef, ast.Lambda)
        ):
            todo.extend(ast.iter_child_nodes(n))
    return names


def _default_callers() -> List[str]:
    """Return git-tracked .py files under cwd, or all .py files outside git."""
    try:
        # -z ends each path with NUL and turns off git's quoting, so a path
        # with a space or a non-ASCII character comes back as one whole name.
        # The output is read as bytes and decoded the way file names are, so
        # a name that isn't valid in the locale's encoding still opens.
        out = subprocess.run(
            ["git", "ls-files", "-z", "--", "*.py"], capture_output=True, check=True
        ).stdout
        return [os.fsdecode(f) for f in out.split(b"\0") if f]
    except (OSError, subprocess.CalledProcessError):
        return glob.glob("**/*.py", recursive=True)


def main() -> None:
    """Parse arguments and print the cross-area call map."""
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("files", nargs="+")
    p.add_argument("--split", action="append", default=[])
    p.add_argument("--callers", nargs="*", default=None)
    a = p.parse_args()

    files = []
    for f in dict.fromkeys(_norm(f) for f in a.files):
        # A FILE's path is printed as its area's label, so one with a control
        # character in it is skipped. A FILE also stays under the current
        # directory, like a default caller: a symlink in the repository must
        # not get a file elsewhere read.
        if _skip_unprintable(f) or _skip_outside_cwd(f):
            continue
        # A FILE that isn't there is a mistyped argument, not a file to skip.
        if not os.path.isfile(f):
            p.error(f"FILE {_quoted(f)} is not a file")
        files.append(f)
    if not files:
        p.error("no FILE is left to map: each one was skipped")
    area_set = set(files)

    splits: Dict[str, List[int]] = {}
    for s in a.split:
        f, lines = s.rsplit(":", 1)
        f = _norm(f)
        if f not in area_set:
            p.error(
                f"--split file {_quoted(f)} is not one of the FILEs:"
                f" {', '.join(_quoted(x) for x in files)}"
            )
        splits[f] = sorted(int(x) for x in lines.split(","))

    # Label areas by basename, or by path when two FILEs share a basename.
    base_counts = collections.Counter(os.path.basename(f) for f in files)
    labels = {
        f: _quoted(os.path.basename(f) if base_counts[os.path.basename(f)] == 1 else f)
        for f in files
    }

    def _area(path: str, line: int) -> str:
        """Return the area label for a line in an area file."""
        if path not in splits:
            return labels[path]
        idx = sum(1 for b in splits[path] if line >= b)
        return f"{labels[path]}[{chr(ord('A') + idx)}]"

    # (defining file, name) -> line. Keyed by file so the same name defined in
    # two areas stays distinct; uses are resolved through imports.
    # An area file is parsed once, here; one that can't be parsed has no
    # names to map, and the rest of the map is still built.
    area_trees = {f: _parse(f) for f in files}
    defs: Dict[Tuple[str, str], int] = {}
    for f, tree in area_trees.items():
        if tree is not None:
            for name, line in _defs(tree).items():
                defs[(f, name)] = line

    def _area_file(stem: str) -> Optional[str]:
        """Return the area file a module stem points to, if any."""
        for cand in (_norm(stem + ".py"), _norm(os.path.join(stem, "__init__.py"))):
            if cand in area_set:
                return cand
        return None

    callers = list(files)
    globs = (
        _default_callers()
        if a.callers is None
        else [c for g in a.callers for c in glob.glob(g, recursive=True)]
    )
    seen = set(callers)
    for named in globs:
        c = _norm(named)
        if c not in seen and c.endswith(".py"):
            # Seen from here on, whether it is kept or skipped, so that two
            # globs matching one file give one note.
            seen.add(c)
            # A caller's path is printed in the call map, so one that can't
            # be printed whole is skipped, wherever it was named.
            if _skip_unprintable(c):
                continue
            # Callers stay under the current directory: a symlink that
            # resolves outside it is not followed. Files elsewhere are
            # scanned only when a --callers glob itself points there, so a
            # match that is named under the current directory, by whatever
            # spelling, and lies outside it through a link, is skipped too.
            if (a.callers is None or _named_under_cwd(named)) and (
                _skip_outside_cwd(c)
            ):
                continue
            callers.append(c)

    uses = collections.defaultdict(list)
    for src in callers:
        tree = area_trees[src] if src in area_trees else _parse(src)
        if tree is None:
            continue

        # Dotted module aliases (``import pkg.mod as alias``, ``from pkg import
        # mod``) that point at an area file, so ``alias.func()`` counts as a use
        # but ``args.func`` does not. Bare names count only if imported from an
        # area file (or used in the defining file itself), so a local variable
        # that shares a function's name in another file is not reported.
        mod_aliases: Dict[str, str] = {}  # local dotted name -> area file
        imported: Dict[str, Tuple[str, str]] = {}  # local name -> (file, name)
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for al in node.names:
                    f = _area_file(_module_stem(src, al.name, 0))
                    if f:
                        mod_aliases[al.asname or al.name] = f
            elif isinstance(node, ast.ImportFrom):
                stem = _module_stem(src, node.module, node.level)
                mod_file = _area_file(stem)
                for al in node.names:
                    if al.name == "*":
                        if mod_file:
                            print(
                                f"# {_quoted(src)}:{node.lineno}: star import from"
                                f" {_quoted(mod_file)}; its names are not tracked",
                                file=sys.stderr,
                            )
                        continue
                    sub_file = _area_file(os.path.join(stem, al.name))
                    if sub_file:
                        mod_aliases[al.asname or al.name] = sub_file
                    elif mod_file:
                        imported[al.asname or al.name] = (mod_file, al.name)

        class V(ast.NodeVisitor):
            def __init__(self) -> None:
                self.stack: List[Tuple[str, int]] = []
                self.local_names: List[Set[str]] = []  # per enclosing function

            def _scope(self, n: ast.AST) -> None:
                self.stack.append((n.name, n.lineno))
                self._visit_with_locals(n)
                self.stack.pop()

            def _visit_with_locals(self, n: ast.AST) -> None:
                is_cls = isinstance(n, ast.ClassDef)
                self.local_names.append(set() if is_cls else _local_names(n))
                self.generic_visit(n)
                self.local_names.pop()

            visit_FunctionDef = visit_AsyncFunctionDef = visit_ClassDef = _scope
            visit_Lambda = _visit_with_locals

            def _use(self, dfile: str, name: str, lineno: int) -> None:
                if (dfile, name) not in defs:
                    return
                dline = defs[(dfile, name)]
                # Attribute the use to the area of its enclosing top-level def.
                at = self.stack[0][1] if self.stack else lineno
                if src in area_set and _area(src, at) == _area(dfile, dline):
                    return
                where = "/".join(s[0] for s in self.stack) or "module"
                uses[(dfile, name)].append((src, where, lineno))

            def visit_Name(self, n: ast.Name) -> None:
                # Skip assignments, and locals that share a function's name.
                if not isinstance(n.ctx, ast.Load) or any(
                    n.id in s for s in self.local_names
                ):
                    return
                if n.id in imported:
                    self._use(*imported[n.id], n.lineno)
                elif src in area_set:
                    self._use(src, n.id, n.lineno)

            def visit_Attribute(self, n: ast.Attribute) -> None:
                # Catches module-alias calls like ``constraint_res.get_x()``.
                mod = _dotted(n.value)
                if mod in mod_aliases:
                    self._use(mod_aliases[mod], n.attr, n.lineno)
                    return
                self.generic_visit(n)

        try:
            V().visit(tree)
        except RecursionError:
            print(
                f"# {_quoted(src)}: nested too deeply to scan in full;"
                " some of its calls may be missing",
                file=sys.stderr,
            )

    for (f, name), line in sorted(defs.items(), key=lambda kv: (kv[0][0], kv[1])):
        u = uses[(f, name)]
        if u:
            # One entry per calling function, so a name used many times in one
            # place cannot crowd its other callers out of the line.
            lines_by_caller: Dict[Tuple[str, str], List[int]] = {}
            for src, where, lineno in u:
                lines_by_caller.setdefault((src, where), []).append(lineno)
            shown = ", ".join(
                f"{_quoted(src)}:{min(ls)}({where})"
                + (f" x{len(ls)}" if len(ls) > 1 else "")
                for (src, where), ls in lines_by_caller.items()
            )
            print(f"{_area(f, line)}:{line} {name}  <-  {shown}")


if __name__ == "__main__":
    main()
