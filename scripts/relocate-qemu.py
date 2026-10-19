#!/usr/bin/env python3
"""Упаковывает Termux QEMU в nativeLibraryDir Android-приложения.

QEMU из Termux — aarch64/bionic и уже проверен на Android. Проблема только в
именах зависимостей: Android разрешает в jniLibs файлы вида lib*.so, а Termux
использует libz.so.1, libjpeg.so.8 и т.п. Скрипт переименовывает библиотеки,
правит SONAME/NEEDED через patchelf и кладёт QEMU как libvmm.so.

Системные библиотеки Android (libc.so, libm.so, libdl.so, liblog.so) не
копируются — их даёт система.
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys

SYSTEM_LIBS = {
    "libc.so", "libm.so", "libdl.so", "liblog.so", "libandroid.so",
    "libEGL.so", "libGLESv2.so", "libnativewindow.so", "libsync.so",
    "libvulkan.so", "libz.so", "ld-android.so",
}


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    raise SystemExit(1)


def run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess:
    p = subprocess.run(cmd, capture_output=True, text=True)
    if check and p.returncode != 0:
        die(f"команда не удалась: {' '.join(cmd)}\n{p.stderr[-1000:]}")
    return p


def dynamic(path: str) -> str:
    return run(["readelf", "-d", path]).stdout


def needed(path: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"\(NEEDED\).*?\[([^]]+)]", dynamic(path))]


def soname(path: str) -> str | None:
    m = re.search(r"\(SONAME\).*?\[([^]]+)]", dynamic(path))
    return m.group(1) if m else None


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--termux-root", required=True)
    ap.add_argument("--jni-dir", required=True)
    ap.add_argument("--assets-dir", required=True)
    ap.add_argument("--patchelf", default=shutil.which("patchelf") or "patchelf")
    args = ap.parse_args()

    termux = os.path.abspath(args.termux_root)
    jni = os.path.abspath(args.jni_dir)
    assets = os.path.abspath(args.assets_dir)
    qemu = os.path.join(termux, "usr", "bin", "qemu-system-aarch64")
    libdir = os.path.join(termux, "usr", "lib")
    if not os.path.isfile(qemu):
        die(f"нет QEMU: {qemu}")
    if not os.path.isdir(libdir):
        die(f"нет каталога библиотек: {libdir}")

    def find(name: str) -> str | None:
        direct = os.path.join(libdir, name)
        if os.path.exists(direct):
            return os.path.realpath(direct)
        for p in glob.glob(os.path.join(libdir, name + "*")):
            return os.path.realpath(p)
        # На случай библиотек в подкаталогах.
        for p in glob.glob(os.path.join(libdir, "**", name), recursive=True):
            return os.path.realpath(p)
        return None

    # Рекурсивный обход зависимостей QEMU.
    seen: set[str] = set()
    order: list[str] = []
    missing: set[str] = set()

    def walk(path: str) -> None:
        path = os.path.realpath(path)
        if path in seen:
            return
        seen.add(path)
        order.append(path)
        for dep in needed(path):
            found = find(dep)
            if found:
                walk(found)
            elif dep not in SYSTEM_LIBS:
                missing.add(dep)

    walk(qemu)
    if missing:
        die("не найдены зависимости (не системные Android): " + ", ".join(sorted(missing)))

    # canonical (SONAME) -> реальный файл
    canonical: dict[str, str] = {}
    for path in order:
        if path == os.path.realpath(qemu):
            continue
        name = soname(path) or os.path.basename(path)
        canonical.setdefault(name, path)

    used: set[str] = set()

    def new_name(name: str) -> str:
        if re.fullmatch(r"lib.*\.so", name):
            return name
        base = re.sub(r"\.so.*$", "", name)
        suffix = name[len(base):].replace(".", "_")
        candidate = re.sub(r"[^A-Za-z0-9_.-]", "_", base + suffix + ".so")
        i = 1
        original = candidate
        while candidate in used:
            candidate = re.sub(r"\.so$", f"_{i}.so", original)
            i += 1
        used.add(candidate)
        return candidate

    canon_new: dict[str, str] = {}
    for name in canonical:
        canon_new[name] = new_name(name)

    # Любое имя, которое может встретиться в NEEDED (SONAME, basename),
    # отображаем на каноническое новое имя.
    mapping: dict[str, str] = {}
    for name, path in canonical.items():
        target = canon_new[name]
        mapping[name] = target
        mapping[os.path.basename(path)] = target
        s = soname(path)
        if s:
            mapping[s] = target
    mapping[os.path.basename(qemu)] = "libvmm.so"

    if os.path.isdir(jni):
        shutil.rmtree(jni)
    os.makedirs(jni)
    libout = jni

    for name, path in canonical.items():
        shutil.copy2(path, os.path.join(libout, canon_new[name]))

    qemu_out = os.path.join(jni, "libvmm.so")
    shutil.copy2(qemu, qemu_out)

    all_bins = [os.path.join(libout, f) for f in os.listdir(libout)] + [qemu_out]
    for path in all_bins:
        if path != qemu_out:
            run([args.patchelf, "--set-soname", os.path.basename(path), path])
        run([args.patchelf, "--set-rpath", "$ORIGIN", path])
        for old, new in mapping.items():
            if old != new:
                run([args.patchelf, "--replace-needed", old, new, path], check=False)

    # Проверяем, что после patchelf не осталось ссылок на переименованные
    # библиотеки. Системные Android-библиотеки не проверяем.
    present = set(os.listdir(libout))
    for path in all_bins:
        for dep in needed(path):
            if dep in SYSTEM_LIBS or dep in present:
                continue
            die(f"{os.path.basename(path)} всё ещё требует {dep}")

    for f in os.listdir(libout):
        os.chmod(os.path.join(libout, f), 0o755)
    os.chmod(qemu_out, 0o755)

    rom = os.path.join(termux, "usr", "share", "qemu", "efi-virtio.rom")
    if not os.path.isfile(rom):
        die(f"нет QEMU-данных: {rom}")
    qemu_assets = os.path.join(assets, "qemu")
    os.makedirs(qemu_assets, exist_ok=True)
    shutil.copy2(rom, os.path.join(qemu_assets, "efi-virtio.rom"))

    total = sum(os.path.getsize(os.path.join(libout, f)) for f in present) + os.path.getsize(qemu_out)
    print(f"jniLibs: {len(present)} библиотек, {total / 1024 / 1024:.1f} MiB")
    print(f"assets/qemu/efi-virtio.rom: {os.path.getsize(rom)} байт")


if __name__ == "__main__":
    main()
