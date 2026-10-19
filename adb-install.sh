#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  adb-install.sh — поставить APK OpenCode Pocket на этот же телефон,
#  без компьютера: через «Беспроводную отладку» (wireless debugging).
#
#  Зачем: не надо искать файл в загрузках, разрешать установку из неизвестных
#  источников и тыкать по диалогам. adb ставит APK сам.
#
#  Побочный бонус: пока ADB подключён, у агента появляются «руки» —
#  adb shell screencap (видит экран), input tap (нажимает), pm install (ставит).
#
#  Использование:
#     bash adb-install.sh              # всё сам, спросит только код сопряжения
#     bash adb-install.sh --apk FILE   # поставить локальный APK
#     bash adb-install.sh --connect-only   # только подключиться, ничего не ставить
#     bash adb-install.sh --unpair     # отключиться
#
#  Что нужно один раз сделать руками:
#     Настройки → Для разработчиков → Беспроводная отладка → включить
#     Затем «Сопряжение устройства с помощью кода сопряжения» → там порт и код.
# =============================================================================
set -u

C_0='\033[0m'; C_G='\033[1;32m'; C_Y='\033[1;33m'; C_R='\033[1;31m'; C_C='\033[1;36m'; C_D='\033[2m'
say(){ printf "${C_C}▸${C_0} %s\n" "$*"; }
ok(){  printf "${C_G}✔${C_0} %s\n" "$*"; }
warn(){ printf "${C_Y}!${C_0} %s\n" "$*"; }
die(){ printf "${C_R}✘${C_0} %s\n" "$*"; exit 1; }

REPO="${POCKET_REPO:-Zexchek/opencode-termux}"
APK_URL="https://github.com/$REPO/releases/latest/download/opencode-pocket.apk"
PORT_PIN=5555            # после первого подключения пиним этот порт
STATE_DIR="${HOME:-/data/data/com.termux/files/home}/.opencode-pocket"
mkdir -p "$STATE_DIR" 2>/dev/null || true

APK_FILE=""; CONNECT_ONLY=0; DO_UNPAIR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --apk) APK_FILE="${2:-}"; shift 2 ;;
    --connect-only) CONNECT_ONLY=1; shift ;;
    --unpair) DO_UNPAIR=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) shift ;;
  esac
done

# ------------------------------ 0. префлайт ---------------------------------
[ -n "${PREFIX:-}" ] && [ -d "${PREFIX:-/nonexistent}" ] || die "это не Termux"
case "$(uname -m)" in aarch64|arm64) ;; *) die "нужен arm64" ;; esac

# ------------------------------ 1. adb --------------------------------------
if ! command -v adb >/dev/null 2>&1; then
  say "Ставлю adb (android-tools)…"
  pkg install -y android-tools >/dev/null 2>&1 || die "android-tools не установился"
fi
adb start-server >/dev/null 2>&1 || true

if [ "$DO_UNPAIR" = 1 ]; then
  adb disconnect >/dev/null 2>&1 || true
  ok "Отключено от устройства"
  exit 0
fi

# ------------------------------ 2. уже подключены? --------------------------
connected(){
  adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {found=1} END{exit !found}'
}

try_pinned(){
  # быстрый путь: порт 5555 уже пинен с прошлого раза
  adb connect "127.0.0.1:$PORT_PIN" >/dev/null 2>&1 || true
  sleep 1
  connected
}

if connected; then
  ok "Устройство уже подключено"
elif try_pinned; then
  ok "Подключился по закреплённому порту $PORT_PIN"
