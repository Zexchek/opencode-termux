#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  super-install.sh — OpenCode v2 на Termux: «поставил и забыл»
#  Android · aarch64 · БЕЗ root · БЕЗ proot · БЕЗ chroot
#
#  Что делает:
#    0) префлайт: Termux? arm64? место на диске? сеть?
#    1) хранилище: termux-setup-storage + проверка ~/storage
#    2) лечит пакетный менеджер (dpkg --configure -a, apt-get -f install)
#    3) ставит glibc-рантайм + утилиты (с повторами и альтернативами)
#    4) проверяет DNS (resolv.conf) и работоспособность glibc
#    5) качает официальный бинарь OpenCode из npm (несколько зеркал,
#       докачка, проверка размера и ELF)
#    6) ставит врапперы `opencode` и `opencode-web`
#    7) выключает авто-апдейтер OpenCode
#    8) ПРОВЕРЯЕТ: --version, запуск веб-сервера (smoke-test)
#    9) печатает отчёт по каждому шагу и подсказки по ошибкам
#
#  Запуск:
#    bash super-install.sh                 # всё поставить (спросит про хранилище)
#    bash super-install.sh --yes           # без вопросов
#    bash super-install.sh --no-storage    # не трогать хранилище
#    bash super-install.sh --check-only    # НИЧЕГО не менять, только диагностика
#    bash super-install.sh --version 2.0.32
#    bash super-install.sh --update        # только перекачать бинарь
#    bash super-install.sh --skip-tests    # не запускать smoke-test сервера
#
#  Если bash ругается «cannot find libc.so» — у тебя глобально выставлен
#  LD_LIBRARY_PATH от glibc. Сначала выполни:  unset LD_LIBRARY_PATH
# =============================================================================

unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null || true

# ------------------------------ соглашения -----------------------------------
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
GLIBC_DIR="$PREFIX/glibc"
GLD="$GLIBC_DIR/lib/ld-linux-aarch64.so.1"
GRUN="$GLIBC_DIR/bin/grun"
GLIBC_BASH="$GLIBC_DIR/bin/bash"
APPDIR="$HOME_DIR/agents/opencode"
BIN="$APPDIR/opencode"
WRAPPER="$PREFIX/bin/opencode"
WEBWRAP="$PREFIX/bin/opencode-web"
CONFIG_DIR="$HOME_DIR/.config/opencode"
RESOLV="$PREFIX/etc/resolv.conf"
META_URL="https://opencode.ai/update/api/latest/cli/npm"
NPM_PKG="@opencode/cli-linux-arm64"
MIRRORS=(
  "https://registry.npmjs.org"
  "https://registry.npmmirror.com"
)
FALLBACK_VER="2.0.32"
MIN_TGZ_BYTES=80000000      # бинарь ~92 МБ; меньше — точно обрыв
LOGFILE="$HOME_DIR/.opencode-install.log"
TMPDIR_OK="${TMPDIR:-$PREFIX/tmp}"
mkdir -p "$TMPDIR_OK" 2>/dev/null || true

# ------------------------------ флаги ---------------------------------------
DO_STORAGE=1; CHECK_ONLY=0; DO_TESTS=1; UPDATE=0; WANT_VER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y)        shift ;;   # совместимость: вопросов в скрипте больше нет
    --no-storage)    DO_STORAGE=0; shift ;;
    --check-only)    CHECK_ONLY=1; DO_TESTS=0; shift ;;
    --skip-tests)    DO_TESTS=0; shift ;;
    --update)        UPDATE=1; shift ;;
    --version|-v)    WANT_VER="${2:-}"; shift 2 ;;
    -h|--help)       sed -n '2,30p' "$0"; exit 0 ;;
    *)               shift ;;
  esac
done
[ -n "$WANT_VER" ] && WANT_VER="${WANT_VER#v}"
[ "$CHECK_ONLY" = 1 ] && UPDATE=0 DO_STORAGE=0

# ------------------------------ лог -----------------------------------------
: > "$LOGFILE" 2>/dev/null || LOGFILE=""
LOGQ="${LOGFILE:-/dev/null}"
log() { [ -n "$LOGFILE" ] && printf '%s | %s\n' "$(date '+%F %T')" "$*" >>"$LOGFILE"; return 0; }

