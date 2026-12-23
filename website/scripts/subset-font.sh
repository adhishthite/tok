#!/bin/sh
# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0
#
# Rebuilds the Devanagari font with only the characters and weights this page uses.
# Run it after you change Hindi or Marathi copy. Requires uv.
set -eu
cd "$(dirname "$0")/.."
source=node_modules/@fontsource-variable/anek-devanagari/files/anek-devanagari-devanagari-wght-normal.woff2
output=src/fonts/anek-devanagari-subset.woff2
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
text=$(grep -rhoE '[^ -~]+' src --include='*.ts' --include='*.tsx' | tr -d '\n')
uvx --from 'fonttools[woff]' fonttools subset "$source" \
  --text="$text" --layout-features='*' --output-file="$scratch/subset.ttf"
uvx --from 'fonttools[woff]' fonttools varLib.instancer "$scratch/subset.ttf" wght=400:650 \
  --output="$scratch/limited.ttf" --quiet
uvx --from 'fonttools[woff]' fonttools ttLib.woff2 compress "$scratch/limited.ttf" -o "$output"
ls -l "$output"
