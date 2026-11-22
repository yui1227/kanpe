#!/bin/bash
# 在登入鑰匙圈建立自簽的程式碼簽章憑證「Kanpe Local Signing」。
# build.sh 找到它就會用它簽章：designated requirement 綁定憑證而不是程式內容，
# 重新編譯後「螢幕錄製」權限不會失效（ad-hoc 簽章每次重編都要重新授權）。
# 憑證在鑰匙圈裡會顯示「不受信任」，這是正常的，codesign 照樣能用，不需要改系統信任設定。
# 移除：security delete-identity -c "Kanpe Local Signing"
set -euo pipefail
NAME="Kanpe Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
  echo "已經有「$NAME」憑證，不需要重建。"
  exit 0
fi
WORK="$(mktemp -d -t kanpe-cert)"
trap 'rm -rf "$WORK"' EXIT
umask 077
cat > "$WORK/cfg" <<CFG
[req]
distinguished_name=dn
prompt=no
x509_extensions=ext
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CFG
# 用系統內建的 LibreSSL：產生的 .p12 格式 security import 讀得懂
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cfg" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
PW="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
  -out "$WORK/id.p12" -passout "pass:$PW"
security import "$WORK/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PW" -T /usr/bin/codesign
echo "✅ 已建立「$NAME」。之後 ./build.sh 會自動用它簽章。"
