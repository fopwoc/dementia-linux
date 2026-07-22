#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly VM_DIR="$ROOT/vm"
readonly GRAPHICAL_TEMPLATE="$VM_DIR/templates/graphical.qcow2"
readonly GRAPHICAL_READY="$VM_DIR/templates/graphical.ready"
readonly MODULES_ISO="$ROOT/out/modules.iso"
readonly RUNS_DIR="$VM_DIR/runs"
readonly KEEP_OVERLAY="${KEEP_OVERLAY:-0}"

for command in qemu-img qemu-system-x86_64; do
    if ! command -v "$command" >/dev/null; then
        printf 'Missing host dependency: %s\n' "$command" >&2
        exit 1
    fi
done

for file in "$GRAPHICAL_TEMPLATE" "$GRAPHICAL_READY" "$MODULES_ISO"; do
    if [[ ! -f "$file" ]]; then
        printf 'Missing %s; run ./run_de.sh to prepare it.\n' "$file" >&2
        exit 1
    fi
done

mkdir -p "$RUNS_DIR"
readonly RUN_DIR="$(mktemp -d "$RUNS_DIR/graphical.XXXXXX")"
readonly RUN_DISK="$RUN_DIR/scratch.qcow2"

cleanup() {
    if [[ "$KEEP_OVERLAY" == 1 ]]; then
        printf '\nKept graphical run overlay: %s\n' "$RUN_DISK"
        return
    fi

    printf '\nRemoving the graphical run overlay\n'
    rm -f -- "$RUN_DISK"
    rmdir -- "$RUN_DIR"
}
trap cleanup EXIT

(
    cd "$RUN_DIR"
    qemu-img create \
        -q \
        -f qcow2 \
        -F qcow2 \
        -b ../../templates/graphical.qcow2 \
        scratch.qcow2
)

host_arch="$(uname -m)"
host_os="$(uname -s)"
accel_args=(-accel tcg,thread=multi -cpu max)
zoom_to_fit=on
case "${DE_ZOOM_TO_FIT:-1}" in
    0) zoom_to_fit=off ;;
    1) ;;
    *)
        printf 'DE_ZOOM_TO_FIT must be 0 or 1.\n' >&2
        exit 2
        ;;
esac
display_args=(-display "cocoa,show-cursor=on,zoom-to-fit=$zoom_to_fit,left-command-key=off")

if [[ "$host_arch" == x86_64 && "$host_os" == Linux && -r /dev/kvm && -w /dev/kvm ]]; then
    accel_args=(-accel kvm -cpu host)
elif [[ "$host_arch" == x86_64 && "$host_os" == Darwin ]]; then
    accel_args=(-accel hvf -cpu host)
fi

if [[ "$host_os" != Darwin ]]; then
    printf 'The graphical runner currently requires QEMU Cocoa on macOS.\n' >&2
    exit 1
fi

printf 'Opening the disposable XFCE laboratory\n'
printf '  disk:    %s\n' "$RUN_DISK"
printf '  desktop: automatic login as user\n'
if [[ "$zoom_to_fit" == on ]]; then
    printf '  display: Cocoa scales the guest output to fit the window\n'
else
    printf '  display: native pixels (Cocoa scaling disabled)\n'
fi
printf '  stop:    close the QEMU window\n\n'

qemu-system-x86_64 \
    -name debian-de \
    -machine q35 \
    "${accel_args[@]}" \
    -m "${DE_VM_MEMORY:-4G}" \
    -smp "${DE_VM_CPUS:-4}" \
    -drive "file=$RUN_DISK,if=virtio,format=qcow2" \
    -drive "file=$MODULES_ISO,if=virtio,format=raw,media=cdrom,readonly=on" \
    -vga std \
    -device virtio-tablet-pci \
    "${display_args[@]}" \
    -serial none \
    -monitor none \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0