# ------------------------------ вывод ----------------------------------------
if [ -t 1 ]; then
  C_B=$'\033[1;36m'; C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'
  C_RD=$'\033[1;31m'; C_D=$'\033[2m'; C_0=$'\033[0m'
else
  C_B=""; C_G=""; C_Y=""; C_RD=""; C_D=""; C_0=""
fi
step() { printf '\n%s▶ %s%s\n' "$C_B" "$*" "$C_0"; log "STEP: $*"; }
ok()   { printf '  %s✔%s %s\n' "$C_G"  "$C_0" "$*"; log "OK: $*"; }
warn() { printf '  %s!%s %s\n' "$C_Y"  "$C_0" "$*"; log "WARN: $*"; }
err()  { printf '  %s✘%s %s\n' "$C_RD" "$C_0" "$*"; log "ERR: $*"; }
dim()  { printf '    %s%s%s\n' "$C_D"  "$*" "$C_0"; }
hr()   { printf '%s──────────────────────────────────────────────%s\n' "$C_D" "$C_0"; }

# ------------------------------ отчёт ---------------------------------------
R_NAME=(); R_STATE=(); R_NOTE=()
rep() { R_NAME+=("$1"); R_STATE+=("$2"); R_NOTE+=("${3:-}"); }

# ------------------------------ утилиты -------------------------------------
has_pkg()  { dpkg -s "$1" >/dev/null 2>&1; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

retry() {                    # retry <попытки> <пауза> <команда...>
  local n="$1" d="$2"; shift 2
  local i=1
  while [ "$i" -le "$n" ]; do
    if "$@" >>"$LOGQ" 2>&1; then return 0; fi
    warn "попытка $i/$n не удалась: $*"
    [ "$i" -lt "$n" ] && sleep "$d"
    i=$((i+1))
  done
  return 1
}

fetch() {                    # fetch <url> <out> [минимальный размер]
  local url="$1" out="$2" minsz="${3:-1}"
  local i sz
  for i in 1 2 3; do
    if curl -fL --retry 3 --retry-all-errors --connect-timeout 15 \
            -C - --max-time 900 "$url" -o "$out" >>"$LOGQ" 2>&1; then
      sz=0; [ -f "$out" ] && sz="$(stat -c %s "$out" 2>/dev/null || echo 0)"
      if [ "${sz:-0}" -ge "$minsz" ]; then return 0; fi
      warn "файл неполный ($sz < $minsz) — перекачиваю"
      rm -f "$out"
    fi
    [ "$i" -lt 3 ] && sleep 2
  done
  return 1
}

pkg_install() {              # само-лечащаяся установка пакетов
  local pkgs="$*"
  [ "$CHECK_ONLY" = 1 ] && return 0
  pkg install -y $pkgs >>"$LOGQ" 2>&1 && return 0
  warn "pkg install не прошёл — лечу dpkg и пробую снова…"
  dpkg --configure -a      >>"$LOGQ" 2>&1 || true
  apt-get -f install -y    >>"$LOGQ" 2>&1 || true
  pkg update -y            >>"$LOGQ" 2>&1 || true
  pkg install -y $pkgs     >>"$LOGQ" 2>&1 && return 0
  apt-get install -y $pkgs >>"$LOGQ" 2>&1
}

run_oc() { "$GLIBC_DIR/bin/grun" "$BIN" "$@"; }

ensure_glibc_repo() {
  local f="$PREFIX/etc/apt/sources.list.d/glibc.list"
  [ -f "$f" ] && return 0
  has_pkg glibc-repo && return 0
  [ "$CHECK_ONLY" = 1 ] && return 1
  warn "glibc-репозиторий не подключён — прописываю вручную"
  mkdir -p "$(dirname "$f")"
  printf 'deb https://packages-cf.termux.dev/apt/termux-glibc/ glibc stable\n' > "$f"
  apt-get update -y >>"$LOGQ" 2>&1 || pkg update -y >>"$LOGQ" 2>&1 || true
  return 0
}

# =============================================================================
#  0. ПРЕФЛАЙТ
# =============================================================================
step "0. Префлайт (устройство, место, сеть)"

[ -d "$PREFIX" ] || { err "Это не Termux: нет $PREFIX"; exit 1; }
HAS_TERMUX_TOOLS=0; have_cmd getprop && HAS_TERMUX_TOOLS=1
MODEL="$( [ "$HAS_TERMUX_TOOLS" = 1 ] && getprop ro.product.model 2>/dev/null || echo '?' )"
BRAND="$( [ "$HAS_TERMUX_TOOLS" = 1 ] && getprop ro.product.brand 2>/dev/null || echo '?' )"
ANDROID="$( [ "$HAS_TERMUX_TOOLS" = 1 ] && getprop ro.build.version.release 2>/dev/null || echo '?' )"
ok "Устройство: $BRAND $MODEL · Android $ANDROID"

ARCH="$(uname -m)"
case "$ARCH" in
  aarch64|arm64) ok "Архитектура: $ARCH" ;;
  *)             err "Нужен arm64/aarch64, а тут: $ARCH";  rep "Архитектура" "FAIL" "$ARCH"; exit 1 ;;
