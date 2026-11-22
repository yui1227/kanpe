#!/bin/bash
# 產生指定方案的 AppIcon.iconset，並用 iconutil 轉成 Resources/AppIcon.icns
# 用法：design/make-icns.sh <方案編號 1|2|3>
set -euo pipefail

OPT="${1:-}"
if [[ ! "$OPT" =~ ^[123]$ ]]; then
  echo "用法：$0 <方案編號 1|2|3>" >&2
  exit 64
fi

DESIGN_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DESIGN_DIR/.." && pwd)"
WORK="$(mktemp -d -t kanpe-icon)"
trap 'rm -rf "$WORK"' EXIT

RENDERER="$WORK/icon-renderer"
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET" "$ROOT/Resources"

echo "編譯圖示產生器…"
swiftc -O "$DESIGN_DIR/icon-options/IconRenderer.swift" -o "$RENDERER"

# 每個尺寸都以向量直接重繪（不是由 1024 縮小），小尺寸較銳利
render() { "$RENDERER" render "$OPT" "$1" "$ICONSET/$2"; }
for s in 16 32 64 128 256 512; do
  render "$s"            "icon_${s}x${s}.png"
  render "$((s * 2))"    "icon_${s}x${s}@2x.png"
done
render 1024 "icon_1024x1024.png"

# iconutil 只認得 16/32/128/256/512（含 @2x）；64、1024 系列它會略過，但保留在 iconset 中無害
iconutil -c icns "$ICONSET" -o "$ROOT/Resources/AppIcon.icns"

# 另外保留一份 iconset 供檢視
rm -rf "$DESIGN_DIR/AppIcon.iconset"
cp -R "$ICONSET" "$DESIGN_DIR/AppIcon.iconset"

echo "完成：$ROOT/Resources/AppIcon.icns（方案 $OPT）"
echo "iconset：$DESIGN_DIR/AppIcon.iconset"
