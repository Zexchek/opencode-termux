#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
#  install.sh — OpenCode v2 на Termux НАТИВНО (Android · aarch64)
#  Без root. Без proot. Без chroot.
#
#  Почему не официальный установщик:
#    `curl -fsSL https://opencode.ai/v2/install | bash` на Termux:
#      1) качает glibc-бинарь, который Android не запускает напрямую;
#      2) зовёт `which` (в Termux его может не быть) и из-за `set -euo pipefail`
#         ПАДАЕТ ПОСЕРЕДИНЕ — бинарь не устанавливается;
#      3) дописывает ~/.opencode/bin в ~/.bashrc;
#      4) его авто-апдейтер потом снова ломает установку.
#
#  Этот установщик:
#    1) ставит glibc-рантайм Termux (glibc-repo + glibc + glibc-runner + bash-glibc)
#    2) качает официальный glibc arm64-бинарь прямо из npm (без `which`)
#    3) кладёт его в ~/agents/opencode/ и делает враппер $PREFIX/bin/opencode,
#       который запускает бинарь через `grun` (DNS и либки — из коробки)
#    4) выключает авто-апдейтер и добавляет команду `opencode-web`
#
#  Использование:
#    bash install.sh                  # поставить / обновить до latest
#    bash install.sh --version 2.0.32
#    bash install.sh --update         # только перекачать бинарь
# ============================================================================
set -euo pipefail

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
GLIBC_DIR="$PREFIX/glibc"
GRUN="$GLIBC_DIR/bin/grun"
APPDIR="$HOME_DIR/agents/opencode"
BIN="$APPDIR/opencode"
WRAPPER="$PREFIX/bin/opencode"
WEBWRAP="$PREFIX/bin/opencode-web"
CONFIG_DIR="$HOME_DIR/.config/opencode"
META_URL="https://opencode.ai/update/api/latest/cli/npm"
NPM_BASE="https://registry.npmjs.org"

C_CYAN=$'\033[1;36m'; C_GRN=$'\033[1;32m'; C_YLW=$'\033[1;33m'
C_RED=$'\033[1;31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
say()  { printf '%s[opencode]%s %s\n'  "$C_CYAN" "$C_RST" "$*"; }
ok()   { printf '%s[   ok   ]%s %s\n'  "$C_GRN"  "$C_RST" "$*"; }
warn() { printf '%s[opencode]%s %s\n'  "$C_YLW"  "$C_RST" "$*"; }
die()  { printf '%s[ ERROR  ]%s %s\n'  "$C_RED"  "$C_RST" "$*" >&2; exit 1; }

# ---------------------------- аргументы ------------------------------------
UPDATE=0; WANT_VER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --update)      UPDATE=1; shift ;;
    --version|-v)  WANT_VER="${2:-}"; [ -n "$WANT_VER" ] || die "--version требует номер"; shift 2 ;;
    -h|--help)     sed -n '2,22p' "$0"; exit 0 ;;
    *)             warn "пропускаю неизвестный аргумент: $1"; shift ;;
  esac
done

# ---------------------------- префлайт -------------------------------------
[ -d "$PREFIX" ] || die "Это не Termux ($PREFIX не найден)."
case "$(uname -m)" in aarch64|arm64) : ;; *) die "Только arm64/aarch64, а тут: $(uname -m)" ;; esac
[ -d "$HOME_DIR" ] || die "\$HOME не найден: $HOME_DIR"
ok "Платформа: $(getprop ro.product.manufacturer 2>/dev/null || echo '?') $(getprop ro.product.model 2>/dev/null || echo '?') · $(uname -m)"

# ---------------------------- пакеты ---------------------------------------
if [ "$UPDATE" = 0 ]; then
  say "Обновляю индексы пакетов…"
  pkg update -y >/dev/null 2>&1 || true

  if ! dpkg -s glibc-repo >/dev/null 2>&1; then
    say "Подключаю glibc-репозиторий Termux…"
    pkg install -y glibc-repo >/dev/null 2>&1 || die "не удалось поставить glibc-repo"
    pkg update -y >/dev/null 2>&1 || true
  fi

  say "Ставлю glibc + glibc-runner + bash-glibc + утилиты…"
  pkg install -y glibc glibc-runner bash-glibc curl tar >/dev/null 2>&1 \
    || die "pkg install провалился (glibc/glibc-runner)"
  pkg install -y git ripgrep >/dev/null 2>&1 || warn "git/ripgrep не встали (не критично)"
fi

[ -x "$GRUN" ] || die "grun не найден: $GRUN — glibc-runner не установлен"
ok "glibc-рантайм на месте"

