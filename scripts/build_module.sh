#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=config/lab.env
source "$ROOT/config/lab.env"

readonly SAFE_KERNEL_TAG="${EXPECTED_KERNEL_RELEASE//+/-}"
readonly BUILDER_IMAGE="${BUILDER_IMAGE:-dementia-linux-builder:$SAFE_KERNEL_TAG}"

mkdir -p "$ROOT/out"

printf 'Building the exact-kernel builder container\n'
docker build \
    --platform linux/amd64 \
    --build-arg "KERNEL_RELEASE=$EXPECTED_KERNEL_RELEASE" \
    --build-arg "KERNEL_PACKAGE_VERSION=$KERNEL_PACKAGE_VERSION" \
    --build-arg "DEBIAN_SNAPSHOT=$DEBIAN_SNAPSHOT" \
    --tag "$BUILDER_IMAGE" \
    "$ROOT/scripts/builder"

printf 'Compiling dementia.ko and packaging modules.iso\n'
docker run \
    --rm \
    --platform linux/amd64 \
    --user "$(id -u):$(id -g)" \
    --env HOME=/tmp \
    --mount "type=bind,src=$ROOT/module,target=/src,readonly" \
    --mount "type=bind,src=$ROOT/README.md,target=/README.md,readonly" \
    --mount "type=bind,src=$ROOT/out,target=/out" \
    "$BUILDER_IMAGE"

printf '\nBuilt module artifacts:\n'
printf '  %s\n' "$ROOT/out/dementia.ko"
printf '  %s\n' "$ROOT/out/dementia.ko.manifest"
printf '  %s\n' "$ROOT/out/modules.iso"
