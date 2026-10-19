# OpenCode v2 на Termux — нативный установщик

Ставит [OpenCode](https://opencode.ai) v2 на Android/Termux как **нативный aarch64-бинарь**.
Без root. Без proot. Без chroot. Без Ubuntu. Без ручной возни.

<p align="center">
  <code>curl -fsSL https://raw.githubusercontent.com/Zexchek/opencode-termux/main/one-shot.sh | bash</code>
</p>

Это всё. Установка идемпотентная: запусти ещё раз — пропустит то, что уже стоит, починит
сломанное и проверит, что OpenCode действительно запускается.

> English version: [README.md](README.md)

## Автономный APK: Micro-VM без Termux

В репозитории есть второй, полностью независимый вариант — **OpenCode Pocket VM**.
Внутри APK лежат QEMU, ядро Alpine Linux, initramfs с `opencode` и постоянный
ext4-диск. Приложение само запускает Micro-VM и открывает официальный Web UI
OpenCode на `http://127.0.0.1:4096`. Termux, root, proot и внешние runtime не нужны.

* `arm64` Android 8+ (targetSdk 28, только sideload);
* QEMU TCG, поэтому первый запуск занимает примерно 30–90 секунд;
* workspace внутри VM — `/root/workspace`; он смонтирован из `filesDir/workspace`
  приложения через virtio-9p;
* логин/сессии OpenCode хранятся на постоянном ext4-диске внутри приложения;
* OAuth-провайдеры с callback на localhost поддерживаются автоматическим
  пробросом host→guest;
* наружу ничего не открыто: порт доступен только на `127.0.0.1`.

Скачать и открыть установщик:

```bash
gh release download pocket-latest -R Zexchek/opencode-termux \
  -p opencode-pocket.apk -D /sdcard/Download --clobber
# откройте /sdcard/Download/opencode-pocket.apk в файловом менеджере
# или из adb shell / терминала:
am start -a android.intent.action.VIEW \
  -d file:///sdcard/Download/opencode-pocket.apk \
  -t application/vnd.android.package-archive
```

> Если уже стояла демо-обёртка `0.1.0`, сначала удалите её: у APK теперь
> стабильный ключ подписи CI, и старая debug-подпись не совпадёт. Сама VM
> не меняется — заменяется только обёртка.

Сборка полностью в GitHub Actions: `ubuntu-24.04-arm` собирает Alpine/initramfs,
`ubuntu-latest` упаковывает QEMU в `jniLibs` и собирает APK. Скрипты:
`scripts/build-guest-os.sh`, `scripts/fetch-qemu.sh`.


## Зачем этот репозиторий

Официальный установщик на Termux не работает:

```bash
curl -fsSL https://opencode.ai/v2/install | bash
# main: line 235: which: command not found
```

Складываются сразу три проблемы:

| № | Проблема | Почему падает |
|---|----------|---------------|
| 1 | В Termux нет `which` | `set -euo pipefail` обрывает скрипт; `which` лежит в `debianutils`, по умолчанию не стоит |
| 2 | Скрипту нужен `unzip` | тоже не стоит по умолчанию |
| 3 | Бинарь собран под **glibc** | линковщик Android (Bionic) его не запускает: `error while loading shared libraries: … cannot open shared object file` |

И четвёртая, самая неприятная: если установщик вызывается из обёртки без `set -e`, он
продолжает работу после ошибки и рапортует **успех** — при том что бинарь не скачался.
Это и есть ловушка «установилось, но не запускается».

## Как сделано здесь

1. **glibc-рантайм из репозитория Termux** — `glibc`, `glibc-runner`, `bash-glibc`.
   Бинарь запускается через `grun` (это `ld.so <бинарь>`), поэтому загрузчиком работает
   glibc, и ARM64-сборка исполняется нативно, на полной скорости.
2. **Скачивание напрямую с npm** — пакет `@opencode/cli-linux-arm64`, с запасным зеркалом
   и докачкой при обрыве.
3. **DNS работает** — пропатченный glibc читает `$PREFIX/etc/resolv.conf`; скрипт создаёт
   файл, если он пустой. Никаких `LD_PRELOAD`-костылей.
4. **Враппер очищает `LD_LIBRARY_PATH`/`LD_PRELOAD`** перед запуском — иначе дочерние
   программы (`git`, `rg`, `node`, `bash`) подхватывают glibc-библиотеки и падают с
   `libm.so has bad ELF magic`.
5. **Авто-обновление апстрима выключено** (`autoupdate: false`), потому что оно тянет
   сборку, несовместимую с glibc; вместо него есть `opencode update` — он качает нативно.

## Команды после установки

| Команда | Что делает |
|---------|-----------|
| `opencode` | TUI в терминале |
| `opencode run "..."` | одна задача, без интерактива |
| `opencode-web` | веб-интерфейс на `http://127.0.0.1:4096` (пароль печатает сам) |
| `opencode providers` | добавить API-ключи (есть бесплатные модели) |
| `opencode update` | перекачать свежий бинарь нативно |
| `opencode update 2.0.33` | закрепить конкретную версию |

## Какой скрипт выбрать

| Файл | Размер | Назначение |
|------|--------|-----------|
| `one-shot.sh` | 4 КБ | ноль вопросов, ноль переменных — вставил и ждёшь. Влезает в одно сообщение Telegram |
| `install.sh` | 10 КБ | обычный установщик с понятным выводом по шагам |
| `super-install.sh` | 28 КБ | всё выше + префлайт, отчёт по каждой проверке, `--check-only`, `--update`, `--no-storage`, лог-файл |
| `uninstall.sh` | 700 Б | сносит врапперы и бинарь, конфиг не трогает |

```bash
# дотошный вариант с полным отчётом
bash super-install.sh

# только диагностика, ничего не меняет
bash super-install.sh --check-only

# зеркало, если raw.githubusercontent.com тормозит
curl -fsSL https://cdn.jsdelivr.net/gh/Zexchek/opencode-termux@main/one-shot.sh | bash
```

## Требования

- Termux **из F-Droid или GitHub releases** (версия из Play Store устарела и ломается)
- устройство aarch64 (любой современный телефон — Snapdragon, Dimensity, Exynos)
- ~350 МБ свободно (бинарь распаковывается в ~200 МБ)
- рабочий интернет

## Батарея: чтобы Android не убивал Termux

На Xiaomi/Redmi/POCO, Realme, OPPO, vivo и Samsung Android агрессивно морозит фоновые
приложения. Без этого шага длинные сессии умирают при блокировке экрана:

**Настройки → Приложения → Termux → Батарея → Без ограничений** (и закрепи приложение
в списке недавних, если есть такая опция).

`opencode-web` сам вызывает `termux-wake-lock`.

## Если что-то не так

**`opencode: error while loading shared libraries`**
Бинаря нет на месте. Запусти установщик снова — он проверяет размер файла и перекачивает.

**`libm.so has bad ELF magic`**
У тебя выставлен `LD_LIBRARY_PATH` на glibc-библиотеки, а ты запускаешь Bionic-программу.
Запускай через враппер `opencode` (он очищает переменную), а не сырой бинарь напрямую.

**`opencode: command not found`**
`$PREFIX/bin` не в `PATH` или враппер удалён. Запусти `install.sh` заново.

**Скачивание виснет на паре процентов**
CDN npm в некоторых регионах медленный. Установщик повторяет попытки, докачивает (`-C -`)
и переключается на зеркало `registry.npmmirror.com`.

## На чём проверено

POCO X6 Pro 5G (MediaTek Dimensity 8300 Ultra, Android 16, SDK 36), Termux с GitHub,
OpenCode `v2.0.32` — установлен, `--version` совпадает, `opencode serve` отвечает HTTP 200,
веб-интерфейс открывается, повторный запуск ничего не делает.

## Альтернативы

- [`Thr45hx/opencode-termux-native`](https://github.com/Thr45hx/opencode-termux-native) — инструкция
- [`guysoft/opencode-termux`](https://github.com/guysoft/opencode-termux) — инструкция

Оба — руководства, которые надо выполнять руками. Здесь — установщик, который всё делает
и сам себя проверяет.

## Лицензия

MIT — см. [LICENSE](LICENSE).