esac

FREE_KB="$(df -k "$HOME_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
if [ "${FREE_KB:-0}" -gt 400000 ]; then
  ok "Свободно в \$HOME: $(( FREE_KB / 1024 )) МБ"
else
  warn "Мало места: $(( ${FREE_KB:-0} / 1024 )) МБ (нужно ~400 МБ)"
fi

NET=0
if retry 3 3 curl -fsS --max-time 12 -o /dev/null https://registry.npmjs.org/; then NET=1
elif retry 2 3 curl -fsS --max-time 12 -o /dev/null https://opencode.ai/;  then NET=1
fi
if [ "$NET" = 1 ]; then ok "Сеть: есть"
else err "Сети нет (или блокировка). Включи интернет/VPN и запусти снова"; fi

# =============================================================================
#  1. ХРАНИЛИЩЕ
# =============================================================================
step "1. Хранилище (~/storage)"
if [ -d "$HOME_DIR/storage" ]; then
  ok "Уже настроено: $HOME_DIR/storage"
  rep "Хранилище" "OK" "есть"
elif [ "$DO_STORAGE" = 0 ]; then
  warn "Пропущено (--no-storage / --check-only)"
  rep "Хранилище" "SKIP" "отключено"
else
  pkg_install termux-tools
  if have_cmd termux-setup-storage; then
    dim "Android спросит доступ к файлам — можно разрешить, можно игнорировать (не критично)."
    termux-setup-storage >>"$LOGQ" 2>&1 || true
    i=0
    while [ "$i" -lt 12 ] && [ ! -d "$HOME_DIR/storage" ]; do sleep 1; i=$((i+1)); done
    if [ -d "$HOME_DIR/storage" ]; then
      ok "Хранилище подключено"; rep "Хранилище" "OK" "подключено"
    else
      warn "Разрешение не выдано (можно потом: termux-setup-storage)"
      rep "Хранилище" "WARN" "нет разрешения"
    fi
  else
    warn "termux-setup-storage недоступен"; rep "Хранилище" "WARN" "нет утилиты"
  fi
fi

# =============================================================================
#  2. ПАКЕТЫ
# =============================================================================
step "2. Пакеты (glibc-рантайм + утилиты)"
NEED_PKGS=0
for p in curl tar glibc glibc-runner bash-glibc; do has_pkg "$p" || NEED_PKGS=1; done
[ -x "$GRUN" ] || NEED_PKGS=1

if [ "$CHECK_ONLY" = 1 ]; then
  dim "Режим --check-only: пакеты не трогаю"
elif [ "$NEED_PKGS" = 0 ]; then
  ok "Все пакеты уже стоят — установка пропущена (быстрый режим)"
else
  dim "Обновляю индексы…"
  dpkg --configure -a >>"$LOGQ" 2>&1 || true
  pkg update -y      >>"$LOGQ" 2>&1 || apt-get update -y >>"$LOGQ" 2>&1 || true

  ensure_glibc_repo || warn "glibc-репозиторий подключить не удалось (попробую как пакет)"

  dim "Ставлю: curl tar glibc glibc-runner bash-glibc"
  if ! pkg_install curl tar glibc glibc-runner bash-glibc; then
    pkg_install glibc-repo   || true
    pkg update -y            >>"$LOGQ" 2>&1 || true
    pkg_install curl tar glibc glibc-runner bash-glibc || true
  fi

  dim "Полезное: git ripgrep (не критично)"
  pkg_install git ripgrep || warn "git/ripgrep не встали — не критично"
