#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")" && pwd)"
exec "$ROOT/scripts/build_module.sh" "$@"
