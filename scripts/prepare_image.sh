#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=config/lab.env
source "$ROOT/config/lab.env"

readonly TOOL_IMAGE="${TOOL_IMAGE:-dementia-linux-tools:local}"
readonly IMAGE_URL="${IMAGE_URL:-$DEBIAN_IMAGE_URL}"
readonly IMAGE_SHA512="${IMAGE_SHA512:-$DEBIAN_IMAGE_SHA512}"

printf 'Building the preparation container\n'
docker build --tag "$TOOL_IMAGE" "$ROOT/scripts/prepare"

printf 'Verifying the base image and sealed text profile\n'
docker run \
    --rm \
    --env HOME=/tmp \
    --env "HOST_UID=$(id -u)" \
    --env "HOST_GID=$(id -g)" \
    --env "IMAGE_ID=$DEBIAN_IMAGE_ID" \
    --env "IMAGE_URL=$IMAGE_URL" \
    --env "IMAGE_SHA512=$IMAGE_SHA512" \
    --env "EXPECTED_KERNEL_RELEASE=$EXPECTED_KERNEL_RELEASE" \
    --env "VM_SWAPPINESS=$VM_SWAPPINESS" \
    --mount "type=bind,src=$ROOT,target=/workspace" \
    "$TOOL_IMAGE" \
    prepare
