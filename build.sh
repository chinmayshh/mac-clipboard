#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
rm -rf MacClipboard.app
mkdir -p MacClipboard.app/Contents/MacOS
clang -O2 -fobjc-arc -mmacosx-version-min=12.0 main.m -framework AppKit -framework Carbon -o MacClipboard.app/Contents/MacOS/MacClipboard
cp Info.plist MacClipboard.app/Contents/Info.plist
echo "Built MacClipboard.app — run: open MacClipboard.app"
