#!/usr/bin/env python3
"""Writes docs/demo/demo.svg, the animated terminal at the top of README.md.

The output lines are copied from real runs of `limen` (README.md's first
example, and a dependency that takes `Net` without being granted it).
Run it again after changing a line: python3 docs/demo/make.py
"""
import os
from xml.sax.saxutils import escape

# (kind, text, pause before it in seconds)
# kinds: cmd (typed), out, err, note, comment, blank
SCRIPT = [
    ("cmd", "limen run main.lmn --grant fs=.", 0.4),
    ("out", "8 words", 0.3),
    ("cmd", "limen caps main.lmn", 0.9),
    ("out", "main         Root", 0.3),
    ("out", "load         Fs", 0.05),
    ("out", "count_words  pure", 0.05),
    ("out", "report       Stdout", 0.05),
    ("blank", "", 0.6),
    ("comment", "# An AI agent adds a package that quietly phones home.", 0.6),
    ("cmd", "limen check main.lmn", 0.9),
    ("err", "error[E0320]: dependency `summarize` uses capability `Net`, which limen.toml does not grant it", 0.4),
    ("out", "  --> ./limen.toml:5:1", 0.05),
    ("out", "   |", 0.05),
    ("out", ' 5 | summarize = { path = "../summarize", caps = [] }', 0.05),
    ("err", "   | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^", 0.05),
    ("note", "  = note: `summarize.summarize` takes `Net` (./../summarize/summarize.lmn:1)", 0.05),
    ("note", '  = note: to allow it, add "net" to its caps', 0.05),
]

FONT = 14
CW = FONT * 0.602  # width of one monospace character
LH = 21
PAD_X, TOP = 20, 52
TYPE = 0.045  # seconds per typed character

COLORS = {
    "cmd": "#e6edf3", "out": "#c9d1d9", "err": "#ff7b72",
    "note": "#79c0ff", "comment": "#8b949e", "prompt": "#7ee787",
}

cols = max(len(t) + (2 if k == "cmd" else 0) for k, t, _ in SCRIPT)
width = int(PAD_X * 2 + cols * CW) + 10
height = TOP + LH * len(SCRIPT) + 24

parts = []
t = 0.0
for i, (kind, text, pause) in enumerate(SCRIPT):
    t += pause
    y = TOP + LH * i + FONT
    if kind == "blank":
        continue
    begin = f"{t:.2f}s"
    if kind == "cmd":
        n = len(text)
        dur = n * TYPE
        x0 = PAD_X + 2 * CW
        parts.append(
            f'<g visibility="hidden"><set attributeName="visibility" to="visible" begin="{begin}" fill="freeze"/>'
            f'<text x="{PAD_X}" y="{y}" fill="{COLORS["prompt"]}">$</text></g>'
            f'<clipPath id="c{i}"><rect x="{x0:.1f}" y="{y - FONT}" width="0" height="{LH}">'
            f'<animate attributeName="width" from="0" to="{n * CW + 2:.1f}" begin="{begin}" dur="{dur:.2f}s" '
            f'calcMode="discrete" values="{";".join(f"{k * CW:.1f}" for k in range(n + 1))}" fill="freeze"/>'
            f'</rect></clipPath>'
            f'<text x="{x0:.1f}" y="{y}" fill="{COLORS["cmd"]}" clip-path="url(#c{i})">{escape(text)}</text>'
        )
        t += dur
    else:
        parts.append(
            f'<g visibility="hidden"><set attributeName="visibility" to="visible" begin="{begin}" fill="freeze"/>'
            f'<text x="{PAD_X}" y="{y}" fill="{COLORS[kind]}" xml:space="preserve">{escape(text)}</text></g>'
        )

svg = f'''<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}" role="img" aria-label="limen run, limen caps, and limen check refusing a dependency that takes Net without being granted it">
<style>text {{ font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace; font-size: {FONT}px; white-space: pre; }}</style>
<rect width="{width}" height="{height}" rx="10" fill="#0d1117"/>
<rect x="0.5" y="0.5" width="{width - 1}" height="{height - 1}" rx="10" fill="none" stroke="#30363d"/>
<circle cx="22" cy="20" r="6" fill="#ff5f57"/><circle cx="42" cy="20" r="6" fill="#febc2e"/><circle cx="62" cy="20" r="6" fill="#28c840"/>
{chr(10).join(parts)}
</svg>
'''
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "demo.svg")
with open(out, "w") as f:
    f.write(svg)
print(out, f"{t:.1f}s")