fi

MISSING=""
for p in curl tar glibc glibc-runner bash-glibc; do
  has_pkg "$p" || MISSING="$MISSING $p"
done
if [ -z "$MISSING" ]; then
  ok "Все ключевые пакеты на месте"
  rep "Пакеты" "OK" "glibc + runner + bash-glibc"
else
  err "Не хватает пакетов:$MISSING"
  rep "Пакеты" "FAIL" "нет:$MISSING"
fi

# =============================================================================
#  3. ПРОВЕРКА glibc-РАНТАЙМА
# =============================================================================
step "3. Проверка glibc-рантайма"
GL_OK=1
for f in "$GLD" "$GRUN" "$GLIBC_BASH"; do
  if [ -e "$f" ]; then dim "есть: $f"; else err "нет: $f"; GL_OK=0; fi
done
if [ "$GL_OK" = 1 ]; then
  if VER="$("$GLIBC_BASH" -c 'echo glibc-ok' 2>/dev/null)" && [ "$VER" = "glibc-ok" ]; then
    ok "glibc-загрузчик, grun и glibc-bash работают"
    rep "glibc-рантайм" "OK" "загрузчик + grun"
  else
    err "glibc-bash не запускается"; rep "glibc-рантайм" "FAIL" "bash не стартует"; GL_OK=0
  fi
else
  rep "glibc-рантайм" "FAIL" "нет компонентов"
fi

# =============================================================================
#  4. DNS
# =============================================================================
step "4. DNS (resolv.conf)"
if [ -s "$RESOLV" ] && grep -q '^nameserver' "$RESOLV" 2>/dev/null; then
  ok "DNS задан: $(grep -m1 '^nameserver' "$RESOLV")"
  rep "DNS" "OK" "resolv.conf"
elif [ "$CHECK_ONLY" = 1 ]; then
  warn "resolv.conf пустой (в check-only не правлю)"
  rep "DNS" "WARN" "пусто"
else
  mkdir -p "$(dirname "$RESOLV")"
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$RESOLV"
  ok "Прописал DNS в $RESOLV"
  rep "DNS" "OK" "создан"
fi

# =============================================================================
#  5. ВЕРСИЯ
# =============================================================================
step "5. Определение версии OpenCode"
if [ -n "$WANT_VER" ]; then
  VER="$WANT_VER"; ok "Задана вручную: v$VER"
else
  VER="$(curl -fsSL --max-time 20 "$META_URL" 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
  if [ -z "$VER" ]; then
    warn "API не ответил — спрашиваю реестр npm"
    VER="$(curl -fsSL --max-time 20 "https://registry.npmjs.org/$NPM_PKG/latest" 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1)"
  fi
  if [ -z "$VER" ]; then
    warn "Не определил версию — беру запасную $FALLBACK_VER"
    VER="$FALLBACK_VER"
  else
    ok "Последняя: v$VER"
  fi
fi
rep "Версия" "OK" "v$VER"

# =============================================================================
#  6. СКАЧИВАНИЕ
# =============================================================================
step "6. Скачивание бинаря (~92 МБ)"
NEED_DL=0
if [ "$CHECK_ONLY" = 1 ]; then
  if [ -f "$BIN" ]; then ok "Бинарь уже есть: $BIN ($(du -h "$BIN" | cut -f1))"; rep "Бинарь" "OK" "уже стоит"
  elif [ -f "$HOME_DIR/.opencode/bin/opencode-raw" ]; then
    warn "Нашей установки нет, но найден сторонний бинарь (~/.opencode/bin/opencode-raw)"
    rep "Бинарь" "WARN" "сторонний ~/.opencode"
  else warn "Бинаря нет (check-only)"; rep "Бинарь" "WARN" "не установлен"; fi
else
  if [ ! -f "$BIN" ]; then
    NEED_DL=1; dim "Бинаря нет — ставлю v$VER"
  elif [ "$UPDATE" = 1 ]; then
    NEED_DL=1; dim "Принудительная переустановка (--update)"
  elif [ -n "$WANT_VER" ]; then
    NEED_DL=1; dim "Запрошена конкретная версия v$VER"
  elif ! "$GLIBC_DIR/bin/grun" "$BIN" --version >/dev/null 2>&1; then
    NEED_DL=1; warn "Бинарь на месте, но не запускается — перекачиваю"
  else
    ok "Бинарь уже стоит и работает — скачивание пропущено"
    rep "Скачивание" "OK" "уже стоит"
  fi
