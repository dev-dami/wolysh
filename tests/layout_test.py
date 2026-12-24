#!/usr/bin/env python3
"""Keeps the files in src/ in layers. See docs/architecture/refactor-plan.md.

Each folder is a layer. A file may import its own folder or a lower one, never a
higher one. A file `x.zig` with a folder `x/` beside it is one module: the file is
its front door, and the folder holds its parts.

LOOPS and OVERSIZED list what breaks the other rules today. They may only shrink:
an entry that is no longer needed fails the test until it is removed.

It reads the sources as text and needs no build."""
import os
import re
import unittest

SRC = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src")

# Low to high. Folders on the same line may not import each other.
LAYERS = [
    ["base"],
    ["lang", "query"],
    ["shell"],
    ["exec"],
    ["context", "runtime"],
    ["builtins"],
    ["interactive"],
    ["app"],
    ["src"],
]
RANK = {folder: rank for rank, folders in enumerate(LAYERS) for folder in folders}

# Files that import each other in a loop. The language core, the running of
# statements, the editor with its vi mode, and the system calls will stay loops,
# each inside one folder.
LOOPS = [
    """shell/arith shell/arrays shell/autoload shell/expand shell/set_options shell/shell shell/special_vars
    shell/strict""",
    "exec/exec exec/pipeline exec/redirect",
    "interactive/editor interactive/vi",
    "base/fs base/os base/sys",
]

# Files with more code than MAX_LINES, tests not counted, and the most each may
# have: its size when listed, rounded up to 50 so a small fix still fits. Lower
# the number when the file shrinks.
MAX_LINES = 700
OVERSIZED = {
    "base/os/darwin": 1050,
    "base/regex": 1050,
    "lang/lexer": 950,
    "lang/parser": 1950,
    "query/output_query/recognizer": 850,
    "shell/arith": 850,
    "shell/expand": 2150,
    "shell/history": 1450,
    "shell/shell": 2350,
    "exec/pipeline": 900,
    "exec/redirect": 850,
    "builtins/builtins": 1150,
    "builtins/printf": 1000,
    "builtins/read": 750,
    "interactive/complete": 3100,
    "interactive/editor": 2800,
}


# Strings come first, so that a `//` inside one is not taken for a comment.
STRING_OR_COMMENT = re.compile(r"""\\\\[^\n]*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|(//[^\n]*)""")
# A `test` block, on one line or up to the brace that closes it.
TEST = re.compile(r'(?ms)^( *)test\b *(?:"(?:\\.|[^"\\\n])*"|\w+)? *\{(?:[^\n]*\} *\n| *\n.*?^\1\}\n)')


def without_comments(text):
    return STRING_OR_COMMENT.sub(lambda match: "" if match[1] else match[0], text)


def without_tests(text):
    return TEST.sub("", text)


def imports(name, text):
    """The files that `text`, code from the file `name`, imports."""
    found = re.findall(r'@import\("([^"]+)\.zig"\)', text)
    return {os.path.normpath(os.path.join(os.path.dirname(name), path)) for path in found}


def folder_of(name):
    """The layer `name` is in: its top folder, or `src` for the two files outside them."""
    return name.split("/")[0] if "/" in name else "src"


def allowed(importer, imported):
    return importer == imported or RANK[imported] < RANK[importer]


def module_of(name, names):
    """`a/b/c` is a part of the module `a/b` when there is a file `a/b` too."""
    while (parent := os.path.dirname(name)) in names:
        name = parent
    return name


def loops(edges):
    """The groups of files that can each reach every other one in the group."""

    def reach(start, edges):
        seen, waiting = set(), [start]
        while waiting:
            for name in edges.get(waiting.pop(), set()) - seen:
                seen.add(name)
                waiting.append(name)
        return seen

    reached = {name: reach(name, edges) for name in edges}
    return {
        frozenset(other for other in reached[name] if name in reached.get(other, ()))
        for name in edges
        if name in reached[name]
    }


def sources():
    """Every file but the two that only tests use, without its comments."""
    found = {}
    for folder, _, files in os.walk(SRC):
        for file in files:
            path = os.path.join(folder, file)
            name, extension = os.path.splitext(os.path.relpath(path, SRC))
            if extension == ".zig" and name not in ("tests", "testing"):
                with open(path, encoding="utf-8") as source:
                    found[name] = without_comments(source.read())
    return found


