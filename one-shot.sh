unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null
P=${PREFIX:-/data/data/com.termux/files/usr}; H=${HOME:-/data/data/com.termux/files/home}
G=$P/glibc; D=$H/agents/opencode; B=$D/opencode; T=${TMPDIR:-$P/tmp}
K="curl tar glibc glibc-runner bash-glibc"
g(){ printf '\033[1;32m✔\033[0m %s\n' "$*"; }
e(){ printf '\033[1;31m✘\033[0m %s\n' "$*"; exit 1; }
N=https://registry.npmjs.org/@opencode/cli-linux-arm64/-/cli-linux-arm64-
case $(uname -m) in aarch64|arm64) ;; *) e "нужен arm64" ;; esac
m=0
for p in $K; do dpkg -s $p >/dev/null 2>&1 || m=1; done
[ -x $G/bin/grun ] || m=1
if [ $m = 1 ]; then
  echo "ставлю пакеты (1-2 мин)..."
  pkg update -y >/dev/null 2>&1
  pkg install -y glibc-repo >/dev/null 2>&1; pkg update -y >/dev/null 2>&1
  pkg install -y $K >/dev/null 2>&1 || {
    dpkg --configure -a >/dev/null 2>&1; apt-get -f install -y >/dev/null 2>&1
    apt-get install -y $K >/dev/null 2>&1
  }
else
  g "пакеты уже стоят - пропускаю"
fi
[ -x $G/bin/grun ] || e "glibc-runner не встал - проверь интернет и запусти снова"
[ -s $P/etc/resolv.conf ] || printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > $P/etc/resolv.conf
V=$(curl -fsSL --max-time 20 https://opencode.ai/update/api/latest/cli/npm 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
[ -n "$V" ] || V=2.0.32
mkdir -p $D
if $G/bin/grun $B --version >/dev/null 2>&1; then
  g "opencode уже стоит"
else
  echo "качаю бинарь (~92 МБ)..."
  W=$(mktemp -d $T/oc.XXXXXX); n=0
  for U in $N https://registry.npmmirror.com/@opencode/cli-linux-arm64/-/cli-linux-arm64-; do
    curl -fL --retry 3 -C - --max-time 900 "$U$V.tgz" -o $W/o.tgz 2>/dev/null || continue
    [ "$(stat -c %s $W/o.tgz 2>/dev/null || echo 0)" -gt 80000000 ] && { n=1; break; }
    rm -f $W/o.tgz
  done
  [ $n = 1 ] && tar xzf $W/o.tgz -C $W 2>/dev/null && install -m755 $W/package/bin/opencode $B
  rm -rf $W
  [ -f $B ] || e "бинарник не скачался - проверь интернет и запусти снова"
  g "бинарь на месте ($(du -h $B | cut -f1))"
fi
cat >$D/update.sh <<'U'
#!/data/data/com.termux/files/usr/glibc/bin/bash
P=/data/data/com.termux/files/usr; B=${HOME:-/data/data/com.termux/files/home}/agents/opencode/opencode; V=${1:-}
[ -n "$V" ] || V=$(curl -fsSL --max-time 20 https://opencode.ai/update/api/latest/cli/npm 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
[ -n "$V" ] || exit 1
U=https://registry.npmjs.org/@opencode/cli-linux-arm64/-/cli-linux-arm64-$V.tgz
T=$(mktemp -d ${TMPDIR:-$P/tmp}/oc.XXXXXX)
curl -fL --retry 3 -C - --max-time 900 $U -o $T/o.tgz || curl -fL --retry 3 -C - --max-time 900 ${U/registry.npmjs.org/registry.npmmirror.com} -o $T/o.tgz
tar xzf $T/o.tgz -C $T 2>/dev/null && install -m755 $T/package/bin/opencode $B; rm -rf $T
echo "opencode $($P/glibc/bin/grun $B --version 2>&1)"
U
cat >$P/bin/opencode <<'W'
#!/data/data/com.termux/files/usr/glibc/bin/bash
unset LD_LIBRARY_PATH LD_PRELOAD 2>/dev/null
P=/data/data/com.termux/files/usr; D=${HOME:-/data/data/com.termux/files/home}/agents/opencode
case ${1:-} in update|upgrade) shift; exec /data/data/com.termux/files/usr/bin/bash $D/update.sh "$@" ;; esac
exec $P/glibc/bin/grun $D/opencode "$@"
W
printf '#!/data/data/com.termux/files/usr/glibc/bin/bash\ntermux-wake-lock 2>/dev/null\nexec /data/data/com.termux/files/usr/bin/opencode serve --hostname 127.0.0.1 --port ${1:-4096}\n' >$P/bin/opencode-web
chmod 755 $D/update.sh $P/bin/opencode $P/bin/opencode-web
[ -f $H/.config/opencode/opencode.jsonc ] || [ -f $H/.config/opencode/opencode.json ] || {
  mkdir -p $H/.config/opencode
  printf '{\n  "$schema": "https://opencode.ai/config.json",\n  "autoupdate": false\n}\n' > $H/.config/opencode/opencode.jsonc
}
if X=$($P/bin/opencode --version 2>&1); then
  printf '\n\033[1;32m✅ ГОТОВО: %s\033[0m\nopencode | opencode-web | opencode update\nRealme: Termux - Батарея - «Без ограничений»\n\n' "$X"
else
  e "не запустилось: $X (запусти ещё раз)"
fi
