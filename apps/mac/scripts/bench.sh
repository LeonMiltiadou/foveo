#!/bin/zsh
# Times Foveo's hot paths (library scan, search, reading text, thumbnails, the ⇧⌘4 freeze)
# on a made-up 2,000-shot library in a temp folder. Nothing appears on screen.
#   scripts/bench.sh
set -e
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
target="$(uname -m)-apple-macosx14.0"
swiftc -O -target "$target" -package-name Foveo -module-name FoveoTransport -emit-module \
  -emit-module-path "$out/FoveoTransport.swiftmodule" -emit-library -static Sources/FoveoTransport/*.swift -o "$out/libFoveoTransport.a"
swiftc -O -target "$target" -package-name Foveo -module-name FoveoKit -I "$out" -L "$out" -lFoveoTransport \
  Sources/FoveoKit/*.swift scripts/bench/main.swift -o "$out/bench"
"$out/bench"
