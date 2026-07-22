#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly VM_DIR="$ROOT/vm"
readonly TEXT_TEMPLATE="$VM_DIR/templates/text.qcow2"
readonly TEXT_READY="$VM_DIR/templates/text.ready"
readonly RUNS_DIR="$VM_DIR/runs"
readonly KEEP_OVERLAY="${KEEP_OVERLAY:-0}"
readonly MODULES_ISO="$ROOT/out/modules.iso"
readonly LAB_MODE="${LAB_MODE:-tty}"
readonly BOOT_TIMEOUT="${BOOT_TIMEOUT:-120}"

if [[ "$LAB_MODE" != tty && "$LAB_MODE" != automatic ]]; then
    printf 'LAB_MODE must be tty or automatic.\n' >&2
    exit 2
fi

port_is_free() {
    ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

selected_ssh_port="${SSH_PORT:-}"
if [[ "$LAB_MODE" == automatic ]]; then
    if [[ -n "$selected_ssh_port" ]]; then
        if ! port_is_free "$selected_ssh_port"; then
            printf 'Requested SSH_PORT %s is already in use.\n' "$selected_ssh_port" >&2
            exit 1
        fi
    else
        for ((candidate = 22022; candidate <= 22121; candidate++)); do
            if port_is_free "$candidate"; then
                selected_ssh_port="$candidate"
                break
            fi
        done
        if [[ -z "$selected_ssh_port" ]]; then
            printf 'Could not find a free local SSH port for the automatic VM.\n' >&2
            exit 1
        fi
    fi
else
    selected_ssh_port="${selected_ssh_port:-2222}"
fi
readonly SSH_PORT="$selected_ssh_port"

if [[ ! "$BOOT_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    printf 'BOOT_TIMEOUT must be a positive number of seconds.\n' >&2
    exit 2
fi

for command in qemu-img qemu-system-x86_64; do
    if ! command -v "$command" >/dev/null; then
        printf 'Missing host dependency: %s\n' "$command" >&2
        exit 1
    fi
done

if [[ "$LAB_MODE" == automatic ]] && ! command -v ssh >/dev/null; then
    printf 'Missing host dependency: ssh\n' >&2
    exit 1
fi

for file in "$TEXT_TEMPLATE" "$TEXT_READY"; do
    if [[ ! -f "$file" ]]; then
        printf 'Missing %s; run ./run_tty.sh to prepare it.\n' "$file" >&2
        exit 1
    fi
done

if [[ ! -f "$MODULES_ISO" ]]; then
    printf 'Missing %s; run ./build_module.sh first.\n' "$MODULES_ISO" >&2
    exit 1
fi

mkdir -p "$RUNS_DIR"
readonly RUN_DIR="$(mktemp -d "$RUNS_DIR/text.XXXXXX")"
readonly RUN_DISK="$RUN_DIR/scratch.qcow2"
readonly SERIAL_LOG="$RUN_DIR/serial.log"
qemu_pid=""

cleanup() {
    if [[ -n "$qemu_pid" ]] && kill -0 "$qemu_pid" 2>/dev/null; then
        printf '\nStopping the ephemeral VM\n'
        kill "$qemu_pid"
        wait "$qemu_pid" 2>/dev/null || true
    fi

    if [[ "$KEEP_OVERLAY" == 1 ]]; then
        printf '\nKept run overlay: %s\n' "$RUN_DISK"
        printf 'Serial log: %s\n' "$SERIAL_LOG"
        return
    fi

    printf 'Removing the ephemeral overlay\n'
    rm -f -- "$RUN_DISK" "$SERIAL_LOG"
    rmdir -- "$RUN_DIR"
}
trap cleanup EXIT

printf 'Creating a fresh qcow2 overlay\n'
(
    cd "$RUN_DIR"
    qemu-img create \
        -q \
        -f qcow2 \
        -F qcow2 \
        -b ../../templates/text.qcow2 \
        scratch.qcow2
)

host_arch="$(uname -m)"
host_os="$(uname -s)"
accel_args=(-accel tcg,thread=multi -cpu max)

if [[ "$host_arch" == x86_64 && "$host_os" == Linux && -r /dev/kvm && -w /dev/kvm ]]; then
    accel_args=(-accel kvm -cpu host)
elif [[ "$host_arch" == x86_64 && "$host_os" == Darwin ]]; then
    accel_args=(-accel hvf -cpu host)
fi

printf 'Starting ephemeral text lab\n'
printf '  disk: %s\n' "$RUN_DISK"
printf '  ssh:  ssh -p %s user@127.0.0.1\n' "$SSH_PORT"
    printf '  ko:   /mnt/modules/dementia.ko (read-only module ISO)\n'
if [[ "$LAB_MODE" == tty ]]; then
    printf 'Attaching the read-only module ISO\n'
    printf 'Opening the serial console\n'
    printf '  stop: Ctrl-a, then x\n\n'
fi

qemu_args=(
    -name dementia-linux-text \
    -machine q35 \
    "${accel_args[@]}" \
    -m "${VM_MEMORY:-4G}" \
    -smp "${VM_CPUS:-4}" \
    -drive "file=$RUN_DISK,if=virtio,format=qcow2" \
    -drive "file=$MODULES_ISO,if=virtio,format=raw,media=cdrom,readonly=on" \
    -display none \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
    -device virtio-net-pci,netdev=net0
)

if [[ "$LAB_MODE" == tty ]]; then
    qemu-system-x86_64 "${qemu_args[@]}" -serial mon:stdio
    exit
fi

printf '  mode: automatic dementia block-device test\n\n'
printf 'Booting the VM on SSH port %s\n' "$SSH_PORT"
qemu-system-x86_64 "${qemu_args[@]}" -serial "file:$SERIAL_LOG" -monitor none &
qemu_pid=$!

sleep 1
if ! kill -0 "$qemu_pid" 2>/dev/null; then
    wait "$qemu_pid" || true
    qemu_pid=""
    tail -n 100 "$SERIAL_LOG" >&2 || true
    printf 'QEMU failed during startup.\n' >&2
    exit 1
fi

deadline=$((SECONDS + BOOT_TIMEOUT))
printf 'Attempting SSH for up to %s seconds\n' "$BOOT_TIMEOUT"
until ssh \
    -i "$ROOT/vm/ssh/id_ed25519" \
    -p "$SSH_PORT" \
    -o BatchMode=yes \
    -o ConnectTimeout=1 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    user@127.0.0.1 true >/dev/null 2>&1; do
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        wait "$qemu_pid" || true
        qemu_pid=""
        tail -n 100 "$SERIAL_LOG" >&2 || true
        printf 'QEMU exited before SSH became ready.\n' >&2
        exit 1
    fi
    if ((SECONDS >= deadline)); then
        tail -n 100 "$SERIAL_LOG" >&2 || true
        printf 'Timed out waiting for guest SSH after %s seconds.\n' "$BOOT_TIMEOUT" >&2
        exit 1
    fi
    sleep 1
done

printf 'SSH connected. Running module checks\n'
if ! env SSH_PORT="$SSH_PORT" "$ROOT/scripts/check_dementia.sh"; then
    tail -n 100 "$SERIAL_LOG" >&2 || true
    exit 1
fi

printf '\nAutomatic dementia block-device test passed.\n'
