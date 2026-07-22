#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")" && pwd)"

printf '\nPreparing the pinned text image\n'
"$ROOT/scripts/prepare_image.sh"

printf '\nBuilding the kernel module and module ISO\n'
"$ROOT/scripts/build_module.sh"

printf '\nStarting the interactive ephemeral VM\n'
exec "$ROOT/scripts/run_tty.sh"
