#!/data/data/com.termux/files/usr/bin/bash
# opencode-pocket — мобильный клиент OpenCode, живущий в Termux.
#
#   bash pocket.sh          запустить и открыть в браузере
#   bash pocket.sh start    только запустить
#   bash pocket.sh stop     остановить (только свой процесс, по pid-файлу)
#   bash pocket.sh status   что сейчас
#   bash pocket.sh open     открыть в браузере
#   bash pocket.sh build    пересобрать клиент
#   bash pocket.sh logs     хвост лога
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POCKET="$HERE/pocket"
PORT="${POCKET_PORT:-4173}"
URL="http://127.0.0.1:$PORT"
RUN_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/opencode-pocket"
PIDFILE="$RUN_DIR/server.pid"
LOGFILE="$RUN_DIR/server.log"

mkdir -p "$RUN_DIR"

alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }

# Возвращает pid только если это действительно наш pocket-server.
running_pid() {
  [ -f "$PIDFILE" ] || return 1
  local pid cmd
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  alive "$pid" || return 1
  cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
  case "$cmd" in
    *pocket-server.mjs*) printf '%s' "$pid" ;;
    *) return 1 ;;
  esac
}

build() {
  [ -f "$POCKET/dist/index.html" ] && return 0
  echo "  собираю клиент…"
  (cd "$POCKET" && node node_modules/vite/bin/vite.js build) || return 1
}

start() {
  command -v node >/dev/null 2>&1 || {
    echo "  нет node. поставь: pkg install nodejs"
    exit 1
  }

  local pid
  if pid="$(running_pid)"; then
    echo "  уже работает (pid $pid): $URL"
    return 0
  fi

  if [ ! -d "$POCKET/node_modules" ]; then
    echo "  ставлю зависимости клиента…"
    (cd "$POCKET" && npm install --no-audit --no-fund) || exit 1
  fi
  build || {
    echo "  сборка не удалась"
    exit 1
  }

  (
    cd "$POCKET" || exit 1
    nohup node pocket-server.mjs >>"$LOGFILE" 2>&1 &
    echo $! >"$PIDFILE"
  )

  for _ in $(seq 1 40); do
    sleep 0.25
    curl -sf --max-time 2 "$URL/healthz" >/dev/null 2>&1 && break
  done
  if curl -sf --max-time 3 "$URL/healthz" >/dev/null 2>&1; then
    echo "  готово: $URL"
    tail -4 "$LOGFILE" | sed 's/^/  /'
  else
    echo "  не поднялось. лог: $LOGFILE"
    tail -20 "$LOGFILE" | sed 's/^/  /'
    exit 1
  fi
}

stop() {
  local pid
  if pid="$(running_pid)"; then
    kill "$pid" 2>/dev/null
    for _ in $(seq 1 20); do
      alive "$pid" || break
      sleep 0.2
    done
    alive "$pid" && kill -9 "$pid" 2>/dev/null
    rm -f "$PIDFILE"
    echo "  остановлен (pid $pid)"
  else
    echo "  не запущен"
  fi
}

status() {
  local pid
  if pid="$(running_pid)"; then
    echo "  работает (pid $pid) → $URL"
    curl -s --max-time 3 "$URL/healthz" | sed 's/^/  /'
    echo
  else
    echo "  не запущен"
  fi
}

open_browser() {
  if command -v termux-open-url >/dev/null 2>&1; then
    termux-open-url "$URL"
  else
    am start -a android.intent.action.VIEW -d "$URL" >/dev/null 2>&1 || echo "  открой вручную: $URL"
  fi
}

case "${1:-start}" in
  start)
    start
    [ "${2:-}" = "--open" ] && open_browser
    ;;
  stop) stop ;;
  restart)
    stop
    start
    ;;
  status) status ;;
  open)
    running_pid >/dev/null || start
    open_browser
    ;;
  build)
    (cd "$POCKET" && rm -rf dist && node node_modules/vite/bin/vite.js build)
    ;;
  logs) tail -n 40 "$LOGFILE" 2>/dev/null || echo "  лога пока нет" ;;
  *)
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    ;;
esac
