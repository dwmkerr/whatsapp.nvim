#!/usr/bin/env python3
"""Record the README demo from the real plugin.

    python3 docs/demo/record.py docs/demo/<name>.json

Runs bash and Neovim in a pseudo-terminal against the script's fixture,
plays its beats and saves every screen it sees, with colours, to
docs/demo/<name>.frames.json. render.py turns that into docs/<name>.svg.

Frames carry the script's time, not the wall clock: the plugin is real, the
pacing is directed. A beat waits for the screen to settle before the next
one, so a slow machine records the same film as a fast one.

Needs pyte (pip install pyte) and a built bridge (make build).
"""
import fcntl, json, os, pty, re, select, struct, subprocess, sys, tempfile, termios, time

try:
    import pyte
except ImportError:
    sys.exit("record.py needs pyte: pip install pyte")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

# DECSCUSR: Neovim asks for a bar in insert mode and a block elsewhere.
CURSOR_SHAPE = re.compile(rb"\x1b\[([0-6]) q")
# pyte prints the body of a DCS string (Neovim's terminfo queries) as text.
DCS = re.compile(rb"\x1bP.*?\x1b\\", re.S)


class Screen(pyte.Screen):
    """Answers the terminal's queries, so Neovim never waits on them."""

    def __init__(self, cols, rows, fd):
        super().__init__(cols, rows)
        self.fd = fd

    def write_process_input(self, data):
        os.write(self.fd, data.encode())

    def draw(self, data):
        super().draw(data)
        if data:
            self.last_char = data[-1]

    def repeat_previous(self, count=1, **_):
        """REP, which Neovim uses to clear runs of cells and pyte lacks."""
        if getattr(self, "last_char", None):
            super().draw(self.last_char * max(count, 1))


class Stream(pyte.ByteStream):
    csi = dict(pyte.ByteStream.csi, b="repeat_previous")


