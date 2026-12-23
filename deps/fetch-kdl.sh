#!/usr/bin/env bash
set -euo pipefail

commit=22fa7655d70de1f447c864921ab847effec355f3
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git -C "$work" init -q
git -C "$work" fetch -q --depth=1 https://codeberg.org/desttinghim/zig-kdl.git "$commit"
mkdir -p -- "$2"
git -C "$work" archive "$commit" LICENSE.txt src | tar -x -C "$2"
patch --fuzz=0 -s -d "$2" -p1 < "$1"