fi

if [ "$NEED_DL" = 1 ]; then
  TMPWORK="$(mktemp -d "$TMPDIR_OK/oc.XXXXXX")"
  trap 'rm -rf "$TMPWORK" 2>/dev/null || true' EXIT INT TERM
  TGZ="$TMPWORK/o.tgz"
  GOT=0
  for M in "${MIRRORS[@]}"; do
    U="$M/$NPM_PKG/-/cli-linux-arm64-$VER.tgz"
    dim "Зеркало: $M"
    if fetch "$U" "$TGZ" "$MIN_TGZ_BYTES"; then GOT=1; break; fi
    warn "зеркало не отдало файл: $M"
  done

  if [ "$GOT" = 0 ]; then
    err "Не скачался бинарь ни с одного зеркала"
    rep "Скачивание" "FAIL" "все зеркала молчат"
  else
    ok "Скачано: $(du -h "$TGZ" | cut -f1)"
    if tar -xzf "$TGZ" -C "$TMPWORK" >>"$LOGQ" 2>&1 && [ -f "$TMPWORK/package/bin/opencode" ]; then
      SRC="$TMPWORK/package/bin/opencode"
      MAGIC="$(head -c 4 "$SRC" | od -An -tx1 | tr -d ' \n')"
      if [ "$MAGIC" = "7f454c46" ]; then
        mkdir -p "$APPDIR"
        install -m755 "$SRC" "$BIN"
        ok "Установлен бинарь: $BIN ($(du -h "$BIN" | cut -f1))"
        rep "Скачивание" "OK" "v$VER → $BIN"
      else
        err "Это не ELF-бинарь (magic=$MAGIC)"; rep "Скачивание" "FAIL" "битый архив"
      fi
    else
      err "Архив не распаковался"; rep "Скачивание" "FAIL" "tar"
    fi
  fi
  rm -rf "$TMPWORK" 2>/dev/null || true
fi

# самодостаточный апдейтер рядом (чтобы `opencode update` работал без внешних файлов)
if [ "$CHECK_ONLY" = 0 ] && [ -d "$APPDIR" ]; then
  cat > "$APPDIR/update.sh" <<'UPD'
#!/data/data/com.termux/files/usr/bin/bash
# update.sh — перекачать бинарь OpenCode (нативно, через grun). Без ввода.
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
  if curl -fL --retry 3 --retry-all-errors --connect-timeout 15 -C - --max-time 900 \
       "$m/@opencode/cli-linux-arm64/-/cli-linux-arm64-$VER.tgz" -o "$d/o.tgz"; then
    sz="$(stat -c %s "$d/o.tgz" 2>/dev/null || echo 0)"
    [ "${sz:-0}" -gt 80000000 ] && { got=1; break; }
  fi
done
[ "$got" = 1 ] || { rm -rf "$d"; echo "opencode: скачать не удалось"; exit 1; }
tar -xzf "$d/o.tgz" -C "$d" || { rm -rf "$d"; echo "opencode: архив битый"; exit 1; }
install -m755 "$d/package/bin/opencode" "$BIN" || { rm -rf "$d"; echo "opencode: не установилось"; exit 1; }
rm -rf "$d"
echo "opencode: готово — $("$PREFIX/glibc/bin/grun" "$BIN" --version 2>&1)"
UPD
  chmod 755 "$APPDIR/update.sh"
  ok "Апдейтер: $APPDIR/update.sh"
fi

# =============================================================================
#  7. ВРАППЕРЫ
# =============================================================================
step "7. Врапперы opencode / opencode-web"
if [ "$CHECK_ONLY" = 1 ]; then
  [ -f "$WRAPPER" ] && { ok "opencode: есть"; rep "Враппер" "OK" "есть"; } || { warn "opencode: нет"; rep "Враппер" "WARN" "нет"; }
else
  if [ -f "$WRAPPER" ] && ! grep -q "opencode-termux-native" "$WRAPPER" 2>/dev/null; then
    cp -f "$WRAPPER" "$WRAPPER.bak.$(date +%Y%m%d%H%M%S)" && warn "Прежний opencode сохранён в бэкап"
  fi
  cat > "$WRAPPER" <<'WRAP'
