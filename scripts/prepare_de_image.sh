#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=config/lab.env
source "$ROOT/config/lab.env"

readonly TOOL_IMAGE="${TOOL_IMAGE:-dementia-linux-tools:local}"

printf 'Building the graphical-profile preparation container\n'
docker build --tag "$TOOL_IMAGE" "$ROOT/scripts/prepare"

printf 'Preparing the sealed XFCE profile on top of the text profile\n'
docker run \
    --rm \
    --env HOME=/tmp \
    --env "HOST_UID=$(id -u)" \
    --env "HOST_GID=$(id -g)" \
    --env "IMAGE_ID=$DEBIAN_IMAGE_ID" \
    --env "DEBIAN_SNAPSHOT=$DEBIAN_SNAPSHOT" \
    --env "DE_DISK_SIZE=$DE_DISK_SIZE" \
    --mount "type=bind,src=$ROOT,target=/workspace" \
    "$TOOL_IMAGE" \
    prepare-de
