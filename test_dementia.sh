#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")" && pwd)"

printf '\nPreparing the pinned text image\n'
"$ROOT/scripts/prepare_image.sh"

printf '\nBuilding the Dementia kernel module and module ISO\n'
"$ROOT/scripts/build_module.sh"

printf '\nBooting an ephemeral VM to test dementia.ko\n'
LAB_MODE=automatic exec "$ROOT/scripts/run_tty.sh"