#!/data/data/com.termux/files/usr/glibc/bin/bash
# opencode-termux-native wrapper (чистит glibc-окружение для детей)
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

  cat > "$WEBWRAP" <<'WEB'
#!/data/data/com.termux/files/usr/glibc/bin/bash
# opencode-web — локальный веб-UI с паролем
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
  ok "opencode      → $WRAPPER"
  ok "opencode-web  → $WEBWRAP"
  rep "Враппер" "OK" "opencode + opencode-web"
fi

# =============================================================================
#  8. КОНФИГ (авто-апдейтер выключить)
# =============================================================================
step "8. Конфиг OpenCode"
CFG_JSONC="$CONFIG_DIR/opencode.jsonc"; CFG_JSON="$CONFIG_DIR/opencode.json"
if [ -f "$CFG_JSONC" ] || [ -f "$CFG_JSON" ]; then
  ok "Конфиг уже есть — не трогаю"
  rep "Конфиг" "OK" "уже есть"
elif [ "$CHECK_ONLY" = 1 ]; then
  warn "Конфига нет (check-only)"; rep "Конфиг" "WARN" "нет"
else
  mkdir -p "$CONFIG_DIR"
  printf '{\n  "$schema": "https://opencode.ai/config.json",\n  "autoupdate": false\n}\n' > "$CFG_JSONC"
  ok "Авто-апдейтер выключен"
  rep "Конфиг" "OK" "autoupdate=false"
fi

# =============================================================================
#  9. ПРОВЕРКИ РАБОТОСПОСОБНОСТИ
# =============================================================================
step "9. Проверки работоспособности"

if [ "$CHECK_ONLY" = 1 ]; then
  warn "Пропущено (check-only)"
  rep "Запуск" "SKIP" "check-only"
else
  # 9.1 бинарь исполняется
  RUN_OK=0; OUT=""
  if [ -x "$BIN" ]; then
    OUT="$(run_oc --version 2>&1)" && RUN_OK=1
    if [ "$RUN_OK" = 0 ]; then
      warn "Прямой запуск не удался: $OUT"
      dim "Диагностика: пробую через загрузчик напрямую…"
      if OUT2="$(LD_LIBRARY_PATH="$GLIBC_DIR/lib" "$GLD" "$BIN" --version 2>&1)"; then
        warn "Через загрузчик РАБОТАЕТ ($OUT2) — значит проблема в grun, пересоздаю враппер"
        cp -f "$WRAPPER" "$WRAPPER.broken.$(date +%s)" 2>/dev/null || true
        cat > "$WRAPPER" <<'WRAP2'
#!/data/data/com.termux/files/usr/glibc/bin/bash
unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null || true
PREFIX="/data/data/com.termux/files/usr"
HOME="${HOME:-/data/data/com.termux/files/home}"
exec "$PREFIX/glibc/lib/ld-linux-aarch64.so.1" --library-path "$PREFIX/glibc/lib" \
  "$HOME/agents/opencode/opencode" "$@"
WRAP2
        chmod 755 "$WRAPPER"
        OUT="$("$WRAPPER" --version 2>&1)" && RUN_OK=1
      fi
    fi
  else
    OUT="бинарника нет: $BIN"
  fi

  if [ "$RUN_OK" = 1 ]; then
    ok "opencode запускается: $OUT"
    rep "Запуск" "OK" "$OUT"
  else
    err "opencode НЕ запускается: $OUT"
    rep "Запуск" "FAIL" "$OUT"
  fi

  # 9.2 версия совпадает
  if [ "$RUN_OK" = 1 ]; then
    if printf '%s' "$OUT" | grep -q "$VER"; then
      ok "Версия совпадает: v$VER"
      rep "Версия бинаря" "OK" "v$VER"
    else
      warn "Ожидал v$VER, а бинарь говорит: $OUT"
      rep "Версия бинаря" "WARN" "$OUT"
    fi
  fi

  # 9.3 smoke-test веб-сервера
  if [ "$DO_TESTS" = 1 ] && [ "$RUN_OK" = 1 ]; then
    PORT=$((4100 + RANDOM % 400))
    OPENCODE_SERVER_PASSWORD="smoke$RANDOM" run_oc serve --hostname 127.0.0.1 --port "$PORT" \
      >"$TMPDIR_OK/oc-serve.log" 2>&1 &
    SPID=$!
    CODE=000; i=0
    while [ "$i" -lt 12 ]; do
      sleep 1
      CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$PORT/" 2>/dev/null || echo 000)"
      [ "$CODE" != "000" ] && break
      i=$((i+1))
    done
    kill "$SPID" 2>/dev/null || true; wait "$SPID" 2>/dev/null || true
    if [ "$CODE" != "000" ]; then
      ok "Веб-сервер отвечает (HTTP $CODE) на порту $PORT"
      rep "Веб-сервер" "OK" "HTTP $CODE"
    else
      warn "Веб-сервер не ответил за ~12с (иногда это норма при первом старте)"
      dim "Лог: $(head -c 300 "$TMPDIR_OK/oc-serve.log" 2>/dev/null | tr '\n' ' ')"
      rep "Веб-сервер" "WARN" "нет ответа"
    fi
  else
    rep "Веб-сервер" "SKIP" "тесты отключены"
  fi
