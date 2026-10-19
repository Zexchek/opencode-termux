#!/usr/bin/env bash
# Собирает гостевую Alpine Linux для Micro-VM:
#   assets/vmlinuz-virt
#   assets/initramfs.cpio.gz
#   assets/data.img.gz
#   assets/version.txt
#
# Требуется Linux aarch64 и root (chroot). В GitHub Actions запускается через
# sudo на раннере ubuntu-24.04-arm. На x86_64 скрипт не собирает rootfs:
# это защищает от случайной сборки не тем apk.
set -euo pipefail

ALPINE_VERSION="${ALPINE_VERSION:-3.24.2}"
ALPINE_BRANCH="${ALPINE_BRANCH:-v3.24}"
OPENCODE_VERSION="${OPENCODE_VERSION:-2.0.32}"
GUEST_REVISION="${GUEST_REVISION:-1}"
DISK_SIZE="${DISK_SIZE:-256M}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${ROOT_DIR}/build/guest"
CACHE="${ROOT_DIR}/build/cache"
ASSETS="${ROOT_DIR}/apk/app/src/main/assets"
ROOTFS="${WORK}/rootfs"
BUILD_ID="${GITHUB_SHA:-dev}"
OUT_VERSION="${OPENCODE_VERSION}-alpine${ALPINE_VERSION}-guest${GUEST_REVISION}-${BUILD_ID:0:12}"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

download() {
  local url="$1" out="$2"
  if [[ -s "$out" ]]; then
    log "уже скачано: $(basename "$out")"
    return
  fi
  log "скачиваю $(basename "$out")"
  curl -fL --retry 5 --retry-delay 2 --connect-timeout 30 -o "${out}.part" "$url"
  mv "${out}.part" "$out"
}

cleanup_mounts() {
  for m in dev proc sys; do
    if mountpoint -q "${ROOTFS}/${m}" 2>/dev/null; then
      umount -R "${ROOTFS}/${m}" 2>/dev/null || true
    fi
  done
}
trap cleanup_mounts EXIT

[[ "$(uname -m)" == "aarch64" ]] || die "нужен aarch64-хост: apk-пакеты Alpine исполняют aarch64-скрипты"
[[ "$(id -u)" -eq 0 ]] || die "нужен root для chroot. Запусти: sudo -E bash scripts/build-guest-os.sh"

mkdir -p "$WORK" "$CACHE" "$ASSETS"
rm -rf "$ROOTFS"
mkdir -p "$ROOTFS"

ALPINE_BASE="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}"
MINIROOT="${CACHE}/alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz"
APK_TOOLS="${CACHE}/apk-tools-static-${ALPINE_VERSION}.apk"
LINUX_APK="${CACHE}/linux-virt.apk"
OPENCODE_TAR="${CACHE}/opencode-linux-arm64-musl-${OPENCODE_VERSION}.tar.gz"

log "Alpine ${ALPINE_VERSION}, OpenCode ${OPENCODE_VERSION}"
download "${ALPINE_BASE}/releases/aarch64/alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz" "$MINIROOT"

# apk-tools-static нужен, потому что в minirootfs нет /sbin/apk.
if [[ ! -s "$APK_TOOLS" ]]; then
  APK_INDEX="${CACHE}/APKINDEX-main-aarch64.tar.gz"
  download "${ALPINE_BASE}/main/aarch64/APKINDEX.tar.gz" "$APK_INDEX"
  APK_VER="$(tar -xzOf "$APK_INDEX" APKINDEX | tr -d '\r' | grep -A1 '^P:apk-tools-static$' | sed -n 's/^V://p' | head -1)"
  [[ -n "$APK_VER" ]] || die "не нашёл apk-tools-static в APKINDEX"
  download "${ALPINE_BASE}/main/aarch64/apk-tools-static-${APK_VER}.apk" "$APK_TOOLS"
fi

# linux-virt: готовое ядро Alpine с virtio, 9p, ext4 и serial console.
if [[ ! -s "$LINUX_APK" ]]; then
  KERNEL_INDEX="${CACHE}/APKINDEX-main-aarch64.tar.gz"
  if [[ ! -s "$KERNEL_INDEX" ]]; then
    download "${ALPINE_BASE}/main/aarch64/APKINDEX.tar.gz" "$KERNEL_INDEX"
  fi
  KERNEL_VER="$(tar -xzOf "$KERNEL_INDEX" APKINDEX | tr -d '\r' | grep -A1 '^P:linux-virt$' | sed -n 's/^V://p' | head -1)"
  [[ -n "$KERNEL_VER" ]] || die "не нашёл linux-virt в APKINDEX"
  download "${ALPINE_BASE}/main/aarch64/linux-virt-${KERNEL_VER}.apk" "$LINUX_APK"