class Session:
    def __init__(self, cols, rows, env, cwd):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(cwd)
            os.execvpe("bash", ["bash", "--noprofile", "--norc"], env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        self.pid, self.fd = pid, fd
        self.screen = Screen(cols, rows, fd)
        self.stream = Stream(self.screen)
        self.pending = b""
        self.shape = "block"
        self.last_output = time.time()

    def pump(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return False
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            return False
        # A DCS string can arrive split across reads; hold an open one back.
        data = self.pending + data
        start = data.rfind(b"\x1bP")
        if start != -1 and data.find(b"\x1b\\", start) == -1:
            data, self.pending = data[:start], data[start:]
        else:
            self.pending = b""
        data = DCS.sub(b"", data)
        for m in CURSOR_SHAPE.finditer(data):
            self.shape = "bar" if m.group(1) in (b"5", b"6") else "block"
        self.stream.feed(data)
        self.last_output = time.time()
        return True

    def settle(self, quiet=0.25, limit=5.0):
        """Wait until Neovim has stopped drawing."""
        end = time.time() + limit
        while time.time() < end:
            self.pump(0.05)
            if time.time() - self.last_output >= quiet:
                return

    def text(self):
        return "\n".join(self.screen.display)

    def until(self, needle, limit=30.0):
        end = time.time() + limit
        while needle not in self.text():
            if time.time() > end:
                raise RuntimeError(f"{needle!r} did not appear within {limit}s\n{self.text()}")
            self.pump(0.1)
        self.settle()

    def send(self, keys):
        os.write(self.fd, keys.encode())

    def snapshot(self):
        rows = []
        for y in range(self.screen.lines):
            line, runs = self.screen.buffer[y], []
            for x in range(self.screen.columns):
                c = line[x]
                fg, bg = c.fg, c.bg
                if c.reverse:
                    fg, bg = bg, fg
                style = [fg, bg, int(c.bold), int(c.italics), int(c.underscore)]
                ch = c.data or " "
                if runs and runs[-1][1:] == style:
                    runs[-1][0] += ch
                else:
                    runs.append([ch] + style)
            rows.append(runs)
        cur = self.screen.cursor
        cursor = None if cur.hidden else [cur.x, cur.y, self.shape]
        return {"rows": rows, "cursor": cursor}


def local_zone(hour):
    """An Etc zone where the clock reads `hour`, so the chat times look like
    an afternoon whatever time the demo is recorded."""
    utc = time.gmtime().tm_hour
    offset = (hour - utc + 12) % 24 - 12
    # Etc zones are named with the sign inverted.
    return "Etc/GMT" + ("+" if offset <= 0 else "-") + str(abs(offset))


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    script_path = sys.argv[1]
    out_path = os.path.splitext(script_path)[0] + ".frames.json"
    script = json.load(open(script_path))
    cols, rows = script["cols"], script["rows"]

    env = {
        "PATH": os.environ["PATH"],
        "HOME": os.environ["HOME"],
        "TERM": "xterm-256color",
        "COLORTERM": "truecolor",
        "LANG": "en_US.UTF-8",
        "TZ": local_zone(script.get("hour", 14)),
        # Hides Neovim's warning about the unanswered background query.
        "NVIM_TEST": "1",
        "WHATSAPP_FIXTURE": os.path.join(HERE, script.get("fixture", "fixture.json")),
        # Lets a script's beats load files that sit beside it, such as the
        # stand-in QR code.
        "WHATSAPP_DEMO": HERE,
        "PS1": script["prompt"],
    }
    if script.get("config") == "user":
        # Your own Neovim, which must load the plugin from this checkout. The
        # setup call after your config points it at the fixture and a store
        # of its own, away from your real account's. It runs in
        # an empty repository on main so a statusline that shows the branch
        # shows main, whatever branch the checkout is on.
        cwd = tempfile.mkdtemp(prefix="whatsapp-demo-")
        subprocess.run(["git", "init", "-q", "-b", "main", cwd], check=True)
        setup = "lua require('whatsapp').setup(vim.tbl_extend('force', require('whatsapp.state').opts or {}, " \
                "{ fixture = vim.env.WHATSAPP_FIXTURE, store = vim.fn.tempname(), images = { mode = 'tag' } }))"
        vi = f'nvim -c "{setup}"'
    else:
        cwd, vi = ROOT, f"nvim --clean -u {ROOT}/dist/test/demo.lua"
    s = Session(cols, rows, env, cwd)
    s.settle()
    s.send(f"vi() {{ {vi}; }}; clear\n")
    s.settle()

    frames, t = [], 0.0

    def shot():
        snap = s.snapshot()
        snap["t"] = round(t, 3)
        if frames and frames[-1]["rows"] == snap["rows"] and frames[-1]["cursor"] == snap["cursor"]:
            return
        frames.append(snap)

    shot()
    for beat in script["beats"]:
        if "type" in beat:
            step = 1.0 / beat.get("cps", 12)
            for ch in beat["type"]:
                s.send(ch)
                s.settle(quiet=0.08, limit=1.0)
                t += step
                shot()
        if "keys" in beat:
            s.send(beat["keys"])
            s.settle()
            t += beat.get("dt", 0.15)
            shot()
        if "until" in beat:
            # Off camera: the film does not wait while the bridge does.
            s.until(beat["until"], beat.get("timeout", 30))
            shot()
        if "watch" in beat:
            # On camera, in real time, so animations like the typing dots
            # play at their own speed.
            start, last = time.time(), t
            while beat["watch"] not in s.text():
                if time.time() - start > beat.get("timeout", 30):
                    raise RuntimeError(f"{beat['watch']!r} did not appear\n{s.text()}")
                if s.pump(0.05):
                    s.settle(quiet=0.03, limit=0.3)
                    t = last + time.time() - start
                    shot()
            s.settle()
            t = last + time.time() - start
            shot()
        if "hold" in beat:
            # Anything that changes during a hold (a reply arriving) shows
            # at the start of it.
            s.settle()
            shot()
            t += beat["hold"]
    shot()
    s.send("\x1b:qa!\r")
    s.settle()
    os.kill(s.pid, 9)

    json.dump({"cols": cols, "rows": rows, "duration": round(t, 3), "frames": frames},
              open(out_path, "w"), separators=(",", ":"))
    print(f"{len(frames)} frames, {t:.1f}s -> {out_path}")


if __name__ == "__main__":
    main()
