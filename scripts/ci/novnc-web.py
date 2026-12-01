#!/usr/bin/env python3
"""Build the web root websockify serves for the live phone: a copy of the runner's noVNC, made to load fast and
never fail silently on a phone.

Why (live #9, Dark's phone, Dec 2026): stock noVNC loads ~59 separate ES-module/CSS files (~176 KB gzipped).
Until every one of them has arrived, vnc.html shows only its dark "loading" screen (two grey spinner bars, no
text). Over a slow or lossy mobile link through the quick tunnel that looks like a hang, and a module that fails
to load leaves it there forever with no message.

What this does:
  1. copies --src (default /usr/share/novnc, symlinks resolved) to --dst
  2. with --esbuild: bundles vnc.html's module entry (noVNC >= 1.5 inline <script type="module">, or the
     <script type="module" src="app/ui.js"> of older versions) into ONE minified file, darkrom-novnc.js
     (one request instead of ~55, roughly half the bytes). Without esbuild, or if bundling fails, the stock
     modules are kept.
  3. adds a tiny classic (non-module) watchdog to vnc.html: while the page is still loading it shows
     "Loading the phone screen... N s", names a file that failed to load, and offers a Reload button.
The original page stays available as vnc_orig.html.
Stdlib only. Prints one summary line.
"""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys

WATCHDOG = r"""<!-- DarkROM live: loading watchdog (scripts/ci/novnc-web.py) -->
<style>
#drLoad{position:fixed;left:0;right:0;bottom:12%;z-index:100000;text-align:center;color:#ddd;
 font:15px/1.5 sans-serif;padding:0 24px;pointer-events:none}
#drLoad button{pointer-events:auto;margin-top:10px;font:600 15px sans-serif;padding:10px 22px;border-radius:20px;
 border:0;background:#4a90e2;color:#fff}
</style>
<script>
(function () {
  var t0 = Date.now(), bad = [], box = null;
  window.addEventListener('error', function (e) {
    var t = e && e.target, u = t && (t.src || t.href);
    if (u && bad.indexOf(u) < 0) bad.push(u);
  }, true);
  function loading() { return document.documentElement.classList.contains('noVNC_loading'); }
  function tick() {
    if (!loading()) { if (box) box.remove(); return; }
    var s = Math.round((Date.now() - t0) / 1000), n = 0, msg = '';
    try { n = performance.getEntriesByType('resource').length; } catch (x) {}
    if (bad.length) msg = 'Could not load ' + bad[0].replace(/^.*\//, '').replace(/\?.*$/, '') + '. Check your connection and reload.';
    else if (s >= 4) msg = 'Loading the phone screen\u2026 ' + s + ' s' + (s >= 12 ? ' (slow connection, ' + n + ' files so far)' : '');
    if (msg) {
      if (!box) { box = document.createElement('div'); box.id = 'drLoad'; document.body.appendChild(box); }
      box.innerHTML = '';
      box.appendChild(document.createTextNode(msg));
      if (bad.length || s >= 30) {
        var b = document.createElement('button'); b.textContent = 'Reload';
        b.onclick = function () { location.reload(); };
        box.appendChild(document.createElement('br')); box.appendChild(b);
      }
    }
    setTimeout(tick, 1000);
  }
  // not DOMContentLoaded: that waits for the module scripts, i.e. for exactly the thing that is slow
  (function start() { if (document.body) tick(); else setTimeout(start, 200); })();
})();
</script>
"""

INLINE_RE = re.compile(r'<script\s+type="module"\s*>(.*?)</script>', re.S)
SRC_RE = re.compile(r'<script\s+type="module"[^>]*\ssrc="(app/ui\.js)"[^>]*>\s*</script>')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default="/usr/share/novnc")
    ap.add_argument("--dst", required=True)
    ap.add_argument("--esbuild", default="")
    a = ap.parse_args()

    if os.path.exists(a.dst):
        shutil.rmtree(a.dst)
    shutil.copytree(a.src, a.dst, symlinks=False)
    page = os.path.join(a.dst, "vnc.html")
    html = open(page, encoding="utf-8").read()
    shutil.copy(page, os.path.join(a.dst, "vnc_orig.html"))

    bundled = "no"
    if a.esbuild and os.access(a.esbuild, os.X_OK):
        entry = None
        m = INLINE_RE.search(html)
        if m:
            entry = m.group(1)
        else:
            m = SRC_RE.search(html)
            if m:
                entry = 'import "./%s";\n' % m.group(1)
        if entry is not None:
            ep = os.path.join(a.dst, "darkrom-entry.js")
            out = os.path.join(a.dst, "darkrom-novnc.js")
            open(ep, "w", encoding="utf-8").write(entry)
            r = subprocess.run([a.esbuild, ep, "--bundle", "--minify", "--format=esm", "--target=es2022",
                                "--log-level=error", "--outfile=" + out], capture_output=True, text=True)
            if r.returncode == 0 and os.path.getsize(out) > 10000:
                v = hashlib.sha1(open(out, "rb").read()).hexdigest()[:10]
                tag = '<script type="module" src="darkrom-novnc.js?v=%s"></script>' % v
                html = html[:m.start()] + tag + html[m.end():]
                bundled = "yes (%d KB)" % (os.path.getsize(out) // 1024)
            else:
                bundled = "failed: " + (r.stderr or r.stdout).strip().replace("\n", " ")[:200]
        else:
            bundled = "no entry script found"

    if "drLoad" not in html:
        # first thing in <head>: a classic script after a pending stylesheet would wait for that stylesheet
        html = re.sub(r"(<head[^>]*>)", lambda m: m.group(1) + "\n" + WATCHDOG, html, count=1)
    open(page, "w", encoding="utf-8").write(html)
    print("novnc-web: %s -> %s, bundle: %s, watchdog: yes" % (a.src, a.dst, bundled))


if __name__ == "__main__":
    sys.exit(main())