# ---------------------------- DNS ------------------------------------------
RESOLV="$PREFIX/etc/resolv.conf"
if [ ! -s "$RESOLV" ] || ! grep -q '^nameserver' "$RESOLV" 2>/dev/null; then
  say "Прописываю DNS ($RESOLV)…"
  mkdir -p "$(dirname "$RESOLV")"
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$RESOLV"
fi

# ---------------------------- версия ---------------------------------------
if [ -n "$WANT_VER" ]; then
  ver="${WANT_VER#v}"
else
  say "Узнаю последнюю версию OpenCode…"
  meta="$(curl -fsSL --max-time 20 "$META_URL" || true)"
  ver="$(printf '%s' "$meta" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
  [ -n "$ver" ] || die "не смог определить версию (нет сети?)"
fi
ok "Версия: v$ver"

# ---------------------------- скачивание -----------------------------------
mkdir -p "$APPDIR"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/opencode.XXXXXX")"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

tgz="cli-linux-arm64-$ver.tgz"
url="$NPM_BASE/@opencode/cli-linux-arm64/-/$tgz"
say "Качаю бинарь (glibc arm64, ~92 МБ)…"
dl=0
for i in 1 2 3 4 5; do
  if curl -fL --retry 3 --retry-all-errors --connect-timeout 15 -C - "$url" -o "$tmp/$tgz" 2>/dev/null; then dl=1; break; fi
  warn "обрыв загрузки, повтор $i/5…"; sleep 2
done
[ "$dl" = 1 ] || die "не скачался $url"

tar -xzf "$tmp/$tgz" -C "$tmp" || die "архив битый (распаковка не удалась)"
src="$tmp/package/bin/opencode"
[ -f "$src" ] || die "в архиве нет package/bin/opencode"
case "$(head -c 4 "$src" | od -An -tx1 | tr -d ' \n')" in
  7f454c46) : ;; *) die "это не ELF-бинарь" ;;
esac
install -m755 "$src" "$BIN"
ok "Бинарь: $BIN ($(du -h "$BIN" | cut -f1))"

# апдейтер рядом — `opencode update` работает всегда (в том числе при запуске через curl | bash)
cat > "$APPDIR/update.sh" <<'UPD'
#!/data/data/com.termux/files/usr/glibc/bin/bash
# update.sh — перекачать бинарь OpenCode (нативно). Аргумент: версия (необязательно).
unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null || true
PREFIX="/data/data/com.termux/files/usr"
HOME="${HOME:-/data/data/com.termux/files/home}"
BIN="$HOME/agents/opencode/opencode"
TMP="${TMPDIR:-$PREFIX/tmp}"
VER="${1:-}"; VER="${VER#v}"
if [ -z "$VER" ]; then
  VER="$(curl -fsSL --max-time 20 https://opencode.ai/update/api/latest/cli/npm 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
  [ -n "$VER" ] || VER="$(curl -fsSL --max-time 20 https://registry.npmjs.org/@opencode/cli-linux-arm64/latest 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1)"
fi
[ -n "$VER" ] || { echo "opencode: не смог узнать версию (нет сети?)"; exit 1; }
echo "opencode: обновляюсь до v$VER…"
d="$(mktemp -d "$TMP/oc.XXXXXX")" || exit 1
got=0
for m in "https://registry.npmjs.org" "https://registry.npmmirror.com"; do
  if curl -fL --retry 3 -C - --connect-timeout 15 --max-time 900 \
       "$m/@opencode/cli-linux-arm64/-/cli-linux-arm64-$VER.tgz" -o "$d/o.tgz"; then
    [ "$(stat -c %s "$d/o.tgz" 2>/dev/null || echo 0)" -gt 80000000 ] && { got=1; break; }
  fi
done
[ "$got" = 1 ] || { rm -rf "$d"; echo "opencode: скачать не удалось"; exit 1; }
tar -xzf "$d/o.tgz" -C "$d" || { rm -rf "$d"; echo "opencode: архив битый"; exit 1; }
install -m755 "$d/package/bin/opencode" "$BIN" || { rm -rf "$d"; echo "opencode: не установилось"; exit 1; }
rm -rf "$d"
echo "opencode: готово — $("$PREFIX/glibc/bin/grun" "$BIN" --version 2>&1)"
UPD
chmod 755 "$APPDIR/update.sh"

