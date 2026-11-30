#!/bin/bash
# Сборка ClipStack.app: swift build → .app → codesign → /Applications
#   CLIPSTACK_SIGN_IDENTITY  имя сертификата подписи (по умолчанию «ClipStack Dev», если есть, иначе ad-hoc "-")
#   CONFIG                   release (по умолчанию) | debug
#   INSTALL                  1 (по умолчанию) — установить в /Applications и перезапустить
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
DEFAULT_IDENTITY="-"
# Постоянный сертификат проекта, если он есть в связке ключей (иначе ad-hoc). Доверие ему не нужно:
# «Универсальный доступ» привязан к хешу сертификата в назначенном требовании подписи.
if security find-identity -p codesigning 2>/dev/null | grep -q '"ClipStack Dev"'; then
  DEFAULT_IDENTITY="ClipStack Dev"
fi
IDENTITY="${CLIPSTACK_SIGN_IDENTITY:-$DEFAULT_IDENTITY}"
INSTALL="${INSTALL:-1}"
APP="build/ClipStack.app"
DEST="/Applications/ClipStack.app"

swift build -c "$CONFIG" --product ClipStack
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ClipStack" "$APP/Contents/MacOS/ClipStack"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
[ -d Resources/LaunchAgents ] && mkdir -p "$APP/Contents/Library" && cp -R Resources/LaunchAgents "$APP/Contents/Library/"
for b in "$BIN"/*.bundle; do
  [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"
done

codesign --force --deep --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "Собрано: $APP (подпись: $IDENTITY)"

if [ "$INSTALL" = "1" ]; then
  if pgrep -x ClipStack >/dev/null; then
    osascript -e 'tell application id "local.clipstack.app" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x ClipStack >/dev/null || break; sleep 0.3; done
    pkill -x ClipStack 2>/dev/null || true
  fi
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  echo "Установлено: $DEST"
  [ "${LAUNCH:-1}" = "1" ] && open "$DEST"
fi