fi

# =============================================================================
#  10. ОТЧЁТ
# =============================================================================
printf '\n'
hr
printf '  %sОТЧЁТ УСТАНОВКИ%s\n' "$C_B" "$C_0"
hr
i=0; FAILS=0; WARNS=0
while [ "$i" -lt "${#R_NAME[@]}" ]; do
  S="${R_STATE[$i]}"; N="${R_NAME[$i]}"; T="${R_NOTE[$i]}"
  case "$S" in
    OK)   M="${C_G}✔${C_0}" ;;
    WARN) M="${C_Y}!${C_0}"; WARNS=$((WARNS+1)) ;;
    FAIL) M="${C_RD}✘${C_0}"; FAILS=$((FAILS+1)) ;;
    *)    M="${C_D}·${C_0}" ;;
  esac
  PAD=$((16 - ${#N})); [ "$PAD" -lt 1 ] && PAD=1
  printf '  %s  %s%*s%s%s\n' "$M" "$N" "$PAD" "" "$C_D" "$T$C_0"
  i=$((i+1))
done
hr
printf '  Итог: %sошибок: %d%s, предупреждений: %d\n' "$C_RD" "$FAILS" "$C_0" "$WARNS"
[ -n "$LOGFILE" ] && printf '  Лог: %s\n' "$LOGFILE"
hr

if [ "$CHECK_ONLY" = 1 ]; then
  printf '\n  %sРежим проверки: ничего НЕ изменено.%s\n' "$C_B" "$C_0"
  printf '  Поставить по-настоящему:  %sbash %s%s\n\n' "$C_D" "$(basename "$0")" "$C_0"
  exit 0
fi

if [ "$FAILS" = 0 ]; then
  cat <<EOF

  ${C_G}ГОТОВО. OpenCode стоит нативно (без root/proot).${C_0}

    ${C_D}opencode${C_0}             TUI
    ${C_D}opencode run "..."${C_0}   одна задача
    ${C_D}opencode-web${C_0}         веб-UI: http://127.0.0.1:4096 (+ пароль)
    ${C_D}opencode providers${C_0}   API-ключи (есть бесплатные модели)
    ${C_D}opencode update${C_0}      обновить (НЕ 'opencode upgrade')

  ${C_Y}Xiaomi/Realme/OPPO:${C_0} Настройки → Приложения → Termux → Батарея →
  «Без ограничений» + разрешить автозапуск. В сессии: termux-wake-lock.
EOF
  exit 0
else
  cat <<EOF

  ${C_RD}Есть ошибки — смотри отчёт выше.${C_0}

    Полный лог:            ${C_D}${LOGFILE:-<нет>}${C_0}
    Что проверить руками:  ${C_D}cat "$LOGFILE" | tail -40${C_0}
    Перезапуск:            ${C_D}bash "$0"${C_0}
    Только диагностика:    ${C_D}bash "$0" --check-only${C_0}

  ${C_Y}Частые причины:${C_0}
    • «Cannot find libc.so» → сначала: ${C_D}unset LD_LIBRARY_PATH${C_0}
    • Нет сети / блокировка → включи VPN и повтори
    • Мало места → освободи ~400 МБ в $HOME_DIR
    • Пакеты не ставятся → ${C_D}pkg update; dpkg --configure -a${C_0}
EOF
  exit 1
fi