fi

download "https://opencode.ai/files/bin/${OPENCODE_VERSION}/opencode-linux-arm64-musl.tar.gz" "$OPENCODE_TAR"

log "распаковываю Alpine minirootfs"
tar -xzf "$MINIROOT" -C "$ROOTFS"

mkdir -p "$WORK/apk-static"
tar -xzf "$APK_TOOLS" -C "$WORK/apk-static" sbin/apk.static
install -m 0755 "$WORK/apk-static/sbin/apk.static" "$ROOTFS/sbin/apk"

cat > "$ROOTFS/etc/apk/repositories" <<EOF
${ALPINE_BASE}/main
${ALPINE_BASE}/community
EOF

# resolv.conf нужен apk в chroot. В гостевой ОС его потом перезапишет udhcpc.
cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf"

log "монтирую /dev, /proc, /sys и ставлю пакеты"
mkdir -p "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys"
mount --bind /dev "$ROOTFS/dev"
mount -t proc proc "$ROOTFS/proc"
mount -t sysfs sysfs "$ROOTFS/sys"

# busybox уже есть в minirootfs. libstdc++/libgcc нужны musl-бинарнику opencode.
chroot "$ROOTFS" /bin/sh -c '
  set -e
  export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
  apk update
  apk add --no-cache bash busybox ca-certificates curl git libgcc libstdc++ ripgrep socat
'

cleanup_mounts

log "устанавливаю opencode"
mkdir -p "$WORK/opencode"
tar -xzf "$OPENCODE_TAR" -C "$WORK/opencode"
install -m 0755 "$WORK/opencode/opencode" "$ROOTFS/usr/local/bin/opencode"

log "распаковываю ядро и модули"
rm -rf "$WORK/linux-virt"
mkdir -p "$WORK/linux-virt"
tar -xzf "$LINUX_APK" -C "$WORK/linux-virt"
install -m 0644 "$WORK/linux-virt/boot/vmlinuz-virt" "$ASSETS/vmlinuz-virt"
mkdir -p "$ROOTFS/lib/modules"
cp -a "$WORK/linux-virt/lib/modules/." "$ROOTFS/lib/modules/"

log "пишу /init"
cat > "$ROOTFS/init" <<'INIT'
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root
export TERM=xterm
export OPENCODE_SERVER_USERNAME=opencode

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /tmp /root
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true

# Пароль приходит из Android через командную строку ядра. Он нужен только
# для Basic-авторизации API на 127.0.0.1; наружу порт не проброшен.
PASS="$(sed -n 's/.*vmpass=\([^ ]*\).*/\1/p' /proc/cmdline)"
[ -n "$PASS" ] || PASS=opencode
export OPENCODE_SERVER_PASSWORD="$PASS"

echo "=== GUEST: монтирую виртуальные ФС ==="
modprobe netfs 2>/dev/null || true
modprobe 9pnet 2>/dev/null || true
modprobe 9p 2>/dev/null || true
modprobe 9pnet_virtio 2>/dev/null || true
modprobe failover 2>/dev/null || true
modprobe net_failover 2>/dev/null || true
modprobe virtio_net 2>/dev/null || true
modprobe virtio_blk 2>/dev/null || true
modprobe ext4 2>/dev/null || true

echo "=== GUEST: поднимаю сеть ==="
ip link set lo up
ip link set eth0 up 2>/dev/null || true
udhcpc -i eth0 -s /usr/share/udhcpc/default.script -q -n -t 5 || {
  ip addr add 10.0.2.15/24 dev eth0 2>/dev/null || true
  ip route add default via 10.0.2.2 2>/dev/null || true
  echo "nameserver 10.0.2.3" > /etc/resolv.conf
}

# Постоянный /root: SQLite opencode не может жить на 9p (WAL/fsync).
if mount -t ext4 -o rw,noatime /dev/vda /root; then
  echo "=== GUEST: диск /root смонтирован ==="
