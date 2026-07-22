#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly SSH_PORT="${SSH_PORT:-2222}"
# shellcheck source=config/lab.env
source "$ROOT/config/lab.env"

if [[ ! -f "$ROOT/out/dementia.ko" || ! -f "$ROOT/out/modules.iso" ]]; then
    printf 'Missing module artifacts; run ./build_module.sh first.\n' >&2
    exit 1
fi

ssh \
    -i "$ROOT/vm/ssh/id_ed25519" \
    -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    user@127.0.0.1 \
    "set -eu
     printf '%s\\n' 'Verifying the running kernel release'
     test \"\$(uname -r)\" = \"$EXPECTED_KERNEL_RELEASE\"
     printf '%s\\n' 'Verifying configured VM swappiness'
     test \"\$(cat /proc/sys/vm/swappiness)\" = \"$VM_SWAPPINESS\"
     printf '%s\\n' 'Loading a non-corrupting 16 MiB dementia device'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=none verbose=true
     test -b /dev/dementia0
     printf '%s\\n' 'Formatting, enabling, and disabling real swap'
     sudo mkswap /dev/dementia0 >/dev/null
     sudo swapon /dev/dementia0
     grep -q '^/dev/dementia0 ' /proc/swaps
     sudo swapoff /dev/dementia0
     sudo rmmod dementia
     printf '%s\\n' 'Reloading with deterministic flip_byte corruption'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=flip_byte seed=123 event_always=true verbose=true
     dd if=/dev/zero of=/tmp/dementia.expected bs=4096 count=1 status=none
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     ! cmp -s /tmp/dementia.expected /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=flip_byte' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Preparing recognizable test data'
     dd if=/bin/sh of=/tmp/dementia.expected bs=4096 count=1 status=none
     dd if=/dev/zero of=/tmp/dementia.zero bs=4096 count=1 status=none
     head -c 4096 /dev/zero | tr '\\000' '\\377' > /tmp/dementia.ones
     printf '%s\\n' 'Checking that zero-valued scheduler defaults disable corruption'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=drop_write seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.expected /tmp/dementia.actual
     sudo rmmod dementia
     printf '%s\\n' 'Checking one event for each MiB of applicable traffic'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=flip_byte event_interval_mb=1 seed=123 verbose=true
     sudo dd if=/dev/zero of=/dev/dementia0 bs=1M count=1 conv=fsync status=none
     sudo dd if=/dev/zero of=/dev/dementia0 bs=1M count=1 seek=1 conv=fsync status=none
     sudo rmmod dementia
     sudo dmesg | grep 'dementia: removed after 2097152 bytes written and 2 corruptions' | tail -n 1
     printf '%s\\n' 'Checking sparse non-verbose activity logging'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=drop_write event_always=true seed=123
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dmesg | grep 'dementia: active mode=drop_write corruptions=1' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking verbose drop_write details'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=drop_write event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=drop_write .*action=acknowledged_without_store' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking verbose wrong_page details'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=wrong_page event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=wrong_page .*source_sector=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking verbose random_read details'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=random_read event_always=true seed=123 verbose=true
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     ! cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=random_read .*generated_bytes=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking zero_read with event_always'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=zero_read event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=zero_read .*fill=0x00' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking ones_read'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=ones_read event_always=true seed=123 verbose=true
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.ones /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=ones_read .*fill=0xff' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking verbose random_page details'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=random_page event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     ! cmp -s /tmp/dementia.expected /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=random_page .*page_byte_offset=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking torn_write'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=torn_write event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     ! cmp -s /tmp/dementia.expected /tmp/dementia.actual
     ! cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=torn_write .*kept_half=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking misdirect_write'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=misdirect_write event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=misdirect_write .*target_sector=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking interval decay into always-corrupt behavior'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=zero_read event_interval_mb=4 decay_over_mb=1 final_interval_mb=0 seed=123 verbose=true
     sudo dd if=/dev/urandom of=/dev/dementia0 bs=1M count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     cmp -s /tmp/dementia.zero /tmp/dementia.actual
     sudo dmesg | grep 'dementia: corruption=zero_read .*fill=0x00' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking verbose chaos details'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=chaos event_always=true seed=123 verbose=true
     sudo dd if=/tmp/dementia.expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
     sudo dd if=/dev/dementia0 of=/tmp/dementia.actual bs=4096 count=1 status=none
     ! cmp -s /tmp/dementia.expected /tmp/dementia.actual
     sudo dmesg | tail -n 10 | grep 'dementia: corruption=' | tail -n 1
     sudo rmmod dementia
     printf '%s\\n' 'Checking a 64-bit trigger threshold'
     sudo insmod /mnt/modules/dementia.ko size_mb=16 mode=none trigger_after_mb=100000000000
     sudo rmmod dementia
     sudo dmesg | grep 'dementia: removed' | tail -n 1
     sudo rm -f /tmp/dementia.expected /tmp/dementia.actual /tmp/dementia.zero /tmp/dementia.ones"
