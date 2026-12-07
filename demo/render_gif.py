#!/usr/bin/env python3
"""Render the recorder's frames (demo/rec_capture.sh) into an animated GIF.

A frame is a plain-text capture of the real nvim TUI followed by markers:
when it was taken, where nvim says the human's cursor and the agent's caret
are, and the caption the recording script set. The renderer draws what a
plain capture cannot carry: an orange block + "you" tag (left margin) for
the human's cursor, a green block + "agent" tag (right margin) for the
agent's caret, the tint of the
text the agent is typing, and a caption bar saying who does what. Frames
play at the speed they were recorded.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

BG = (24, 24, 27)
FG = (214, 214, 214)
DIM = (95, 95, 95)  # the ~ filler lines and the line numbers
YOU = (255, 160, 60)  # the human's cursor, tag and captions
AGENT = (110, 210, 120)  # the agent's caret, tag and captions
INTERRUPTED = (240, 90, 90)
REGION_BG = (34, 52, 40)  # the text the agent is typing right now
PENDING_BG = (60, 46, 24)  # the human's changes the agent has not handled
NOTE = (150, 190, 255)  # the agent's comment in the message line
BAR_BG = (40, 40, 46)

PAD = 16
FONT_SIZE = 17
LINE_H = 24
TAG_W = 74  # margins holding the "you" (left) and "agent" (right) tags
BAR_H = 44
MIN_MS = 40
LAST_MS = 3500

FONT_PATHS = [
    "/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
]
BOLD_PATHS = [
    "/usr/share/fonts/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
]

NUM_PREFIX = re.compile(r"^( *\d+ )")
REGION_LABEL = re.compile(r"@agent typing (\d+)-(\d+)")


@dataclass(frozen=True)
class Frame:
    """One recorded screen."""

    text: str
    at: float
    you: tuple[int, int]
    agent: tuple[int, int]
    caption: str

    def key(self) -> tuple[str, tuple[int, int], tuple[int, int], str]:
        """Return what makes two frames look the same."""
        return (self.text, self.you, self.agent, self.caption)


def load_font(paths: list[str], size: int) -> ImageFont.FreeTypeFont:
    """Load the first TTF that exists, else the builtin bitmap font."""
    for path in paths:
        if Path(path).exists():
            return ImageFont.truetype(path, size)
    return ImageFont.load_default()


def parse_frame(raw: str) -> Frame:
    """Split a capture into its screen text and markers."""
    lines = raw.split("\n")
    at, you, agent, caption = 0.0, (0, 0), (0, 0), ""
    while lines and (lines[-1] == "" or lines[-1].startswith("@@")):
        line = lines.pop()
        if line.startswith("@@T "):
            at = float(line[4:] or 0)
        elif line.startswith("@@PROBE "):
            parts = line.split()
            try:
                you = (int(parts[1]), int(parts[2]))
                agent = (int(parts[3]), int(parts[4]))
            except (IndexError, ValueError):
                pass
        elif line.startswith("@@CAPTION "):
            caption = line[len("@@CAPTION ") :]
    return Frame("\n".join(lines), at, you, agent, caption)


def line_color(line: str) -> tuple[int, int, int]:
    """Pick a color for one screen line."""
    if "(interrupted)" in line:
        return INTERRUPTED
    if line.startswith("agent: "):
        return NOTE
    if line.startswith("~") or set(line.strip()) == {"~"}:
        return DIM
    return FG


class Painter:
    """Draws frames of one fixed size."""

    def __init__(self, cols: int, rows: int) -> None:
        """Size the canvas for `cols` x `rows` terminal cells."""
        self.font = load_font(FONT_PATHS, FONT_SIZE)
        self.bold = load_font(BOLD_PATHS, FONT_SIZE)
        self.cap_font = load_font(BOLD_PATHS, FONT_SIZE + 2)
        self.char_w = max(int(self.font.getlength("M")), 6)
        self.rows = rows
        self.width = TAG_W + PAD + cols * self.char_w + PAD + TAG_W
        self.height = PAD + rows * LINE_H + PAD + BAR_H

    def xy(self, row: int, col: int) -> tuple[int, int]:
        """Top-left pixel of the 1-based terminal cell (row, col)."""
        return TAG_W + PAD + (col - 1) * self.char_w, PAD + (row - 1) * LINE_H

    def text_line(self, draw: ImageDraw.ImageDraw, y: int, line: str) -> None:
        """Draw one screen line, line numbers dimmed."""
        x, py = self.xy(y, 1)
        m = NUM_PREFIX.match(line)
        if m:
            draw.text((x, py), m[1], font=self.font, fill=DIM)
            x += len(m[1]) * self.char_w
            line = line[len(m[1]) :]
        draw.text((x, py), line.rstrip(), font=self.font, fill=line_color(line))

    def cursor(
        self,
        draw: ImageDraw.ImageDraw,
        rows: list[str],
        cell: tuple[int, int],
        color: tuple[int, int, int],
    ) -> None:
        """Draw a filled block on `cell`, its character redrawn on top."""
        row, col = cell
        if row < 1 or row > len(rows) or col < 1:
            return
        x, y = self.xy(row, col)
        draw.rectangle([x, y + 1, x + self.char_w - 1, y + LINE_H - 2], fill=color)
        line = rows[row - 1]
        if col <= len(line) and line[col - 1].strip():
            draw.text((x, y), line[col - 1], font=self.bold, fill=BG)

    def tag(
        self, draw: ImageDraw.ImageDraw, row: int, label: str, color: tuple, *, right: bool
    ) -> None:
        """Draw a colored pill on `row`, in the left or the right margin."""
        if row < 1:
            return
        _, y = self.xy(row, 1)
        x0 = self.width - TAG_W + 4 if right else 6
        y0 = y + 2
        draw.rounded_rectangle([x0, y0, x0 + TAG_W - 12, y0 + LINE_H - 5], radius=6, fill=color)
        draw.text((x0 + 7, y0 + 1), label, font=self.bold, fill=BG)

    def caption(self, draw: ImageDraw.ImageDraw, text: str) -> None:
        """Draw the bar at the bottom: who is doing what."""
        y0 = self.height - BAR_H
        draw.rectangle([0, y0, self.width, self.height], fill=BAR_BG)
        if not text:
            return
        who, _, rest = text.partition(": ")
        color = YOU if who == "you" else AGENT if who == "agent" else FG
        x = PAD
        if rest:
            draw.text((x, y0 + 10), who + ":", font=self.cap_font, fill=color)
            x += int(self.cap_font.getlength(who + ": "))
        else:
            rest = text
        draw.text((x, y0 + 10), rest, font=self.cap_font, fill=FG)

    def render(self, frame: Frame) -> Image.Image:
        """Draw one frame."""
        rows = frame.text.split("\n")
        img = Image.new("RGB", (self.width, self.height), BG)
        draw = ImageDraw.Draw(img)
        region = REGION_LABEL.search(frame.text)
        for y, line in enumerate(rows, start=1):
            bg = None
            if "•" in line[:8]:
                bg = PENDING_BG
            if region and int(region[1]) <= y <= int(region[2]):
                bg = REGION_BG
            if bg:
                x0, y0 = self.xy(y, 1)
                draw.rectangle([x0 - 4, y0, self.width - TAG_W, y0 + LINE_H - 2], fill=bg)
            self.text_line(draw, y, line)
        self.cursor(draw, rows, frame.agent, AGENT)
        self.cursor(draw, rows, frame.you, YOU)
        self.tag(draw, frame.you[0], "you", YOU, right=False)
        self.tag(draw, frame.agent[0], "agent", AGENT, right=True)
        self.caption(draw, frame.caption)
        return img


def main() -> int:
    """Read the frames dir, merge repeats, render, and write the GIF."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("frames", type=Path, help="directory of f*.txt captures")
    parser.add_argument("out", type=Path, help="output GIF path")
    args = parser.parse_args()

    paths = sorted(p for p in args.frames.iterdir() if p.name.endswith(".txt"))
    if not paths:
        raise SystemExit(f"no frames in {args.frames}")
    frames = [parse_frame(p.read_text(encoding="utf-8")) for p in paths]

    # each frame lasts until the next one was taken; repeats merge
    kept: list[Frame] = []
    durations: list[int] = []
    for i, frame in enumerate(frames):
        nxt = frames[i + 1].at if i + 1 < len(frames) else frame.at
        ms = max(int((nxt - frame.at) * 1000), MIN_MS)
        if kept and kept[-1].key() == frame.key():
            durations[-1] += ms
            continue
        kept.append(frame)
        durations.append(ms)
    durations[-1] = LAST_MS

    cols = max(len(line) for f in kept for line in f.text.split("\n"))
    rows = max(len(f.text.split("\n")) for f in kept)
    painter = Painter(cols, rows)
    images = [painter.render(f) for f in kept]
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
        f"{size / 1024:.0f} KiB, {painter.width}x{painter.height}px, "
        f"{sum(durations) / 1000:.1f}s"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