# ---------------------------- враппер opencode -----------------------------
if [ -f "$WRAPPER" ] && ! grep -q "opencode-termux-native" "$WRAPPER" 2>/dev/null; then
  cp -f "$WRAPPER" "$WRAPPER.bak.$(date +%Y%m%d%H%M%S)" \
    && warn "Чужой opencode сохранён в бэкап (не тронут без нужды)."
fi
cat > "$WRAPPER" <<'WRAP'
#!/data/data/com.termux/files/usr/glibc/bin/bash
# opencode-termux-native wrapper
# чистим glibc-путь, чтобы у детей (bionic git/rg/bash) не ломались либы
unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null || true
PREFIX="/data/data/com.termux/files/usr"
HOME="${HOME:-/data/data/com.termux/files/home}"
APPDIR="$HOME/agents/opencode"
case "${1:-}" in
  update|upgrade) shift; exec /data/data/com.termux/files/usr/bin/bash "$APPDIR/update.sh" "$@" ;;
esac
exec "$PREFIX/glibc/bin/grun" "$APPDIR/opencode" "$@"
WRAP
chmod 755 "$WRAPPER"
ok "Враппер: $WRAPPER"

# ---------------------------- враппер opencode-web -------------------------
cat > "$WEBWRAP" <<'WEB'
#!/data/data/com.termux/files/usr/glibc/bin/bash
# opencode-web — поднять локальный веб-UI OpenCode с паролем
unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null || true
PREFIX="/data/data/com.termux/files/usr"
HOME="${HOME:-/data/data/com.termux/files/home}"
PORT="${1:-4096}"
PASS_FILE="$HOME/.opencode_pass"
if [ ! -s "$PASS_FILE" ]; then
  head -c 64 /dev/urandom | tr -dc 'a-zA-Z0-9' | head -c 10 > "$PASS_FILE"
fi
PASS="$(cat "$PASS_FILE")"
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock 2>/dev/null || true
export OPENCODE_SERVER_PASSWORD="$PASS"
export OPENCODE_SERVER_USERNAME="${OPENCODE_SERVER_USERNAME:-opencode}"
printf '\n  🚀 OPENCODE WEB\n  ─────────────────────────────\n'
printf '  🌐 Адрес:   http://127.0.0.1:%s\n' "$PORT"
printf '  👤 Логин:   opencode\n'
printf '  🔑 Пароль:  %s\n' "$PASS"
printf '  ─────────────────────────────\n  Ctrl+C — стоп\n\n'
exec "$PREFIX/glibc/bin/grun" "$HOME/agents/opencode/opencode" serve --hostname 127.0.0.1 --port "$PORT"
WEB
chmod 755 "$WEBWRAP"
ok "Веб-режим: $WEBWRAP"

# ---------------------------- конфиг ---------------------------------------
CFG_JSONC="$CONFIG_DIR/opencode.jsonc"; CFG_JSON="$CONFIG_DIR/opencode.json"
if [ ! -f "$CFG_JSONC" ] && [ ! -f "$CFG_JSON" ]; then
  mkdir -p "$CONFIG_DIR"
  printf '{\n  "$schema": "https://opencode.ai/config.json",\n  "autoupdate": false\n}\n' > "$CFG_JSONC"
  ok "Авто-апдейтер выключен ($CFG_JSONC)"
fi

# ---------------------------- проверка -------------------------------------
say "Проверяю запуск…"
if out="$("$WRAPPER" --version 2>&1)"; then
  ok "Готово: ${C_GRN}${out}${C_RST}"
else
  warn "Враппер ответил: $out"
  die "opencode не запустился"
fi

cat <<EOF

${C_GRN}══ OpenCode установлен нативно (без root/proot) ══${C_RST}

  ${C_DIM}Запуск:${C_RST}    opencode             ${C_DIM}(TUI)${C_RST}
  ${C_DIM}Разово:${C_RST}    opencode run "..."   ${C_DIM}(одна задача)${C_RST}
  ${C_DIM}Веб-UI:${C_RST}    opencode-web         ${C_DIM}(http://127.0.0.1:4096 + пароль)${C_RST}
  ${C_DIM}Ключи:${C_RST}     opencode providers   ${C_DIM}(есть бесплатные модели)${C_RST}
  ${C_DIM}Апдейт:${C_RST}    opencode update      ${C_DIM}(НЕ 'opencode upgrade')${C_RST}

  ${C_YLW}Советы для Xiaomi/Realme/OPPO:${C_RST}
   • Настройки → Приложения → Termux → Батарея → «Без ограничений» + автозапуск.
   • Держать сессию живой: ${C_DIM}termux-wake-lock${C_RST}
   • Клаву в TUI можно вызвать: «Недавние» → назад в Termux.
EOF
