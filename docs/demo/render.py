#!/usr/bin/env python3
"""Turn the screens record.py saved into an animated SVG.

    python3 docs/demo/render.py docs/demo/<name>.json

Reads docs/demo/<name>.frames.json and writes docs/<name>.svg. A script
with "still": true renders only its last screen, for a screenshot.

The SVG has no script, so it plays inside an <img> on GitHub. Every distinct
version of a terminal row is drawn once and shown by a CSS animation during
the times it is on screen; a typed message only adds the one row that
changes for each key. Text runs are stretched to their cells with
textLength, so the grid holds whichever monospace font the viewer has.

With prefers-reduced-motion the animation is off and the last frame shows.
"""
import json, os, sys
from html import escape

HERE = os.path.dirname(os.path.abspath(__file__))

CW, CH = 9, 19          # cell size; the font is sized to fit it
FONT = 15
PAD, BAR = 14, 30       # window padding and title bar
EASE = 0.7              # seconds for the camera to move

# The terminal's own colours, for cells that keep the default or use one of
# the 16 ANSI colours. the script's theme replaces them; these are Neovim's
# defaults, so a demo recorded with --clean still looks right without one.
FG, BG, CURSOR = "e0e2ea", "14161b", "e0e2ea"
FONTS = 'ui-monospace,SFMono-Regular,Menlo,Consolas,"DejaVu Sans Mono",monospace'
ANSI = ["black", "red", "green", "brown", "blue", "magenta", "cyan", "white"]
NAMED = dict(zip(ANSI + ["bright" + a for a in ANSI],
                 ["07080d", "ffc0b9", "b3f6c0", "fce094", "a6dbff", "ffcaff", "8cf8f7", "eef1f8"] * 2))


def apply_theme(theme):
    global FG, BG, CURSOR, FONTS
    FG, BG = theme.get("fg", FG), theme.get("bg", BG)
    CURSOR = theme.get("cursor", FG)
    if "palette" in theme:
        NAMED.update(zip(ANSI + ["bright" + a for a in ANSI], theme["palette"]))
    if "font" in theme:
        FONTS = f'"{theme["font"]}",{FONTS}'


def colour(c, default):
    if c == "default":
        return default
    return NAMED.get(c, c)


# Block element: (offset from the top of the cell, height).
BLOCKS = {"█": (0, CH), "▀": (0, CH / 2), "▄": (CH / 2, CH / 2)}


def row_svg(y, runs):
    """Background rects, then text, for one row."""
    parts, x = [], 0
    for text, fg, bg, bold, italic, underline in runs:
        n = len(text)
        bg = colour(bg, BG)
        if bg != BG:
            parts.append(f'<rect x="{x * CW}" y="{y * CH}" width="{n * CW}" height="{CH}" fill="#{bg}"/>')
        x += n
    x = 0
    for text, fg, bg, bold, italic, underline in runs:
        fill = colour(fg, FG)
        # Block elements become rectangles: a font's glyphs rarely fill the
        # whole cell, which would stripe a QR code drawn with half blocks.
        # Runs of the same block merge into one rectangle.
        start = 0
        for i in range(len(text) + 1):
            ch = text[i] if i < len(text) else None
            if ch in BLOCKS or ch is None:
                parts.append(text_svg(x + start, y, text[start:i], fill, bold, italic, underline))
                start = i + 1
        i = 0
        while i < len(text):
            ch = text[i]
            if ch in BLOCKS:
                j = i
                while j < len(text) and text[j] == ch:
                    j += 1
                top, height = BLOCKS[ch]
                parts.append(f'<rect x="{(x + i) * CW}" y="{y * CH + top}" width="{(j - i) * CW}" height="{height}" fill="#{fill}"/>')
                i = j
            else:
                i += 1
        x += len(text)
    return "".join(parts)


def text_svg(x, y, text, fill, bold, italic, underline):
    body = text.rstrip()
    lead = len(body) - len(body.lstrip())
    body = body.strip()
    if not body:
        return ""
    attrs = [f'x="{(x + lead) * CW}"', f'y="{y * CH + 14}"', f'textLength="{len(body) * CW}"']
    if fill != FG:
        attrs.append(f'fill="#{fill}"')
    if bold:
        # Terminals fake bold for fonts without one, such as Monaco;
        # browsers do not, so a thin outline stands in.
        attrs.append(f'stroke="#{fill}" stroke-width="0.4"')
    cls = ("b" if bold else "") + ("i" if italic else "") + ("u" if underline else "")
    if cls:
        attrs.append(f'class="{cls}"')
    return f'<text {" ".join(attrs)}>{escape(body)}</text>'


def cursor_svg(cur, frame):
    x, y, shape = cur
    if shape == "bar":
        return f'<rect x="{x * CW}" y="{y * CH + 1}" width="2" height="{CH - 2}" fill="#{CURSOR}"/>'
    # A block cursor shows the cell's character in the background colour.
    ch, col = " ", 0
    for run in frame["rows"][y]:
        if col + len(run[0]) > x:
            ch = run[0][x - col]
            break
        col += len(run[0])
    text = "" if ch == " " else f'<text x="{x * CW}" y="{y * CH + 14}" fill="#{BG}">{escape(ch)}</text>'
    return f'<rect x="{x * CW}" y="{y * CH}" width="{CW}" height="{CH}" fill="#{CURSOR}"/>{text}'


def pct(t, total):
    return f"{100 * t / total:.3f}".rstrip("0").rstrip(".") + "%"


