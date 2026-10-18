#!/data/data/com.termux/files/usr/bin/bash
# uninstall.sh — убрать нативную установку OpenCode, поставленную install.sh
set -euo pipefail
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
say(){ printf '\033[1;36m[opencode]\033[0m %s\n' "$*"; }

say "Удаляю врапперы…"
rm -f "$PREFIX/bin/opencode" "$PREFIX/bin/opencode-web"
say "Удаляю бинарь и установщик…"
rm -rf "$HOME_DIR/agents/opencode"
say "Удаляю пароль веб-режима…"
rm -f "$HOME_DIR/.opencode_pass"
say "Готово. (glibc-пакеты и ~/.config/opencode не тронуты)"
