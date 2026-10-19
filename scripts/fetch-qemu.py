#!/usr/bin/env python3
"""Скачивает QEMU и его зависимости из репозитория Termux.

Пакеты Termux — aarch64/bionic. Нам не нужно исполнять их на CI-хосте:
deb-архивы просто распаковываются, а relocate-qemu.py переименовывает
разделяемые библиотеки для Android jniLibs.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

REPO = "https://packages.termux.dev/apt/termux-main"
INDEX_URL = f"{REPO}/dists/stable/main/binary-aarch64/Packages"
QEMU_PACKAGE = "qemu-system-aarch64-headless"


def log(msg: str) -> None:
    print(f"\n==> {msg}", flush=True)


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    raise SystemExit(1)


def fetch(url: str, out: Path) -> None:
    if out.is_file() and out.stat().st_size:
        return
    out.parent.mkdir(parents=True, exist_ok=True)
    for attempt in range(1, 6):
        try:
            log(f"скачиваю {url}")
            with urllib.request.urlopen(url, timeout=90) as r, open(f"{out}.part", "wb") as f:
                shutil.copyfileobj(r, f, 1024 * 1024)
            os.replace(f"{out}.part", out)
            return
        except Exception as e:  # noqa: BLE001
            print(f"  попытка {attempt}: {e}", file=sys.stderr)
            time.sleep(2 * attempt)
    die(f"не удалось скачать {url}")


def parse_index(text: str) -> dict[str, dict[str, str]]:
    packages: dict[str, dict[str, str]] = {}
    block: dict[str, str] = {}
    last = ""
    for line in text.splitlines() + [""]:
        if not line:
            if "Package" in block:
                packages[block["Package"]] = block
            block = {}
            last = ""
            continue
        if line[0] in " \t" and last:
            block[last] += " " + line.strip()
            continue
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        block[k] = v.strip()
        last = k
    return packages


def dep_names(value: str) -> list[str]:
    out: list[str] = []
    for part in value.split(","):
        # alternatives: первый вариант, который есть в индексе, выберет resolve()
        for alt in part.split("|"):
            alt = alt.strip()
            alt = re.sub(r"\s*\(.*?\)\s*", "", alt)
            if alt:
                out.append(alt)
                break
    return out


def resolve(packages: dict[str, dict[str, str]], root_name: str, root_version: str | None) -> list[dict[str, str]]:
    providers: dict[str, str] = {}
    for name, p in packages.items():
        providers[name] = name
        for prov in p.get("Provides", "").split(","):
            prov = prov.strip()
            if prov:
                providers[prov] = name

    selected: dict[str, dict[str, str]] = {}
    queue = [root_name]
    while queue:
        name = queue.pop(0)
        real = providers.get(name, name)
        p = packages.get(real)
        if not p:
            # so:/cmd: и прочие виртуальные зависимости Termux обычно не
            # используются, но не ломаем сборку из-за них.
            print(f"  пропускаю виртуальную/неизвестную зависимость: {name}", file=sys.stderr)
            continue
        if real in selected:
            continue
        selected[real] = p
        for dep in dep_names(p.get("Depends", "")):
            if dep not in selected and providers.get(dep, dep) not in selected:
                queue.append(dep)

    if root_name not in selected:
        die(f"пакет {root_name} не найден")
    if root_version and selected[root_name].get("Version") != root_version:
        die(f"{root_name}: нужна версия {root_version}, в индексе {selected[root_name].get('Version')}")
    return list(selected.values())


def extract_deb(deb: Path, dest: Path) -> None:
    dest.mkdir(parents=True, exist_ok=True)
    dpkg = shutil.which("dpkg-deb")
    if dpkg:
        subprocess.run([dpkg, "-x", str(deb), str(dest)], check=True)
        return
    # Termux: ar p file data.tar.xz | tar -xJ
    names = subprocess.run(["ar", "t", str(deb)], capture_output=True, text=True, check=True).stdout.split()
    data = next((n for n in names if n.startswith("data.tar")), None)
    if not data:
        die(f"в {deb} нет data.tar")
    raw = subprocess.run(["ar", "p", str(deb), data], check=True, capture_output=True)
    subprocess.run(["tar", "-x", "-C", str(dest)], input=raw.stdout, check=True)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo-root", default=os.getcwd())
    ap.add_argument("--qemu-version", default="1:11.1.2")
    args = ap.parse_args()

    root = Path(args.repo_root).resolve()
    cache = root / "build" / "qemu-cache"
    work = root / "build" / "qemu"
    cache.mkdir(parents=True, exist_ok=True)

    index = cache / "Packages"
    fetch(INDEX_URL, index)
    packages = parse_index(index.read_text(errors="replace"))
    chosen = resolve(packages, QEMU_PACKAGE, args.qemu_version)

    debs = cache / "debs"
    termux = work / "termux"
    if termux.exists():
        shutil.rmtree(termux)
    termux.mkdir(parents=True)

    for p in chosen:
        name = p["Package"]
        version = p.get("Version", "0")
        filename = p.get("Filename")
        if not filename:
            die(f"у {name} нет Filename")
        out = debs / f"{name}_{re.sub(r'[^A-Za-z0-9_.-]', '_', version)}_{p.get('Architecture', 'aarch64')}.deb"
        fetch(f"{REPO}/{filename}", out)
        expected = p.get("SHA256", "")
        if expected:
            h = hashlib.sha256(out.read_bytes()).hexdigest()
            if h != expected:
                die(f"sha256 не совпал: {out}")
        log(f"распаковываю {name} {version}")
        extract_deb(out, termux)

    qemu = termux / "data" / "data" / "com.termux" / "files" / "usr" / "bin" / "qemu-system-aarch64"
    if not qemu.is_file():
        die(f"после распаковки нет {qemu}")

    jni = root / "apk" / "app" / "src" / "main" / "jniLibs" / "arm64-v8a"
    assets = root / "apk" / "app" / "src" / "main" / "assets"
    assets.mkdir(parents=True, exist_ok=True)
    script = Path(__file__).with_name("relocate-qemu.py")
    cmd = [
        sys.executable, str(script),
        "--termux-root", str(termux / "data" / "data" / "com.termux" / "files"),
        "--jni-dir", str(jni),
        "--assets-dir", str(assets),
    ]
    log("переименовываю и патчу библиотеки")
    subprocess.run(cmd, check=True)

    log("QEMU готов")


if __name__ == "__main__":
    main()