def keyframes(name, spans, total):
    """opacity 1 during each span, 0 between; step-end holds each value."""
    stops = {0.0: 0}
    for a, b in spans:
        stops[a] = 1
        if b < total:
            stops[b] = 0
    body = "".join(f"{pct(t, total)}{{opacity:{v}}}" for t, v in sorted(stops.items()))
    return f"@keyframes {name}{{{body}100%{{opacity:{1 if spans[-1][1] >= total else 0}}}}}"


def merge(spans):
    out = []
    for a, b in sorted(spans):
        if out and abs(out[-1][1] - a) < 1e-6:
            out[-1] = (out[-1][0], b)
        else:
            out.append((a, b))
    return out


def camera_css(moves, total, w, h):
    """One transform animation for the whole screen: ease in on a region,
    hold, ease back out."""
    if not moves:
        return ""
    stops = [(0.0, "none")]
    for m in moves:
        z = m["zoom"]
        c0, c1 = m["cols"]
        r0, r1 = m["rows"]
        cx, cy = (c0 + c1) / 2 * CW, (r0 + r1) / 2 * CH
        tx = min(0, max(w - z * w, w / 2 - z * cx))
        ty = min(0, max(h - z * h, h / 2 - z * cy))
        zoomed = f"translate({tx:.1f}px,{ty:.1f}px) scale({z})"
        a = m["at"]
        stops += [(a, "none"), (a + EASE, zoomed), (a + EASE + m["hold"], zoomed),
                  (a + 2 * EASE + m["hold"], "none")]
    body = "".join(f"{pct(t, total)}{{transform:{v};animation-timing-function:ease-in-out}}" for t, v in stops)
    return (f"@keyframes cam{{{body}100%{{transform:none}}}}"
            f".cam{{animation:cam {total}s linear infinite}}")


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    script_path = sys.argv[1]
    stem = os.path.splitext(script_path)[0]
    frames_path = stem + ".frames.json"
    out_path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(script_path))),
                            os.path.basename(stem) + ".svg")
    data = json.load(open(frames_path))
    script = json.load(open(script_path))
    frames = data["frames"]
    if script.get("still"):
        data["duration"] = 1
        frames = [dict(frames[-1], t=0)]
    apply_theme(script.get("theme", {}))
    total = round(data["duration"] + script.get("tail", 0), 3)
    cols, rows = data["cols"], data["rows"]
    tw, th = cols * CW, rows * CH
    W, H = tw + 2 * PAD, th + 2 * PAD + BAR

    # Every element (a version of a row, or a cursor position) collects the
    # spans of time it is on screen.
    elements, order = {}, []

    def add(key, svg, a, b):
        if key not in elements:
            elements[key] = {"svg": svg, "spans": []}
            order.append(key)
        elements[key]["spans"].append((a, b))

    for i, f in enumerate(frames):
        a = f["t"]
        b = frames[i + 1]["t"] if i + 1 < len(frames) else total
        if b <= a:
            continue
        for y, runs in enumerate(f["rows"]):
            key = ("row", y, json.dumps(runs))
            add(key, None if key in elements else row_svg(y, runs), a, b)
        if f["cursor"]:
            key = ("cur", json.dumps(f["cursor"]), json.dumps(f["rows"][f["cursor"][1]]))
            add(key, None if key in elements else cursor_svg(f["cursor"], f), a, b)

    # Elements that share a timing share one animation.
    anims, css, body = {}, [], []
    for key in order:
        e = elements[key]
        spans = merge(e["spans"])
        sig = json.dumps(spans)
        if sig not in anims:
            name = f"a{len(anims)}"
            anims[sig] = name
            last = spans[-1][1] >= total
            css.append(keyframes(name, spans, total))
            css.append(f".{name}{{animation:{name} {total}s step-end infinite}}"
                       + (f"g.{name}{{opacity:1}}" if last else ""))
        body.append(f'<g class="{anims[sig]}">{e["svg"]}</g>')
    # The base opacity is the last frame's, so with the animation off the
    # final screen shows.
    css.insert(0, "g[class^=a]{opacity:0}")

    svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-label="{escape(script.get("label", "whatsapp.nvim"))}">
<style>
text{{font-family:{FONTS};font-size:{FONT}px;white-space:pre}}
.b,.bi,.bu,.biu{{font-weight:700}}.i,.bi,.iu,.biu{{font-style:italic}}.u,.bu,.iu,.biu{{text-decoration:underline}}
{"".join(css)}
{camera_css(script.get("camera", []), total, tw, th)}
@media (prefers-reduced-motion:reduce){{g,.cam{{animation:none!important}}}}
</style>
<rect width="{W}" height="{H}" rx="10" fill="#{BG}"/>
<rect width="{W}" height="{BAR}" rx="10" fill="#2c2e33"/><rect y="{BAR - 10}" width="{W}" height="10" fill="#2c2e33"/>
<circle cx="20" cy="15" r="6" fill="#ff5f57"/><circle cx="40" cy="15" r="6" fill="#febc2e"/><circle cx="60" cy="15" r="6" fill="#28c840"/>
<text x="{W / 2}" y="20" text-anchor="middle" fill="#9b9ea4" style="font-size:13px">whatsapp.nvim</text>
<clipPath id="term"><rect width="{tw}" height="{th}"/></clipPath>
<g transform="translate({PAD},{BAR + PAD})" clip-path="url(#term)" fill="#{FG}"><g class="cam">
<rect width="{tw}" height="{th}" fill="#{BG}"/>
{"".join(body)}
</g></g>
</svg>
'''
    open(out_path, "w").write(svg)
    print(f"{len(order)} elements, {len(anims)} timings, {len(svg) // 1024} KB -> {os.path.normpath(out_path)}")


if __name__ == "__main__":
    main()
