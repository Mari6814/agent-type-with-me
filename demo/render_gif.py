#!/usr/bin/env python3
"""Render tmux pane captures into an animated GIF for the README showcase.

Each frame file is a plain-text capture of the real nvim TUI plus one
trailing "@@CURSOR line col" marker recorded from the live session state.
Consecutive identical frames are collapsed (their durations merge). The
renderer adds what plain captures cannot carry: a terminal-style cursor
block, the background tints of the agent's declared region and of the
human's not-yet-processed changes, and color-coded agent annotations.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

BG = (24, 24, 27)
FG = (210, 210, 210)
AGENT_COLOR = (120, 200, 120)  # lines carrying the @agent marker
INTERRUPTED_COLOR = (240, 90, 90)  # red: the agent was interrupted
REGION_BG = (38, 50, 64)  # the agent's declared working section
PENDING_BG = (58, 47, 28)  # human changes the agent has not processed yet
PENDING_FG = (224, 175, 104)
CURSOR_COLOR = (245, 245, 245)
DIM = (95, 95, 95)  # the ~ filler lines
RULER_COLOR = (140, 140, 140)  # ruler + status line

PAD = 14
FONT_SIZE = 15
LINE_H = 20
FRAME_MS = 350
LAST_MS = 3000

FONT_PATHS = [
    "/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/dejavu/DejaVuSansMono-Bold.ttf",
]

NUM_PREFIX = re.compile(r"^ *\d+ ")
REGION_LABEL = re.compile(r"@agent section (\d+)-(\d+)")


def load_font() -> ImageFont.FreeTypeFont:
    """Load a monospace TTF, falling back to the builtin bitmap font."""
    for path in FONT_PATHS:
        if Path(path).exists():
            return ImageFont.truetype(path, FONT_SIZE)
    return ImageFont.load_default()


def parse_frame(raw: str) -> tuple[str, int, int]:
    """Split a capture into screen text and its recorded cursor position."""
    lines = raw.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    cur_line, cur_col = 0, 0
    if lines and lines[-1].startswith("@@CURSOR "):
        marker = lines.pop().split()
        try:
            cur_line, cur_col = int(marker[1]), int(marker[2])
        except (IndexError, ValueError):
            cur_line, cur_col = 0, 0
    return "\n".join(lines), cur_line, cur_col


def line_color(line: str) -> tuple[int, int, int]:
    """Pick a color for one screen line to make the story readable."""
    if "(interrupted)" in line:
        return INTERRUPTED_COLOR
    if "@agent" in line:
        return AGENT_COLOR
    if "•" in line:
        return PENDING_FG
    if line.startswith("~") or set(line) == {"~"}:
        return DIM
    if "RECORDING.md" in line:
        return RULER_COLOR
    return FG


def render(
    text: str,
    cursor: tuple[int, int],
    font: ImageFont.FreeTypeFont,
    dims: tuple[int, int, int],
) -> Image.Image:
    """Render one captured screen to an RGB image with overlays."""
    char_w, width, height = dims
    rows = text.split("\n")
    region = REGION_LABEL.search(text)
    img = Image.new("RGB", (width, height), BG)
    draw = ImageDraw.Draw(img)
    for y, line in enumerate(rows):
        line_no = y + 1
        bg = BG
        if region and int(region[1]) <= line_no <= int(region[2]):
            bg = REGION_BG
        if "•" in line[:6]:
            bg = PENDING_BG
        if bg != BG:
            y0 = PAD + y * LINE_H
            draw.rectangle([0, y0, width - 1, y0 + LINE_H - 3], fill=bg)
        draw.text((PAD, PAD + y * LINE_H), line.rstrip(), font=font, fill=line_color(line))
    # terminal-style cursor block at the recorded position
    cur_line, cur_col = cursor
    if cur_line > 0 and cur_line <= len(rows):
        gutter = m.end() if (m := NUM_PREFIX.match(rows[0])) else 0
        x = PAD + gutter + int(cur_col * char_w)
        y = PAD + (cur_line - 1) * LINE_H
        draw.rectangle([x, y + 2, x + char_w - 2, y + LINE_H - 4], outline=CURSOR_COLOR, width=2)
    return img


def main() -> int:
    """Read the frames dir, dedupe, render, and write the GIF."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("frames", type=Path, help="directory of f*.txt captures")
    parser.add_argument("out", type=Path, help="output GIF path")
    args = parser.parse_args()

    paths = sorted(p for p in args.frames.iterdir() if p.name.endswith(".txt"))
    if not paths:
        raise SystemExit(f"no frames in {args.frames}")

    frames = [parse_frame(p.read_text(encoding="utf-8")) for p in paths]
    kept: list[tuple[str, int, int]] = []
    for frame in frames:
        if kept and kept[-1] == frame:
            continue
        kept.append(frame)

    cols = 0
    for text, _cur_line, _cur_col in kept:
        for line in text.split("\n"):
            cols = max(cols, len(line))
    rows = max(len(text.split("\n")) for text, _cur_line, _cur_col in kept)

    font = load_font()
    char_w = max(font.getlength("M"), 6)
    width = PAD * 2 + int(cols * char_w) + 2
    height = PAD * 2 + rows * LINE_H + 2

    images = [render(t, (c, k), font, (int(char_w), width, height)) for t, c, k in kept]
    durations = [FRAME_MS] * len(images)
    durations[-1] = LAST_MS

    images[0].save(
        args.out,
        save_all=True,
        append_images=images[1:],
        duration=durations,
        loop=0,
        optimize=True,
    )
    size = args.out.stat().st_size
    print(
        f"gif: {args.out} — {len(paths)} captures, {len(images)} unique frames, "
        f"{size / 1024:.0f} KiB, {width}x{height}px"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
