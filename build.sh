#!/bin/bash
# 編譯並打包成 build/Kanpe.app
#   ./build.sh           release 版
#   ./build.sh debug     debug 版
#   ./build.sh run       編譯後直接開啟
#   ./build.sh selftest  編譯後以自我測試模式啟動（擷取座標、OCR、翻譯、錨點、焦點），結果印出後結束
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Kanpe"
CONFIG="release"
RUN=0
SELFTEST=0
for arg in "$@"; do
  case "$arg" in
    debug) CONFIG="debug" ;;
    run)   RUN=1 ;;
    selftest) SELFTEST=1 ;;
  esac
done

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 簽章：依序找 Apple Development / Developer ID 憑證、本機自簽的
# "Kanpe Local Signing"（用 ./make-cert.sh 建立；螢幕錄製權限重編後都不會失效），
# 都沒有就 ad-hoc（每次重編可能要重新授權）。可用 SIGN_IDENTITY 環境變數指定。
LOCAL_IDENTITY="Kanpe Local Signing"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$( (security find-identity -v -p codesigning 2>/dev/null || true) \
    | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
fi
if [ -z "${SIGN_IDENTITY:-}" ] && security find-identity -p codesigning 2>/dev/null | grep -q "\"$LOCAL_IDENTITY\""; then
  # 自簽憑證不受信任，find-identity -v 不會列出，但 codesign 可以用
  SIGN_IDENTITY="$LOCAL_IDENTITY"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
# 螢幕鎖定（鑰匙圈被鎖住）時 codesign 會一直等待解鎖，所以加上時間限制
if ! perl -e 'alarm 30; exec @ARGV' codesign --force --sign "$SIGN_IDENTITY" "$APP"; then
  echo "❌ 簽章失敗或超過 30 秒沒有回應：鑰匙圈可能被鎖住（例如螢幕鎖定中），請解鎖後再試。" >&2
  echo "   暫時可以用 ad-hoc 簽章：SIGN_IDENTITY=- ./build.sh（重編後要重新授權螢幕錄製）" >&2
  exit 1
fi
echo "✅ 已建立 ${APP}（簽章：${SIGN_IDENTITY}）"

if [ "$RUN" = 1 ]; then
  pkill -x "$APP_NAME" 2>/dev/null || true
# 等舊的程序真的結束，否則 open 可能接到正在關閉的舊程序
for _ in $(seq 1 50); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.1; done
  open "$APP"
fi

if [ "$SELFTEST" = 1 ]; then
  LOG="$HOME/Library/Logs/Kanpe/selftest.log"
  rm -f "$LOG"
  pkill -x "$APP_NAME" 2>/dev/null || true
# 等舊的程序真的結束，否則 open 可能接到正在關閉的舊程序
for _ in $(seq 1 50); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.1; done
  # 一定要用 open 以 App 身分啟動，螢幕錄製權限才會算在 Kanpe 上
  open -n -W "$APP" --args --selftest
  cat "$LOG"
  grep -q "全部通過" "$LOG"
fi
