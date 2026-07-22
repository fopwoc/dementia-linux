#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly SSH_PORT="${SSH_PORT:-2222}"
readonly USER_NAME="${1:-user}"

exec ssh \
    -i "$ROOT/vm/ssh/id_ed25519" \
    -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "$USER_NAME@127.0.0.1"
