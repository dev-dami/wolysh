#!/usr/bin/env python3
"""Draw the README's benchmark charts from the saved `compare.py` results.

    python3 benchmarks/chart.py --sans Figtree.ttf --serif SourceSerif4.ttf

Writes assets/benchmarks-linux-*.svg and assets/benchmarks-macos-*.svg, each for
a light and a dark page. Text becomes outlines, because GitHub does not load
fonts for an SVG image. That is the only reason this script needs fonttools; the
fonts are both under the OFL.
"""

import argparse
import json
import os
import re
from pathlib import Path

from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

ROOT = Path(__file__).resolve().parent.parent
WIDTH = 1000
MARGIN, GUTTER, TOP = 24, 64, 112
COLUMN = (WIDTH - 2 * MARGIN - GUTTER) / 2
PANEL, HEADING, ROW, BAR = 150, 24, 25, 15
NAMES, VALUES = 66, 66
SHELLS = {"wsh": "wolysh", "fish": "fish", "bash": "Bash", "zsh": "zsh"}

# Every job in the suite, whatever the result.
JOBS = [
    ("startup", "Start and exit"),
    ("first_command", "Open a terminal, run a command"),
    ("loop", "Loop, {items:,} steps"),
    ("functions", "{calls:,} function calls"),
    ("glob", "Match {files:,} files, 10 times"),
    ("substitution", "200 command substitutions"),
    ("pipelines", "40 two-program pipelines"),
    ("commands", "Start 100 programs"),
]
RESULTS = {"linux": "results-shells-linux-x86_64.json", "macos": "results-shells-macos-arm64.json"}
THEMES = {
    "light": dict(ink="#141413", soft="#5e5d59", wsh="#d97757", rest="#b0aea5"),
    "dark": dict(ink="#faf9f5", soft="#b0aea5", wsh="#d97757", rest="#5e5d59"),
}


class Face:
    """One font weight. Each glyph is defined once and placed with <use>."""

    def __init__(self, key, path, **axes):
        font = TTFont(path)
        limits = {a.axisTag: axes.get(a.axisTag, a.defaultValue) for a in font["fvar"].axes}
        font = instantiateVariableFont(font, limits)
        self.key = key
        self.glyphs = font.getGlyphSet()
        self.cmap = font.getBestCmap()
        self.em = font["head"].unitsPerEm
        self.used = {}

    def draw(self, text, x, y, size, fill, anchor="middle", turn=False):
        scale = size / self.em
        width = sum(self.glyphs[self.cmap[ord(c)]].width for c in text)
        at = {"start": 0, "middle": -width / 2, "end": -width}[anchor]
        spin = " rotate(-90)" if turn else ""
        out = [f'<g fill="{fill}" transform="translate({x:g} {y:g}){spin} scale({scale:.5f} -{scale:.5f})">']
        for c in text:
            name = self.cmap[ord(c)]
            pen = SVGPathPen(self.glyphs, ntos=lambda v: str(round(v)))
            self.glyphs[name].draw(pen)
            if pen.getCommands():
                self.used[f"{self.key}{ord(c)}"] = pen.getCommands()
                out.append(f'<use href="#{self.key}{ord(c)}" x="{at:.0f}"/>')
            at += self.glyphs[name].width
        return "".join(out) + "</g>"

    def defs(self):
        return "".join(f'<path id="{key}" d="{d}"/>' for key, d in sorted(self.used.items()))


def bar(x, y, width, fill):
    r = min(4, width / 2)
    return (
        f'<path fill="{fill}" d="M{x:g} {y:g}h{width - r:.1f}q{r:g} 0 {r:g} {r:g}v{BAR - 2 * r:g}'
        f'q0 {r:g}-{r:g} {r:g}h-{width - r:.1f}z"/>'
    )


def milliseconds(value):
    return f"{value:.0f}" if value >= 9.95 else f"{value:.1f}"


def versions_of(data):
    numbers = {shell: re.search(r"[0-9]+([.][0-9]+)+", data["versions"][shell])[0] for shell in SHELLS}
    # Built from a checkout that is newer than the release it names.
    if data.get("commit"):
        numbers["wsh"] = f"at commit {data['commit']} (after {numbers['wsh']})"
    return ", ".join(f"{name} {numbers[shell]}" for shell, name in SHELLS.items())


def chart(data, system, theme, title, plain, serif):
    c = THEMES[theme]
    rows = [(label.format(**data), data["results"][key]["median_ms"]) for key, label in JOBS]
    height = TOP + PANEL * ((len(rows) + 1) // 2) + 44
    described = "; ".join(
        f"{label}: " + ", ".join(f"{name} {milliseconds(median[shell])} ms" for shell, name in SHELLS.items())
        for label, median in rows
    )
    out = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {WIDTH} {height}" role="img" aria-labelledby="t d">',
        '<title id="t">The same jobs in wolysh, fish, Bash and zsh</title>',
        f'<desc id="d">Median milliseconds, shorter is better. {described}.</desc>',
        title.draw(f"Eight jobs, four shells, on {'a Mac' if system == 'macos' else 'Linux'}", MARGIN, 38, 30, c["ink"], "start"),
        serif.draw("Median milliseconds. Shorter is better. Each job has its own scale.", MARGIN, 68, 19, c["soft"], "start"),
    ]
    for i, (label, median) in enumerate(rows):
        x = MARGIN + (i % 2) * (COLUMN + GUTTER)
        y = TOP + (i // 2) * PANEL
        out.append(title.draw(label, x, y + 6, 18, c["ink"], "start"))
        room = COLUMN - NAMES - VALUES
        for j, (shell, name) in enumerate(SHELLS.items()):
            top = y + HEADING + j * ROW - 4
            width = room * median[shell] / max(median.values())
            own = shell == "wsh"
            face, ink = (title, c["ink"]) if own else (plain, c["soft"])
            out.append(face.draw(name, x, top + 13, 16, ink, "start"))
            # Bold is the fastest, whichever shell it is, and any too close to it to call.
            best = median[shell] <= 1.1 * min(median.values())
            face, ink = (title, c["ink"]) if best else (plain, c["soft"])
            out.append(bar(x + NAMES, top, width, c["wsh"] if own else c["rest"]))
            out.append(face.draw(milliseconds(median[shell]), x + NAMES + width + 8, top + 13, 16, ink, "start"))
    machine = f"a {data['machine']} ({data['cpu_count']} vCPUs, {'Apple silicon' if system == 'macos' else 'x86_64'})"
    for line, text in enumerate((
        f"{versions_of(data)}. Bold is fastest, or within 10% of it.",
        f"{data['runs']} runs each on {machine}, configuration files off, start-up included.",
    )):
        out.append(serif.draw(text, MARGIN, height - 32 + 20 * line, 15, c["soft"], "start"))
    out.insert(3, "<defs>" + "".join(face.defs() for face in (title, plain, serif)) + "</defs>")
    out.append("</svg>")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sans", required=True, help="Figtree variable font")
    parser.add_argument("--serif", required=True, help="Source Serif 4 variable font")
    args = parser.parse_args()

    faces = (
        Face("b", args.sans, wght=600),
        Face("m", args.sans, wght=500),
        Face("s", args.serif, wght=400, opsz=16),
    )
    for system, results in RESULTS.items():
        data = json.loads((ROOT / "benchmarks" / results).read_text())
        for theme in THEMES:
            path = ROOT / f"assets/benchmarks-{system}-{theme}.svg"
            path.write_text(chart(data, system, theme, *faces))
            print(os.path.relpath(path))


if __name__ == "__main__":
    main()
