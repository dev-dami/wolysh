#!/usr/bin/env python3
"""Keeps the files in src/ in layers. See docs/architecture/refactor-plan.md.

Each folder is a layer. A file may import its own folder or a lower one, never a
higher one.

WRONG_WAY and OVERSIZED list what breaks the rules today. They may only shrink:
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

# The importing file, then what it should not import.
WRONG_WAY = {
    ("lang/parser", "builtins/test"),
    ("shell/expand", "exec/procsub"),
    ("shell/expand", "interactive/prompt"),
    ("exec/command_suggest", "builtins/builtins"),
    ("exec/exec", "interactive/session"),
    ("exec/command", "builtins/builtins"),
    ("exec/conditional", "builtins/test"),
    ("exec/pipeline", "interactive/session"),
    ("runtime/runs", "builtins/out"),
    ("runtime/sessions", "interactive/editor"),
    ("runtime/sessions", "interactive/prompt"),
    ("builtins/complete", "interactive/complete"),
}

# Files with more code than MAX_LINES, tests not counted, and the most each may
# have: its size when listed, rounded up to 50 so a small fix still fits. Lower
# the number when the file shrinks.
MAX_LINES = 700
OVERSIZED = {
    "base/os/darwin": 1050,
    "base/proc": 1150,
    "base/regex": 1050,
    "lang/lexer": 950,
    "lang/parser": 1950,
    "query/output_query": 2550,
    "shell/arith": 850,
    "shell/expand": 2150,
    "shell/history": 1450,
    "shell/shell": 2350,
    "exec/exec": 1000,
    "exec/pipeline": 900,
    "exec/redirect": 850,
    "context/workspace": 1250,
    "runtime/runs": 1350,
    "runtime/sessions": 950,
    "builtins/builtins": 1300,
    "builtins/out": 950,
    "builtins/printf": 1000,
    "builtins/read": 750,
    "interactive/complete": 3100,
    "interactive/editor": 2800,
    "main": 800,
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


def sources():
    """Every file but the list of tests, without its comments."""
    found = {}
    for folder, _, files in os.walk(SRC):
        for file in files:
            path = os.path.join(folder, file)
            name, extension = os.path.splitext(os.path.relpath(path, SRC))
            if extension == ".zig" and name != "tests":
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
        new = [f"{a} imports {b}" for a, b in sorted(wrong - WRONG_WAY)]
        self.assertEqual(new, [], "a file may only import its own folder or a lower one")
        self.assertEqual(sorted(WRONG_WAY - wrong), [], "fixed; remove these from WRONG_WAY")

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
