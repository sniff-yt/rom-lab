#!/usr/bin/env python3
"""DarkROM live session: a small HTTP API on the runner that lets an agent drive the emulator through adb.

Standard library only. Started by scripts/ci/live.sh and exposed through its own cloudflared quick tunnel
(the URL is published as `api: <url>` in the live-session release body; the password never is).

Auth: every route except GET / needs the header `x-phone-key: <session password>` (the VNC password).

  GET  /status                    boot state, screen size, focused app, expiry, where the screen sits on the VNC display
  GET  /screenshot                PNG of the screen
  GET  /ui                        {"xml": <uiautomator dump>, "nodes": [compact clickable/text nodes]}  (?format=xml for raw XML)
  POST /tap      {x, y}
  POST /swipe    {x1, y1, x2, y2, ms}
  POST /text     {text}           ASCII text into the focused field (adb `input text`)
  POST /key      {key}            back | home | recents | enter | delete | tab | space | up | down | left | right | menu |
                                  power | escape | search | volume_up | volume_down | a number | KEYCODE_*
  POST /install  {url}            downloads the APK (http/https, max 512 MB) and runs `adb install -r`
  POST /open     {package}        launches the app's launcher activity
  GET  /packages                  third-party packages (?all=1 for every package)
  POST /shell    {cmd}            `adb shell <cmd>`, 30 s timeout

Usage: phone-api.py --pw-file FILE [--port 8091] [--bind 127.0.0.1] [--adb adb] [--info FILE]
--info points at a small JSON file live.sh keeps up to date ({"status": "booting", "expires": "...", "run": "..."}).
"""
import argparse
import hmac
import http.server
import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

VERSION = "1"
MAX_BODY = 64 * 1024
MAX_APK = 512 * 1024 * 1024
KEYS = {
    "back": 4, "home": 3, "recents": 187, "app_switch": 187, "enter": 66, "delete": 67, "backspace": 67, "del": 67,
    "forward_delete": 112, "tab": 61, "space": 62, "up": 19, "down": 20, "left": 21, "right": 22, "center": 23,
    "menu": 82, "power": 26, "escape": 111, "esc": 111, "search": 84, "volume_up": 24, "volume_down": 25,
    "mute": 164, "camera": 27, "wakeup": 224, "sleep": 223, "page_up": 92, "page_down": 93, "move_home": 122,
    "move_end": 123, "notifications": 83, "settings": 176, "play_pause": 85,
}
PKG_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$")
BOUNDS_RE = re.compile(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]")


