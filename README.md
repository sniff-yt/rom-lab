# ROM Lab — DarkROM

DarkROM is a custom Android ROM built entirely in the cloud. An AI agent edits
the files in `mods/`, GitHub Actions applies them to Google's official images,
boots the result in an emulator, and posts screenshots.

Nothing here is flashed to a phone. There are no full AOSP source builds.

## How it works

1. Change something in `mods/` (props, debloat list, apps, overlay files).
2. Push to `main`.
3. The **test** workflow takes Google's Android 14 x86_64 emulator image, applies
   `mods/`, boots it headless, and checks that every change stuck.
4. Results go to the release **[test-latest](../../releases/tag/test-latest)**:
   `summary.md`, screenshots, a short screen recording, `getprop.txt`, `packages.txt`.

The **build-gsi** workflow (run by hand, or on a `v*` tag) applies the same
`mods/` to Google's arm64 GSI and publishes it to the release **gsi-latest**.
That build is not boot-tested.

## Folders

| Path | What it is |
|---|---|
| `mods/rom.json` | ROM name, version, description (become `ro.darkrom.*` props) |
| `mods/props.txt` | `key=value` lines written into `/system/build.prop` |
| `mods/debloat.txt` | paths to delete from `/system` (+ optional package name) |
| `mods/apps/` | APKs to add as system or priv apps (see its README) |
| `mods/overlay/` | files copied into `/system` (same folder layout) |
| `mods/overlay-perms.txt` | optional mode / owner / SELinux label fixes |
| `scripts/unpack`, `apply-mods`, `repack` | the image tools |
| `.github/workflows/` | `test.yml`, `build-gsi.yml` and `live.yml` |
| `scripts/ci/live.sh`, `phone-api.py` | live phone session helper and its adb HTTP API |

## Run the scripts yourself (Linux)

```bash
sudo apt-get install e2fsprogs android-sdk-libsparse-utils erofs-utils attr python3 openssl unzip
scripts/unpack  path/to/system.img  work      # or a .zip / super.img / sparse image
scripts/apply-mods work mods
scripts/repack  work  out/system.img
```

erofs images need `sudo` (to keep file owners and SELinux labels).

Only the `system` partition is changed. `product`, `vendor` and `system_ext`
are left alone. The image is re-signed with a throwaway AVB key on each build.

## Live phone

The **live** workflow (run by the Relay Code app from Settings › Cloud phone, or by hand) boots DarkROM on a
GitHub runner and keeps it online for 1–340 minutes:

- **Screen:** noVNC in the browser (emulator window on Xvfb, x11vnc, websockify) through a cloudflared quick tunnel.
  `scripts/ci/novnc-web.py` serves noVNC bundled into one minified file (esbuild; ~65 KB gzipped instead of ~59
  files / 176 KB), so it loads on a slow phone connection, and adds a watchdog to `vnc.html`: while it is still
  loading it shows "Loading the phone screen… N s", names a file that failed, and offers Reload (stock noVNC's
  loading screen is just three grey squares on dark grey, which looked like a stuck boot). Stock noVNC stays at
  `vnc_orig.html`.
- **Agent API:** `scripts/ci/phone-api.py`, an adb HTTP API (stdlib Python) on a second tunnel. Every route except
  `GET /` needs the header `x-phone-key: <session password>`: `/status /screenshot /ui /tap /swipe /text /key
  /install /open /packages /shell`.
- **Status:** the body of the `live-session` prerelease (`status: building|booting|live|ended`, `url`, `api`,
  `expires`, `renew`, `next_status`). Never the password.
- **Fast starts:** apt debs, cloudflared, the emulator, the built DarkROM system dir (key: `mods/**` + `scripts/**`
  minus `scripts/ci/**`, plus the system image) and the AVD quickboot snapshot (ROM hash + emulator version) are
  cached. A warm start restores them and boots from the snapshot (cold boot if the snapshot will not load). The
  ROM is rebuilt only when `mods/` or the image scripts change.
- **Boot:** the same path as the passing `test` workflow (`scripts/ci/emulator-test.sh`): headless emulator
  (`-no-window -gpu swiftshader_indirect -no-audio -no-boot-anim -camera-back none -accel on`, plus
  `-memory 4096 -cores 4`), the same AVD config, and a wait (600 s) until the phone is **ready**: `sys.boot_completed`
  and `dev.bootcomplete` are 1, the boot animation has stopped, SystemUI runs and an activity is resumed on top.
  Only then does the release say `status: live`. A cached snapshot that doesn't reach ready is deleted from the
  cache and rebuilt by a cold boot; then the stock image, as before.
- **Watchdog:** during the session the phone is checked every 30 s. If the emulator exits, hangs, or isn't ready for
  3 checks in a row, it is restarted (snapshot, then cold boot, then stock) on the same display and tunnel, so the
  URL doesn't change. The release keeps `status: live` and says `phone: restarting|ok` and `phone_note: <why>`;
  after 4 failed restarts it reports `status: failed`.
  The screen reaches noVNC through **scrcpy** on the Xvfb display, so a display problem can't stop the boot.
  The old live workflow ran the emulator *windowed* on Xvfb with a different AVD; that is the suspected cause of
  the sessions that never showed a booted phone.
- **Failures:** if DarkROM fails to build or boot, the stock Google image boots instead (`rom: stock`,
  `rom_error: <why>`), so there is still a working phone. If that also fails: `status: failed`, `reason: <why>`.
  Diagnostics (emulator `-verbose`, logcat tail, `adb devices`, getprop, a screenshot) are printed in the job log and
  uploaded as the `live-diag` artifact. The `debug` input collects them for every boot.
- **Stop:** cancel the run. A fresh start cancels any other live run.
- **Extend:** the app writes `renew: yes`; 6 min before expiry the run dispatches the next one (max 5 renewals,
  350 min per job). **Renew is for active use only, not a 24/7 phone**: every minute is billed runner time.

**Password visibility:** `workflow_dispatch` inputs, including `pw`, can be seen by anyone who can view this
repo's Actions runs. The workflow masks it in logs, but the input itself is not secret. The app therefore sends a
random one-time password per session; rotate it every session and never reuse a real password here.
`scripts/ci/live.sh` is the session helper (`publish state display urls boot golive serve shutdown`).

See `AGENTS.md` for the rules the AI agent follows.
