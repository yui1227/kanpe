#!/bin/bash
# 單元測試（不需要螢幕錄製權限）：OCR、段落整理、語言偵測與對應、LLM 輸出過濾
# 只裝 Command Line Tools 時，swift-testing 的 framework 不在預設搜尋路徑，要手動加。
set -euo pipefail
cd "$(dirname "$0")"
DEV="$(xcode-select -p)"
FLAGS=()
if [[ "$DEV" == *CommandLineTools* ]]; then
  FW="$DEV/Library/Developer/Frameworks"
  LIB="$DEV/Library/Developer/usr/lib"
  FLAGS=(-Xswiftc -F -Xswiftc "$FW" -Xlinker -F -Xlinker "$FW"
         -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$LIB")
fi
swift test "${FLAGS[@]}" "$@"
