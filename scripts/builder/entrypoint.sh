#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_DIR=/src
readonly OUTPUT_DIR=/out
readonly BUILD_DIR="$(mktemp -d /tmp/dementia-module.XXXXXX)"
readonly KERNEL_BUILD="/lib/modules/${KERNEL_RELEASE:?}/build"

cp -a "$SOURCE_DIR/." "$BUILD_DIR/"
make -C "$KERNEL_BUILD" M="$BUILD_DIR" modules

install -m 0644 "$BUILD_DIR/dementia.ko" "$OUTPUT_DIR/dementia.tmp.ko"

{
    printf 'kernel_release=%s\n' "$KERNEL_RELEASE"
    printf 'vermagic=%s\n' "$(modinfo -F vermagic "$OUTPUT_DIR/dementia.tmp.ko")"
    printf 'sha256=%s\n' "$(sha256sum "$OUTPUT_DIR/dementia.tmp.ko" | cut -d ' ' -f 1)"
} >"$OUTPUT_DIR/dementia.ko.manifest.tmp"

xorriso \
    -as mkisofs \
    -quiet \
    -volid DEMENTIA_MODULES \
    -joliet \
    -rock \
    -output "$OUTPUT_DIR/modules.iso.tmp" \
    -graft-points \
    "dementia.ko=$OUTPUT_DIR/dementia.tmp.ko" \
    "dementia.ko.manifest=$OUTPUT_DIR/dementia.ko.manifest.tmp" \
    "README.md=/README.md"

mv "$OUTPUT_DIR/dementia.tmp.ko" "$OUTPUT_DIR/dementia.ko"
mv "$OUTPUT_DIR/dementia.ko.manifest.tmp" "$OUTPUT_DIR/dementia.ko.manifest"
mv "$OUTPUT_DIR/modules.iso.tmp" "$OUTPUT_DIR/modules.iso"

modinfo "$OUTPUT_DIR/dementia.ko"