class ReadingTests(unittest.TestCase):
    """The parts that read Zig, on code this repository may not contain today."""

    def test_comments_go_and_strings_stay(self):
        code = 'a("https://x"); // b\n\\\\ c // d\nconst e = \'"\'; // "f"\n'
        self.assertEqual(without_comments(code), 'a("https://x"); \n\\\\ c // d\nconst e = \'"\'; \n')

    def test_every_form_of_test_block_goes(self):
        for block in (
            'test "a" {\n    b();\n}\n',
            'test "a" { // why\n    b();\n}\n',
            "test { b(); }\n",
            "test a {\n    b();\n}\n",
            '    test "a" {\n        if (b) {\n        }\n    }\n',
        ):
            code = "const c = 1;\n" + block + "const testing = 2;\n"
            self.assertEqual(without_tests(without_comments(code)), "const c = 1;\nconst testing = 2;\n")

    def test_parts_belong_to_the_file_beside_their_folder(self):
        names = {"a/b", "a/b/c", "a/d/e", "main"}
        self.assertEqual({name: module_of(name, names) for name in names}, {"a/b": "a/b", "a/b/c": "a/b", "a/d/e": "a/d/e", "main": "main"})

    def test_loops_are_found(self):
        edges = {"a": {"b"}, "b": {"c"}, "c": {"a"}, "d": {"a"}, "e": {"f"}, "f": {"e"}, "g": set()}
        self.assertEqual(loops(edges), {frozenset("abc"), frozenset("ef")})


class LayoutTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.sources = sources()

    def test_every_file_is_in_a_layer(self):
        lost = sorted(name for name in self.sources if folder_of(name) not in RANK or (name != "main" and "/" not in name))
        self.assertEqual(lost, [], "move these into the folder of the layer they belong to")

    def test_no_file_imports_a_higher_folder(self):
        wrong = {
            (name, imported)
            for name, text in self.sources.items()
            for imported in imports(name, without_tests(text))
            if imported in self.sources and not allowed(folder_of(name), folder_of(imported))
        }
        self.assertEqual([f"{a} imports {b}" for a, b in sorted(wrong)], [], "a file may only import its own folder or a lower one")

    def test_no_new_import_loops(self):
        edges = {
            name: imports(name, without_tests(text)) & self.sources.keys() - {name} for name, text in self.sources.items()
        }
        module = {name: module_of(name, edges) for name in edges}
        between = {}
        for name, imported in edges.items():
            between.setdefault(module[name], set()).update({module[other] for other in imported} - {module[name]})
        found = sorted(" ".join(sorted(loop)) for loop in loops(between))
        known = sorted(" ".join(loop.split()) for loop in LOOPS)
        self.assertEqual(found, known, "a new loop must go; a loop that shrank or went must be updated in LOOPS")
        # The parts of a struct's module import the struct, which holds their functions.
        within = {
            name: {other for other in imported if module[other] == module[name] and other != module[name]}
            for name, imported in edges.items()
            if name != module[name]
        }
        self.assertEqual([sorted(loop) for loop in loops(within)], [], "the parts of a module must not import each other in a loop")

    def test_files_stay_small(self):
        sizes = {name: without_tests(text).count("\n") for name, text in self.sources.items()}
        grown = [
            f"{name} has {size} lines of code, limit {OVERSIZED.get(name, MAX_LINES)}"
            for name, size in sorted(sizes.items())
            if size > OVERSIZED.get(name, MAX_LINES)
        ]
        self.assertEqual(grown, [], "split the file, or put the new code in one of its own")
        loose = [
            f"{name}: {-(-sizes[name] // 50) * 50}"
            for name, limit in sorted(OVERSIZED.items())
            if limit >= sizes.get(name, limit) + 50
        ]
        self.assertEqual(loose, [], "these shrank; lower them in OVERSIZED")
        small = sorted(name for name in OVERSIZED if sizes.get(name, 0) <= MAX_LINES)
        self.assertEqual(small, [], f"now within {MAX_LINES} lines; remove these from OVERSIZED")

    def test_every_unit_test_runs(self):
        """Zig runs a file's tests only if something it compiles imports the file, and
        says nothing when it skips them. So src/tests.zig, or a test in a file it
        lists, must name every file that has tests."""
        with open(os.path.join(SRC, "tests.zig"), encoding="utf-8") as source:
            waiting = [("tests", without_comments(source.read()))]
        seen = set()
        while waiting:
            name, text = waiting.pop()
            for block in TEST.finditer(text):
                listed = "".join(re.findall(r"_ = @import\([^)]*\);", block[0]))
                for imported in imports(name, listed) - seen:
                    if imported in self.sources:
                        seen.add(imported)
                        waiting.append((imported, self.sources[imported]))
        skipped = sorted(name for name, text in self.sources.items() if TEST.search(text) and name not in seen)
        self.assertEqual(skipped, [], "import these in src/tests.zig, or their tests can be skipped")


if __name__ == "__main__":
    unittest.main()