else
  # ---------------------------- 3. сопряжение -------------------------------
  printf "\n${C_C}Нужен код сопряжения. Как его взять:${C_0}\n"
  printf "  1) Настройки → Для разработчиков → ${C_Y}Беспроводная отладка${C_0} → включить\n"
  printf "  2) Нажать ${C_Y}«Сопряжение устройства с помощью кода сопряжения»${C_0}\n"
  printf "  3) В открывшемся окне будут ${C_Y}IP:порт${C_0} и ${C_Y}6-значный код${C_0}\n\n"
  printf "Порт сопряжения (например 127.0.0.1:37105): "; read -r PAIR_HOST
  printf "Код сопряжения (6 цифр): "; read -r PAIR_CODE
  [ -n "$PAIR_HOST" ] || die "порт не указан"
  [ -n "$PAIR_CODE" ] || die "код не указан"
  # если ввели только порт — считаем, что это localhost
  case "$PAIR_HOST" in *:*) ;; *) PAIR_HOST="127.0.0.1:$PAIR_HOST" ;; esac

  say "Сопрягаюсь с $PAIR_HOST…"
  if ! adb pair "$PAIR_HOST" "$PAIR_CODE" 2>&1 | tail -2; then
    die "сопряжение не удалось (код живёт недолго — открой окно заново и повтори)"
  fi
  ok "Сопряжение прошло"

  # -------------------------- 4. порт подключения ---------------------------
  printf "\nТеперь нужен ${C_Y}порт для подключения${C_0} — он на главном экране\n"
  printf "«Беспроводная отладка», строка ${C_Y}«IP-адрес и порт»${C_0}\n"
  printf "Порт подключения: "; read -r CONN_HOST
  case "$CONN_HOST" in *:*) ;; *) CONN_HOST="127.0.0.1:$CONN_HOST" ;; esac

  say "Подключаюсь к $CONN_HOST…"
  adb connect "$CONN_HOST" >/dev/null 2>&1 || true
  sleep 2
  connected || die "подключиться не удалось. Проверь, что беспроводная отладка включена и Wi-Fi не переключался"
  ok "Подключено"

  # закрепляем постоянный порт, чтобы в следующий раз не читать код
  if adb tcpip "$PORT_PIN" >/dev/null 2>&1; then
    sleep 1
    adb connect "127.0.0.1:$PORT_PIN" >/dev/null 2>&1 || true
    sleep 1
    connected && ok "Порт $PORT_PIN закреплён — в следующий раз код не потребуется" \
               || warn "закрепить порт не вышло, но сейчас всё работает"
  fi
fi

DEV="$(adb devices | awk 'NR>1 && $2=="device"{print $1; exit}')"
ok "Устройство: $DEV"
echo "$DEV" > "$STATE_DIR/adb-device" 2>/dev/null || true

# ------------------------------ 5. проверка «рук» ---------------------------
MODEL="$(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
ANDROID="$(adb shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')"
ok "Это $MODEL, Android $ANDROID"
printf "  ${C_D}агент теперь может: screencap (снимок экрана), input tap (нажатия), pm install${C_0}\n"

[ "$CONNECT_ONLY" = 1 ] && { ok "Готово (режим --connect-only)"; exit 0; }

# ------------------------------ 6. APK --------------------------------------
if [ -z "$APK_FILE" ]; then
  say "Качаю последний APK…"
  APK_FILE="$STATE_DIR/opencode-pocket.apk"
  if ! curl -fL --retry 3 --connect-timeout 15 --max-time 600 "$APK_URL" -o "$APK_FILE"; then
    warn "APK не скачался: релиз ещё не опубликован или нет сети"
    warn "Адрес, откуда он должен браться: $APK_URL"
    exit 2
  fi
  SZ="$(stat -c %s "$APK_FILE" 2>/dev/null || echo 0)"
  [ "$SZ" -gt 100000 ] || die "скачался не APK ($SZ байт)"
fi
[ -f "$APK_FILE" ] || die "APK не найден: $APK_FILE"
ok "APK: $APK_FILE ($(du -h "$APK_FILE" | cut -f1))"

# ------------------------------ 7. установка --------------------------------
say "Ставлю на телефон…"
if adb install -r "$APK_FILE" 2>&1 | tail -3; then
  ok "Установлено"
else
  warn "adb install не прошёл — пробую с -d (разрешить понижение версии)"
  adb install -r -d "$APK_FILE" 2>&1 | tail -2 || die "установить не удалось"
fi

PKG="$(adb shell pm list packages 2>/dev/null | grep -i opencode | head -1 | cut -d: -f2 | tr -d '\r')"
[ -n "$PKG" ] && ok "Пакет на месте: $PKG"

if [ -n "$PKG" ]; then
  say "Запускаю…"
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 \
    && ok "Приложение открыто на телефоне" || warn "запусти вручную из меню"
fi

printf "\n${C_G}Готово.${C_0}\n"
printf "  ${C_D}Переподключиться позже:${C_0} bash %s --connect-only\n" "$(basename "$0")"
printf "  ${C_D}Отключиться:${C_0} bash %s --unpair\n" "$(basename "$0")"
printf "  ${C_Y}Совет:${C_0} беспроводную отладку можно выключить в настройках —\n"
printf "  повторное подключение потребует включить её снова.\n"
