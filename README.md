# OpenCode v2 on Termux — native installer

Install [OpenCode](https://opencode.ai) v2 on Android/Termux as a **native aarch64 binary**.
No root. No proot. No chroot. No Ubuntu. No manual fiddling.

<p align="center">
  <code>curl -fsSL https://raw.githubusercontent.com/Zexchek/opencode-termux/main/one-shot.sh | bash</code>
</p>

That is the whole installation. The script is idempotent — run it again any time and it will
skip what is already installed, repair what is broken, and verify that OpenCode actually starts.

> Русская версия: [README.ru.md](README.ru.md)

## Autonomous APK: Micro-VM without Termux

The repository also contains a second, fully independent option — **OpenCode Pocket VM**.
The APK bundles QEMU, the Alpine Linux kernel, an initramfs with `opencode`, and a persistent
ext4 disk. The app starts the Micro-VM itself and opens the official OpenCode Web UI at
`http://127.0.0.1:4096`. No Termux, root, proot, or external runtime is required.

* arm64 Android 8+ (targetSdk 28, sideload only);
* QEMU TCG, so the first boot takes about 30–90 seconds;
* workspace inside the VM is `/root/workspace`, mounted from the app's `filesDir/workspace`
  through virtio-9p;
* OpenCode login/session data lives on the persistent ext4 disk inside the app;
* nothing is exposed externally: the port is reachable only on `127.0.0.1`;
* OAuth providers that use a localhost callback are supported through an automatic
  host→guest port bridge.

Download the APK and open it with the Android package installer:

```bash
gh release download pocket-latest -R Zexchek/opencode-termux \
  -p opencode-pocket.apk -D /sdcard/Download --clobber
# then open /sdcard/Download/opencode-pocket.apk in a file manager
# or, from adb shell / a terminal app:
am start -a android.intent.action.VIEW \
  -d file:///sdcard/Download/opencode-pocket.apk \
  -t application/vnd.android.package-archive
```

> If an earlier demo wrapper (`0.1.0`) is already installed, uninstall it first:
> the APK now has a stable CI signing key, so the old debug signature does not match.
> The VM runtime is unchanged; only the wrapper is replaced.

Builds run entirely in GitHub Actions: `ubuntu-24.04-arm` builds Alpine/initramfs,
`ubuntu-latest` packages QEMU into `jniLibs` and assembles the APK. Scripts:
`scripts/build-guest-os.sh`, `scripts/fetch-qemu.sh`.

## Why this repo exists

The official installer does not work on Termux:

```bash
curl -fsSL https://opencode.ai/v2/install | bash
# main: line 235: which: command not found
```

Three separate problems stack up:

| # | Problem | Why it breaks |
|---|---------|---------------|
| 1 | `which` is missing in Termux | `set -euo pipefail` aborts the script; `which` lives in `debianutils`, not installed by default |
| 2 | The script needs `unzip` | not installed by default either |
| 3 | The binary is linked against **glibc** | Android's Bionic loader cannot run it: `error while loading shared libraries: … cannot open shared object file` |

And a nasty fourth one: if the installer runs inside a wrapper without `set -e`, it keeps going
after the failure and reports **success** — while the binary was never downloaded.
That is exactly the "successful install that does not start" trap.

## How it works here

1. **glibc runtime from the Termux glibc repo** — `glibc`, `glibc-runner`, `bash-glibc`.
   The binary is executed through `grun` (which is `ld.so <binary>`), so the dynamic loader is
   the glibc one, and the ARM64 build runs natively at full speed.
2. **Downloaded straight from the npm registry** — `@opencode/cli-linux-arm64`, with a mirror
   fallback and resumable download.
3. **DNS works** — patched glibc reads `$PREFIX/etc/resolv.conf`; the script writes it if empty.
   No `LD_PRELOAD` shim, no hacks.
4. **Wrapper clears `LD_LIBRARY_PATH`/`LD_PRELOAD`** before exec — otherwise child tools
   (`git`, `rg`, `node`, `bash`) pick up glibc libraries and die with
   `libm.so has bad ELF magic`.
5. **Upstream auto-update is disabled** (`autoupdate: false`) because it would pull the
   glibc-hostile build path; instead you get `opencode update`, which re-downloads natively.

## Commands after install

| Command | What it does |
|---------|--------------|
| `opencode` | TUI in the terminal |
| `opencode run "..."` | one-shot task, non-interactive |
| `opencode-web` | web UI on `http://127.0.0.1:4096` (prints its own password) |
| `opencode providers` | add API keys (free models available) |
| `opencode update` | re-download the latest binary natively |
| `opencode update 2.0.33` | pin a specific version |

## Which script to use

| File | Size | Purpose |
|------|------|---------|
| `one-shot.sh` | 4 KB | zero questions, zero variables — paste and wait. Fits in a single Telegram message |
| `install.sh` | 10 KB | the normal installer with readable progress output |
| `super-install.sh` | 28 KB | everything above + preflight checks, per-step report, `--check-only`, `--update`, `--no-storage`, log file |
| `uninstall.sh` | 700 B | removes wrappers and the binary, leaves your config alone |

```bash
# the thorough one, with a full report of every check
bash super-install.sh

# diagnosis only, changes nothing
bash super-install.sh --check-only

# mirror, if raw.githubusercontent.com is slow
curl -fsSL https://cdn.jsdelivr.net/gh/Zexchek/opencode-termux@main/one-shot.sh | bash
```

## Requirements

- Termux **from F-Droid or GitHub releases** (the Play Store build is outdated and breaks)
- aarch64 device (any modern phone — Snapdragon, Dimensity, Exynos)
- ~350 MB free (binary unpacks to ~200 MB)
- a working internet connection

## Battery: stop Android from killing Termux

On Xiaomi/Redmi/POCO, Realme, OPPO, vivo and Samsung, Android aggressively freezes background
apps. Without this step, long sessions die when the screen locks:

**Settings → Apps → Termux → Battery → Unrestricted** (and lock the app in the recent-apps list).

`opencode-web` runs `termux-wake-lock` automatically.

## Troubleshooting

**`opencode: error while loading shared libraries`**
The binary is missing. Re-run the installer — it verifies the file size and re-downloads if needed.

**`libm.so has bad ELF magic`**
You have `LD_LIBRARY_PATH` pointing at glibc libs while running Bionic tools. Use the `opencode`
wrapper (it clears the variable) instead of calling the raw binary.

**`opencode: command not found`**
`$PREFIX/bin` is not in `PATH`, or the wrapper was removed. Re-run `install.sh`.

**Download stalls at a few percent**
The npm registry CDN can be slow in some regions. The installer retries, resumes (`-C -`), and
falls back to `registry.npmmirror.com`.

## Verified on

POCO X6 Pro 5G (MediaTek Dimensity 8300 Ultra, Android 16, SDK 36), Termux from GitHub,
OpenCode `v2.0.32` — installed, `--version` matches, `opencode serve` answers HTTP 200,
web UI reachable, repeat runs are no-ops.

## Alternatives

- [`Thr45hx/opencode-termux-native`](https://github.com/Thr45hx/opencode-termux-native) — instructions
- [`guysoft/opencode-termux`](https://github.com/guysoft/opencode-termux) — instructions

Both are guides you follow by hand. This repo is an installer that does it and checks its own work.

## License

MIT — see [LICENSE](LICENSE).