else
  echo "=== GUEST: диск не смонтирован, работаю в RAM ==="
fi
mkdir -p /root/workspace /root/.local/share/opencode /root/.config/opencode

# Проекты пользователя лежат на стороне Android и видны через virtio-9p.
if mount -t 9p -o trans=virtio,version=9p2000.L hostshare /root/workspace; then
  echo "=== GUEST: workspace смонтирован ==="
else
  echo "=== GUEST: workspace не смонтирован ==="
fi

# OAuth-провайдеры OpenCode слушают callback на 127.0.0.1:<случайный порт>
# внутри гостя. QEMU hostfwd не умеет целиться в loopback гостя, поэтому
# Android пишет порт в 9p-файл oauth-target, а постоянный socat-листенер
# на 62000 (0.0.0.0) для каждого соединения читает файл и открывает
# TCP:127.0.0.1:<callback>. Листенер поднят заранее, гонки с быстрым
# OAuth-редиректом нет; 62000 выше стандартного ephemeral-диапазона.
mkdir -p /usr/local/bin /root/workspace/.opencode-pocket
cat > /usr/local/bin/opencode-oauth-forward <<'OAUTH'
#!/bin/sh
target=/root/workspace/.opencode-pocket/oauth-target
port=$(cat "$target" 2>/dev/null | tr -cd '0-9' | head -c 5)
[ -n "$port" ] || exit 1
[ "$port" -ge 1024 ] && [ "$port" -le 65535 ] || exit 1
exec /usr/bin/socat - TCP:127.0.0.1:$port
OAUTH
chmod 0755 /usr/local/bin/opencode-oauth-forward
(
  while :; do
    /usr/bin/socat TCP4-LISTEN:62000,fork,reuseaddr,bind=0.0.0.0 \
      EXEC:/usr/local/bin/opencode-oauth-forward >/dev/null 2>&1
    sleep 1
  done
) &
echo "=== GUEST: OAuth bridge on 62000 -> oauth-target ==="

# SQLite/OpenCode держит свежие страницы в page cache. Периодический sync
# нужен, чтобы после аварийного завершения QEMU (Android может убить процесс)
# WAL и сессии остались на ext4-диске.
( while :; do sleep 2; sync; done ) &
sync

git config --global user.email "opencode@localhost" 2>/dev/null || true
git config --global user.name "OpenCode" 2>/dev/null || true

echo "=== GUEST VM READY: STARTING OPENCODE SERVER ==="
cd /root/workspace
while :; do
  opencode serve --hostname 0.0.0.0 --port 4096
  echo "=== opencode завершился, перезапуск через 3 секунды ==="
  sleep 3
done
INIT
chmod 0755 "$ROOTFS/init"

log "чищу кэш и документацию"
rm -rf "$ROOTFS/var/cache/apk"/* "$ROOTFS/usr/share/man"/* "$ROOTFS/usr/share/doc"/* "$ROOTFS/usr/share/info"/* "$ROOTFS/tmp"/*
mkdir -p "$ROOTFS/var/cache/apk" "$ROOTFS/tmp"

log "создаю постоянный ext4-диск"
DISK_ROOT="$WORK/diskroot"
rm -rf "$DISK_ROOT"
mkdir -p "$DISK_ROOT/.local/share/opencode" "$DISK_ROOT/.config/opencode" "$DISK_ROOT/workspace"
cat > "$DISK_ROOT/.gitconfig" <<'GIT'
[user]
	email = opencode@localhost
	name = OpenCode
GIT
rm -f "$WORK/data.img"
mke2fs -q -t ext4 -F -L opencode -d "$DISK_ROOT" "$WORK/data.img" "$DISK_SIZE"
gzip -1 -c "$WORK/data.img" > "$ASSETS/data.img.gz"

log "пакую initramfs (gzip -1: быстрее распаковка в TCG)"
rm -f "$ASSETS/initramfs.cpio.gz"
( cd "$ROOTFS" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -1 > "$ASSETS/initramfs.cpio.gz" )

printf '%s\n' "$OUT_VERSION" > "$ASSETS/version.txt"

log "готово:"
ls -lh "$ASSETS/vmlinuz-virt" "$ASSETS/initramfs.cpio.gz" "$ASSETS/data.img.gz" "$ASSETS/version.txt"
du -sh "$ROOTFS" "$WORK/data.img"