class Phone:
    def __init__(self, adb, info):
        self.adb = shlex.split(adb)
        self.info_path = info
        self.lock = threading.Lock()      # keeps input events in order
        self.ui_lock = threading.Lock()   # one uiautomator dump at a time
        self.size = None
        self.view = None
        self.view_at = 0.0
        self.last = None
        self.started = time.time()

    # -- adb helpers --------------------------------------------------------------------------------------
    def run(self, args, timeout=15, binary=False):
        """Runs adb with args; returns (code, stdout, stderr)."""
        try:
            p = subprocess.run(self.adb + args, capture_output=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, b"" if binary else "", "timed out after %ss" % timeout
        except FileNotFoundError:
            return 127, b"" if binary else "", "adb not found"
        out = p.stdout if binary else p.stdout.decode("utf-8", "replace")
        return p.returncode, out, p.stderr.decode("utf-8", "replace")

    def sh(self, cmd, timeout=15):
        return self.run(["shell", cmd], timeout)

    def booted(self):
        code, out, _ = self.sh("getprop sys.boot_completed", 5)
        return code == 0 and out.strip() == "1"

    def screen(self):
        if self.size:
            return self.size
        code, out, _ = self.sh("wm size", 5)
        m = re.findall(r"(\d+)x(\d+)", out) if code == 0 else []
        if m:
            w, h = m[-1]  # "Override size" comes last when set
            self.size = {"w": int(w), "h": int(h)}
        return self.size

    def focus(self):
        code, out, _ = self.sh("dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | head -n 2", 5)
        m = re.search(r"([A-Za-z0-9_.]+)/([A-Za-z0-9_.$]+)", out) if code == 0 else None
        return {"package": m.group(1), "activity": m.group(2)} if m else None

    def display_view(self):
        """Where the phone screen (the scrcpy window "DarkROM") sits on the X display that noVNC shows (for the app's cursor overlay).
        x, y, w, h: the emulator window's client area; dw, dh: the whole display."""
        if time.time() - self.view_at < 10:
            return self.view
        self.view_at = time.time()
        if not shutil.which("xwininfo"):
            return self.view
        env = dict(os.environ, DISPLAY=os.environ.get("DISPLAY", ":1"))
        try:
            tree = subprocess.run(["xwininfo", "-root", "-tree"], capture_output=True, timeout=5, env=env).stdout.decode("utf-8", "replace")
            root = subprocess.run(["xwininfo", "-root"], capture_output=True, timeout=5, env=env).stdout.decode("utf-8", "replace")
        except Exception:
            return self.view
        best = None
        for line in tree.splitlines():
            if '"DarkROM"' not in line and "Android Emulator" not in line:   # scrcpy window title, or a windowed emulator
                continue
            g = re.search(r"\s(\d+)x(\d+)[+-]-?\d+[+-]-?\d+\s+\+(-?\d+)\+(-?\d+)", line)
            if not g:
                continue
            w, h, x, y = (int(v) for v in g.groups())
            if best is None or w * h > best["w"] * best["h"]:
                best = {"x": x, "y": y, "w": w, "h": h}
        dw, dh = re.search(r"Width: (\d+)", root), re.search(r"Height: (\d+)", root)
        if best and dw and dh:
            best["dw"], best["dh"] = int(dw.group(1)), int(dh.group(1))
        if best:
            self.view = best
        return self.view

    def info(self):
        try:
            with open(self.info_path) as f:
                return json.load(f)
        except Exception:
            return {}

    # -- routes -------------------------------------------------------------------------------------------
    def status(self):
        b = self.booted()
        i = self.info()
        return {"ok": True, "api": VERSION, "boot": b, "status": i.get("status", "booting" if not b else "live"),
                "expires": i.get("expires", ""), "run": i.get("run", ""), "screen": self.screen() if b else None,
                "focus": self.focus() if b else None, "view": self.display_view(), "last": self.last,
                "uptime": int(time.time() - self.started)}

    def screenshot(self):
        code, out, err = self.run(["exec-out", "screencap", "-p"], 20, binary=True)
        if code != 0 or not out.startswith(b"\x89PNG"):
            raise ApiError(502, "screencap failed: " + (err.strip() or "no PNG"))
        return out

    def ui_xml(self):
        with self.ui_lock:
            for attempt in range(2):
                code, out, err = self.sh("uiautomator dump --compressed /sdcard/rc_ui.xml >/dev/null 2>&1; cat /sdcard/rc_ui.xml", 25)
                i = out.find("<?xml") if code == 0 else -1
                if i < 0 and code == 0:
                    i = out.find("<hierarchy")
                if i >= 0 and "</hierarchy>" in out:
                    return out[i:out.rindex("</hierarchy>") + len("</hierarchy>")]
                time.sleep(0.6)
        raise ApiError(502, "uiautomator dump failed: " + (err.strip() or out.strip()[:200] or "empty"))

    @staticmethod
    def nodes(xml):
        out = []
        try:
            root = ET.fromstring(xml)
        except ET.ParseError as e:
            raise ApiError(502, "bad UI XML: %s" % e)
        for n in root.iter("node"):
            a = n.attrib
            text, desc = a.get("text", ""), a.get("content-desc", "")
            click = a.get("clickable") == "true" or a.get("long-clickable") == "true"
            scroll = a.get("scrollable") == "true"
            edit = "EditText" in a.get("class", "")
            if not (click or scroll or edit or text or desc):
                continue
            m = BOUNDS_RE.match(a.get("bounds", ""))
            if not m:
                continue
            x1, y1, x2, y2 = (int(v) for v in m.groups())
            if x2 <= x1 or y2 <= y1:
                continue
            o = {"i": len(out), "text": text[:120], "desc": desc[:120], "id": a.get("resource-id", "").split(":id/")[-1],
                 "cls": a.get("class", "").split(".")[-1], "pkg": a.get("package", ""),
                 "bounds": [x1, y1, x2, y2], "center": [(x1 + x2) // 2, (y1 + y2) // 2], "click": click}
            for k, attr in (("scroll", "scrollable"), ("edit", None), ("checked", "checked"), ("focused", "focused"),
                            ("selected", "selected")):
                v = edit if k == "edit" else a.get(attr) == "true"
                if v:
                    o[k] = True
            if a.get("enabled") == "false":
                o["disabled"] = True
            out.append(o)
            if len(out) >= 300:
                break
        return out

    def note(self, action, **kw):
        self.last = dict(kw, action=action, t=int(time.time()))

    def tap(self, x, y):
        with self.lock:
            code, _, err = self.sh("input tap %d %d" % (x, y), 10)
        self.note("tap", x=x, y=y)
        return code, err

    def swipe(self, x1, y1, x2, y2, ms):
        with self.lock:
            code, _, err = self.sh("input swipe %d %d %d %d %d" % (x1, y1, x2, y2, ms), 10 + ms // 1000)
        self.note("swipe", x=x1, y=y1, x2=x2, y2=y2)
        return code, err

    @staticmethod
    def input_text_arg(text):
        """Escapes text for `input text` run by the device's sh: spaces become %s, the rest is single-quoted."""
        t = text.replace("%", "\\%").replace(" ", "%s")
        return "'" + t.replace("'", "'\\''") + "'"

    def text(self, text):
        chunks = [text[i:i + 200] for i in range(0, len(text), 200)] or [""]
        with self.lock:
            for c in chunks:
                code, _, err = self.sh("input text " + self.input_text_arg(c), 15)
                if code != 0:
                    return code, err
        self.note("text", n=len(text))
        return 0, ""

    def key(self, key):
        k = str(key).strip()
        kl = k.lower()
        if kl in KEYS:
            code_ = str(KEYS[kl])
        elif re.fullmatch(r"\d{1,3}", k):
            code_ = k
        elif re.fullmatch(r"KEYCODE_[A-Z0-9_]+", k.upper()):
            code_ = k.upper()
        else:
            raise ApiError(400, "unknown key %r" % k)
        with self.lock:
            code, _, err = self.sh("input keyevent " + code_, 10)
        self.note("key", key=kl)
        return code, err


class ApiError(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


class Fails:
    """Slows down password guessing: more than 20 wrong keys in a minute answers 429 for a while."""
    def __init__(self):
        self.t = []
        self.lock = threading.Lock()

    def add(self):
        with self.lock:
            now = time.time()
            self.t = [x for x in self.t if now - x < 60] + [now]

    def blocked(self):
        with self.lock:
            now = time.time()
            return len([x for x in self.t if now - x < 60]) > 20


def make_handler(phone, pw, fails):
    class H(http.server.BaseHTTPRequestHandler):
        server_version = "darkrom-phone-api/" + VERSION
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # never log headers; path and code only
            print("%s %s" % (self.command, fmt % args), flush=True)

        def send(self, code, body, ctype="application/json"):
            if isinstance(body, (dict, list)):
                body = json.dumps(body).encode()
            elif isinstance(body, str):
                body = body.encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def authed(self):
            if fails.blocked():
                time.sleep(1)
                self.send(429, {"ok": False, "error": "too many wrong keys, wait a minute"})
                return False
            k = self.headers.get("x-phone-key", "")
            if pw and hmac.compare_digest(k.encode(), pw.encode()):
                return True
            fails.add()
            self.send(401, {"ok": False, "error": "missing or wrong x-phone-key"})
            return False

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n > MAX_BODY:
                raise ApiError(413, "body too large")
            raw = self.rfile.read(n) if n else b"{}"
            try:
                o = json.loads(raw or b"{}")
            except ValueError:
                raise ApiError(400, "body is not JSON")
            if not isinstance(o, dict):
                raise ApiError(400, "body must be a JSON object")
            return o

        def route(self, method):
            u = urllib.parse.urlparse(self.path)
            path, q = u.path.rstrip("/") or "/", urllib.parse.parse_qs(u.query)
            if method == "GET" and path == "/":
                return self.send(200, {"ok": True, "service": "darkrom-phone-api"})
            if not self.authed():
                return
            try:
                fn = ROUTES.get((method, path))
                if not fn:
                    raise ApiError(404, "no route %s %s" % (method, path))
                res = fn(self, q)
                if isinstance(res, tuple):
                    return self.send(200, res[1], res[0])
                return self.send(200, res)
            except ApiError as e:
                return self.send(e.code, {"ok": False, "error": str(e)})
            except Exception as e:  # keep the server up whatever adb does
                return self.send(500, {"ok": False, "error": "%s: %s" % (type(e).__name__, e)})

        def do_GET(self):
            self.route("GET")

        def do_POST(self):
            self.route("POST")

        # -- route functions ---------------------------------------------------------------------------
        def r_status(self, q):
            return phone.status()

        def r_screenshot(self, q):
            return ("image/png", phone.screenshot())

        def r_ui(self, q):
            xml = phone.ui_xml()
            if (q.get("format") or [""])[0] == "xml":
                return ("application/xml", xml)
            return {"ok": True, "screen": phone.screen(), "focus": phone.focus(), "nodes": Phone.nodes(xml), "xml": xml}

        def num(self, o, k, lo=-100000, hi=100000, default=None):
            v = o.get(k, default)
            try:
                v = int(round(float(v)))
            except (TypeError, ValueError):
                raise ApiError(400, "%s must be a number" % k)
            if not lo <= v <= hi:
                raise ApiError(400, "%s out of range" % k)
            return v

        def check_xy(self, x, y):
            s = phone.screen()
            if s and not (0 <= x < s["w"] and 0 <= y < s["h"]):
                raise ApiError(400, "(%d,%d) is outside the %dx%d screen" % (x, y, s["w"], s["h"]))

        def done(self, code, err, **kw):
            if code != 0:
                raise ApiError(502, err.strip() or "adb exited %d" % code)
            return dict({"ok": True}, **kw)

        def r_tap(self, q):
            o = self.body()
            x, y = self.num(o, "x"), self.num(o, "y")
            self.check_xy(x, y)
            return self.done(*phone.tap(x, y), x=x, y=y)

        def r_swipe(self, q):
            o = self.body()
            c = [self.num(o, k) for k in ("x1", "y1", "x2", "y2")]
            ms = self.num(o, "ms", 1, 10000, 300)
            self.check_xy(c[0], c[1])
            self.check_xy(c[2], c[3])
            return self.done(*phone.swipe(c[0], c[1], c[2], c[3], ms))

        def r_text(self, q):
            t = self.body().get("text")
            if not isinstance(t, str) or not t:
                raise ApiError(400, "text is required")
            if len(t) > 4000:
                raise ApiError(400, "text longer than 4000 characters")
            if any(ord(ch) > 126 or (ord(ch) < 32 and ch != "\n") for ch in t):
                raise ApiError(400, "adb input text only types printable ASCII; type other text in pieces or paste it")
            parts = t.split("\n")
            for i, p in enumerate(parts):
                if p:
                    code, err = phone.text(p)
                    if code != 0:
                        raise ApiError(502, err.strip() or "input text failed")
                if i < len(parts) - 1:
                    phone.key("enter")
            return {"ok": True, "typed": len(t)}

        def r_key(self, q):
            k = self.body().get("key")
            if not k:
                raise ApiError(400, "key is required")
            return self.done(*phone.key(k), key=k)

        def r_install(self, q):
            url = str(self.body().get("url", "")).strip()
            if not re.match(r"^https?://", url, re.I):
                raise ApiError(400, "url must be http(s)")
            d = tempfile.mkdtemp(prefix="apk-")
            f = os.path.join(d, "app.apk")
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "darkrom-phone-api"})
                n = 0
                with urllib.request.urlopen(req, timeout=60) as r, open(f, "wb") as o:
                    while True:
                        b = r.read(1 << 20)
                        if not b:
                            break
                        n += len(b)
                        if n > MAX_APK:
                            raise ApiError(413, "APK larger than 512 MB")
                        o.write(b)
                with open(f, "rb") as fh:
                    if fh.read(2) != b"PK":
                        raise ApiError(400, "the download is not an APK (zip)")
                code, out, err = phone.run(["install", "-r", f], 240)
                text = (out + err).strip()
                if code != 0 or "Success" not in text:
                    raise ApiError(502, "adb install failed: " + text[-400:])
                return {"ok": True, "bytes": n, "output": text[-400:]}
            except ApiError:
                raise
            except Exception as e:
                raise ApiError(502, "download failed: %s" % e)
            finally:
                shutil.rmtree(d, ignore_errors=True)

        def r_open(self, q):
            pkg = str(self.body().get("package", "")).strip()
            if not PKG_RE.match(pkg):
                raise ApiError(400, "package must look like com.example.app")
            code, out, err = phone.sh("monkey -p %s -c android.intent.category.LAUNCHER 1" % pkg, 20)
            if code != 0 or "No activities found" in out or "monkey aborted" in out.lower():
                raise ApiError(404, "no launchable activity in %s" % pkg)
            phone.note("open", package=pkg)
            return {"ok": True, "package": pkg}

        def r_packages(self, q):
            allp = (q.get("all") or ["0"])[0] in ("1", "true", "yes")
            code, out, err = phone.sh("pm list packages" + ("" if allp else " -3"), 20)
            if code != 0:
                raise ApiError(502, err.strip() or "pm failed")
            pk = sorted(l[8:].strip() for l in out.splitlines() if l.startswith("package:"))
            return {"ok": True, "packages": pk, "third_party_only": not allp}

        def r_shell(self, q):
            cmd = self.body().get("cmd")
            if not isinstance(cmd, str) or not cmd.strip():
                raise ApiError(400, "cmd is required")
            code, out, err = phone.sh(cmd, 30)
            return {"ok": code == 0, "code": code, "output": (out + err)[-16000:]}

    ROUTES = {
        ("GET", "/status"): H.r_status, ("GET", "/screenshot"): H.r_screenshot, ("GET", "/ui"): H.r_ui,
        ("POST", "/tap"): H.r_tap, ("POST", "/swipe"): H.r_swipe, ("POST", "/text"): H.r_text, ("POST", "/key"): H.r_key,
        ("POST", "/install"): H.r_install, ("POST", "/open"): H.r_open, ("GET", "/packages"): H.r_packages,
        ("POST", "/shell"): H.r_shell,
    }
    return H


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--pw-file", required=True)
    ap.add_argument("--port", type=int, default=8091)
    ap.add_argument("--bind", default="127.0.0.1")
    ap.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    ap.add_argument("--info", default="")
    a = ap.parse_args()
    with open(a.pw_file) as f:
        pw = f.read().strip()
    if len(pw) < 6:
        raise SystemExit("password file is empty or too short")
    phone = Phone(a.adb, a.info)
    srv = http.server.ThreadingHTTPServer((a.bind, a.port), make_handler(phone, pw, Fails()))
    srv.daemon_threads = True
    print("phone-api listening on http://%s:%d" % (a.bind, a.port), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
