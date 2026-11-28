#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FONT_ROOT="$ROOT/assets/fonts"
LICENSE_ROOT="$FONT_ROOT/licenses"
mkdir -p "$FONT_ROOT" "$LICENSE_ROOT"

fetch() {
  local url="$1" target="$2" min_size="${3:-1000000}"
  if [[ ! -f "$target" || "$(wc -c < "$target")" -lt "$min_size" ]]; then
    curl -fL --retry 3 --retry-delay 2 "$url" -o "$target"
  fi
  if [[ ! -f "$target" || "$(wc -c < "$target")" -lt "$min_size" ]]; then
    echo "Downloaded file looks incomplete: $target" >&2
    exit 1
  fi
}

BASE='https://raw.githubusercontent.com/jasonhandwriting/JasonHandwriting/master'
fetch "$BASE/JasonHandwriting1.ttf" "$FONT_ROOT/JasonHandwriting1.ttf"
fetch "$BASE/JasonHandwriting2.ttf" "$FONT_ROOT/JasonHandwriting2.ttf"
fetch "$BASE/JasonHandwriting3.ttf" "$FONT_ROOT/JasonHandwriting3.ttf"

LIKE_URL='https://wangchujiang.com/free-font/fonts/%E6%A0%97%E5%A3%B3%E5%AD%97%E5%BA%93/%E6%A0%97%E5%A3%B3%E5%9D%9A%E5%9D%9A%E4%BD%93.ttf'
fetch "$LIKE_URL" "$FONT_ROOT/栗壳坚坚体.ttf" 1000000

# Acy Regular 已随仓库提交；仅当缺失时才去下载第三方压缩包。
if [[ ! -s "$FONT_ROOT/Acy-Regular.otf" || "$(wc -c < "$FONT_ROOT/Acy-Regular.otf")" -lt 100000 ]]; then
  ACY_ZIP="${TMPDIR:-/tmp}/Acy-Font-1.6.zip"
  fetch 'https://font.doany.cn/fonts/Acy-Font/Acy-Font.zip' "$ACY_ZIP" 100000
  ACY_TEMP="${TMPDIR:-/tmp}/instax-studio-acy-font"
  rm -rf "$ACY_TEMP"
  mkdir -p "$ACY_TEMP"
  unzip -q "$ACY_ZIP" -d "$ACY_TEMP"
  ACY_SOURCE="$(find "$ACY_TEMP" -type f -name 'Acy-Regular.otf' -print -quit)"
  if [[ -z "$ACY_SOURCE" || ! -s "$ACY_SOURCE" || "$(wc -c < "$ACY_SOURCE")" -lt 100000 ]]; then
    echo 'Acy font archive did not contain a valid Acy-Regular.otf.' >&2
    exit 1
  fi
  cp "$ACY_SOURCE" "$FONT_ROOT/Acy-Regular.otf"
fi
fetch 'https://raw.githubusercontent.com/lxfly2000/Acy-Font/master/LICENSE.TXT' "$LICENSE_ROOT/Acy-LICENSE.TXT" 3000

echo 'Handwriting fonts ready: Qingsong 1/2/3, 栗壳坚坚体, Acy Regular.'
