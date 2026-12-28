#!/usr/bin/env bash
# Fills in the package descriptions for one release. It submits nothing.
#
#   packaging/render.sh 0.8.0-alpha path/to/SHA256SUMS out
set -euo pipefail
[ $# -eq 3 ] || { sed -n '2,4p' "$0"; exit 2; }
version=$1 sums=$2 out=$3
here=$(cd "$(dirname "$0")" && pwd)

edits=(-e "s|@VERSION@|$version|g" -e "s|@URL@|https://github.com/grynz-org/GRYNZ/releases/download/v$version|g")
for target in {x86_64,aarch64}-{windows,linux,macos}; do
  case $target in *windows) ending=zip ;; *) ending=tar.gz ;; esac
  file="grynz-$version-$target.$ending"
  # sha256sum puts a * before the name of a file it read as binary.
  sum=$(awk -v f="$file" '$2 == f || $2 == "*" f { print $1 }' "$sums")
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || { echo "no checksum for $file in $sums" >&2; exit 1; }
  edits+=(-e "s|@SHA256:$target@|$sum|g")
done

mkdir -p "$out/scoop" "$out/homebrew" "$out/winget"
sed "${edits[@]}" "$here/scoop.json" > "$out/scoop/grynz.json"
sed "${edits[@]}" "$here/homebrew.rb" > "$out/homebrew/grynz.rb"
for file in "$here"/winget/*.yaml; do sed "${edits[@]}" "$file" > "$out/winget/$(basename "$file")"; done
if grep -rn '@[A-Z0-9:]*@' "$out"; then echo "something was not filled in" >&2; exit 1; fi
