#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")" && pwd)"

printf '\nPreparing the pinned text image\n'
"$ROOT/scripts/prepare_image.sh"

printf '\nBuilding the Dementia module and read-only laboratory ISO\n'
"$ROOT/scripts/build_module.sh"

printf '\nPreparing the XFCE image layered on the text image\n'
"$ROOT/scripts/prepare_de_image.sh"

printf '\nStarting the interactive graphical VM\n'
exec "$ROOT/scripts/run_de.sh"
