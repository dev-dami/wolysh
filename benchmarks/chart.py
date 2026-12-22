#!/usr/bin/env python3
"""Draw the README's benchmark chart from a `shell_bench.py --json` result.

    python3 benchmarks/chart.py --sans Figtree.ttf --serif SourceSerif4.ttf

Writes assets/benchmarks-light.svg and assets/benchmarks-dark.svg. Text becomes
outlines, because GitHub does not load fonts for an SVG image. That is the only
reason this script needs fonttools; the fonts are both under the OFL.
"""

import argparse
import json
import os
from pathlib import Path

from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

ROOT = Path(__file__).resolve().parent.parent
WIDTH, HEIGHT = 1000, 560
LEFT, RIGHT, TOP, BASE = 78, 980, 132, 440

# Every shell workload in the suite, whatever the result.
WORKLOADS = [
    ("parallel_arithmetic", "Parallel", "loops"),
    ("arithmetic_loop", "Loop,", "{iterations:,} steps"),
    ("parallel_external", "Parallel", "commands"),
    ("startup", "Startup", ""),
    ("wait_next", "Background", "jobs"),
    ("pipelines", "40", "pipelines"),
    ("external_commands", "100", "commands"),
]
THEMES = {
    "light": dict(ink="#141413", soft="#5e5d59", grid="#ecebe4", wsh="#d97757", line="#87867f"),
    "dark": dict(ink="#faf9f5", soft="#b0aea5", grid="#2b2b29", wsh="#d97757", line="#87867f"),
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


def bar(x, top, width, fill):
    r = 5
    return (
        f'<path fill="{fill}" d="M{x} {BASE}V{top + r:.1f}q0-{r} {r}-{r}h{width - 2 * r}'
        f'q{r} 0 {r} {r}V{BASE}z"/>'
    )


def milliseconds(value):
    return f"{value:.0f}" if value >= 9.95 else f"{value:.1f}"


def chart(data, theme, title, plain, serif):
    c = THEMES[theme]
    results = data["results"]
    shell = data["versions"]["wsh"]
    bash = "Bash " + data["versions"]["bash"].split("version ")[1].split("(")[0]
    rows = [(results[key]["median_ms"], a, b.format(**data)) for key, a, b in WORKLOADS]

    def y(percent):
        return BASE - (BASE - TOP) * percent / 100

    described = "; ".join(
        f"{a} {b}".strip() + f": {milliseconds(m['wsh'])} ms against {milliseconds(m['bash'])} ms"
        for m, a, b in rows
    )
    out = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {WIDTH} {HEIGHT}" role="img" '
        'aria-labelledby="t d">',
        f"<title id=\"t\">Time taken by {shell}, as a percentage of {bash}</title>",
        f'<desc id="d">Lower is better. {described}.</desc>',
        title.draw("Shell benchmarks", WIDTH / 2, 38, 32, c["ink"]),
        serif.draw(f"Median time as a share of {bash}. Lower is better.", WIDTH / 2, 68, 19, c["soft"]),
    ]
    for tick in (0, 25, 50, 75, 100):
        if 0 < tick < 100:
            out.append(f'<path stroke="{c["grid"]}" d="M{LEFT} {y(tick):.1f}H{RIGHT}"/>')
        out.append(plain.draw(str(tick), LEFT - 12, y(tick) + 5, 15, c["ink"], "end"))
    out.append(plain.draw("TIME (% OF BASH)", 22, (TOP + BASE) / 2, 14, c["ink"], turn=True))

    slot = (RIGHT - LEFT) / len(rows)
    width = 64
    for i, (median, first, second) in enumerate(rows):
        middle = LEFT + slot * (i + 0.5)
        share = 100 * median["wsh"] / median["bash"]
        out.append(bar(middle - width / 2, y(share), width, c["wsh"]))
        # No room between a tall bar and the line: the label goes inside.
        inside = share > 85
        label_ink = THEMES["light"]["ink"] if inside else c["ink"]
        out.append(title.draw(f"{share:.0f}%", middle, y(share) + (24 if inside else -9), 18, label_ink))
        out.append(plain.draw(first, middle, BASE + 27, 16, c["ink"]))
        if second:
            out.append(plain.draw(second, middle, BASE + 47, 16, c["ink"]))
        note = f"{milliseconds(median['wsh'])} vs {milliseconds(median['bash'])} ms"
        out.append(serif.draw(note, middle, BASE + 72, 15, c["soft"]))
    # Bash is the yardstick, so it is a line and not seven equal bars.
    out.append(f'<path stroke="{c["line"]}" stroke-width="1.5" stroke-dasharray="6 4" d="M{LEFT} {y(100):.1f}H{RIGHT}"/>')
    out.append(plain.draw(bash, LEFT + 14, y(100) - 10, 16, c["ink"], "start"))
    out.append(f'<path stroke="{c["ink"]}" stroke-width="1.5" fill="none" d="M{LEFT} {TOP - 22}V{BASE}H{RIGHT}"/>')
    footer = f"{shell}, median of {data['runs']} runs on one {data['cpu_count']}-core Linux machine, start-up included."
    out.append(serif.draw(footer, WIDTH / 2, HEIGHT - 10, 15, c["soft"]))
    out.insert(3, "<defs>" + "".join(face.defs() for face in (title, plain, serif)) + "</defs>")
    out.append("</svg>")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--results", type=Path, default=ROOT / "benchmarks/results-linux-x86_64.json")
    parser.add_argument("--sans", required=True, help="Figtree variable font")
    parser.add_argument("--serif", required=True, help="Source Serif 4 variable font")
    args = parser.parse_args()

    data = json.loads(args.results.read_text())
    faces = (
        Face("b", args.sans, wght=600),
        Face("m", args.sans, wght=500),
        Face("s", args.serif, wght=400, opsz=16),
    )
    for theme in THEMES:
        path = ROOT / f"assets/benchmarks-{theme}.svg"
        path.write_text(chart(data, theme, *faces))
        print(os.path.relpath(path))


if __name__ == "__main__":
    main()
