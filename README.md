# Linux Dementia

`dementia-linux` is an experimental Linux kernel module that creates a RAM-backed block device called `/dev/dementia0`, and introduces controlled data corruption into its reads and writes. Format that device as swap and Linux may eventually receive damaged pages back from it: basically swap dementia.

> [!CAUTION]
> This module deliberately loses, changes, fabricates, and misdirects data. A kernel module also runs with full kernel privileges. Use it only for fun, education, and testing inside a disposable virtual machine. Never point it at data you care about, and do not load experimental kernel code on a production host.

![img.png](.github/assets/img.png)

## What it is (and is not)

The module is a volatile block device. It does not search process memory and mutate arbitrary RAM directly. The connection to memory corruption appears when `/dev/dementia0` is enabled as swap: the kernel writes memory pages to the device, and the module can damage those writes or return damaged data when the pages are read back.

The same device can also be used without swap to test software against unreliable block storage. Its contents exist only in RAM and disappear when the module is unloaded.

The module provides:

- "deterministic" experiments through an explicit PRNG seed;
- separate read-side and write-side fault modes;
- delayed faults after a chosen amount of write traffic;
- periodic faults, optional interval jitter, and progressively more frequent faults;
- a deliberately indiscriminate `chaos` mode;
- event counters and optional per-event kernel logging;
- a disposable QEMU laboratory included in this repository.

## Corruption modes

| Mode | Applies to | Effect |
| --- | --- | --- |
| `none` | Neither | Ordinary RAM-disk behavior. Useful as a control. |
| `drop_write` | Writes | Acknowledges the write successfully but stores none of it. |
| `flip_byte` | Writes | Stores the request, then flips one random bit in one byte belonging to that request. |
| `random_page` | Writes | Stores the request, then replaces the storage page containing a randomly chosen request byte with PRNG data. |
| `torn_write` | Writes | Stores only the first or second half of the request; the other half retains its previous contents. |
| `misdirect_write` | Writes | Stores the request at a different, randomly selected page offset, wrapping at the end of the device. |
| `wrong_page` | Reads | Returns data from one kernel page after the requested location, wrapping at the end. |
| `random_read` | Reads | Returns generated PRNG bytes without changing stored data. |
| `zero_read` | Reads | Returns zeroes without changing stored data. |
| `ones_read` | Reads | Returns `0xff` bytes without changing stored data. |
| `chaos` | Reads and writes | Selects one applicable fault at random for every scheduled event. |

At most one corruption event is applied to each block request.

## Build the module

The repository build is reproducible and targets the kernel release pinned in `config/lab.env`. It requires Docker and builds an `amd64` module in a container:

```bash
./build_module.sh
```

The resulting files are:

- `out/dementia.ko` — the kernel module;
- `out/dementia.ko.manifest` — kernel release, vermagic, and checksum;
- `out/modules.iso` — a read-only image containing the module, manifest, and this README.

To compile directly for the currently running Linux kernel instead, install its matching headers and run:

```bash
make -C "/lib/modules/$(uname -r)/build" M="$PWD/module" modules
```

The kernel that loads a module must be compatible with the kernel headers used to build it.

## Quick start: use it as swap

The following commands must run inside a disposable Linux VM. The repository's test VM mounts `dementia.ko` at `/mnt/modules/dementia.ko`.

```bash
# Create a 512 MiB device and corrupt approximately every 64 MiB of writes.
sudo insmod /mnt/modules/dementia.ko \
  size_mb=512 \
  mode=flip_byte \
  seed=12345 \
  event_interval_mb=64 \
  verbose=1

sudo mkswap /dev/dementia0
sudo swapon --priority 100 /dev/dementia0
swapon --show

# Generate memory pressure; tune the size for the VM's available RAM and swap.
stress --vm 2 --vm-bytes 2G --vm-keep

# Always stop using the device before unloading its driver.
sudo swapoff /dev/dementia0
sudo rmmod dementia  # coffee prevents dementia.
```

Whether pages actually reach swap depends on available memory, workload, cgroup limits, and `vm.swappiness`. Confirm activity with `swapon --show`, `/proc/swaps`, and kernel logs rather than assuming that memory pressure caused swap I/O.

## Scheduling corruption

A mode describes *what* a fault does. The scheduling parameters describe *when* it occurs.

> [!IMPORTANT]
> A non-`none` mode does not enable events by itself. With the defaults (`event_always=0` and `event_interval_mb=0`), no corruption occurs.

There are two basic schedules:

```bash
# Corrupt every applicable block request.
sudo insmod dementia.ko mode=drop_write event_always=1

# Corrupt after each 32 MiB of applicable I/O.
sudo insmod dementia.ko mode=zero_read event_interval_mb=32
```

`applicable I/O` means writes for write-side modes, reads for read-side modes, and both for `chaos`. Traffic accumulates until the interval is reached; any excess carries into the next interval. A single large request still produces no more than one event.

The advanced scheduler can delay the onset and make faults become more frequent:

```bash
sudo insmod dementia.ko \
  size_mb=1024 \
  mode=chaos \
  seed=20260722 \
  trigger_after_mb=256 \
  event_interval_mb=128 \
  event_jitter_pct=20 \
  decay_over_mb=2048 \
  final_interval_mb=8 \
  verbose=1
```

This waits until 256 MiB has been written, initially schedules events about every 128 MiB (with seeded variation from 102.4 to 153.6 MiB), and linearly reduces the nominal interval to 8 MiB over the next 2 GiB written.

`trigger_after_mb` and decay progress are always based on cumulative bytes written to the device, even for read-side modes. Once the trigger has been reached, the event interval itself counts only I/O applicable to the selected mode.

## Module arguments

All parameters are chosen at load time and are read-only while the module is loaded.

| Argument | Default | Meaning |
| --- | ---: | --- |
| `size_mb` | `512` | Capacity of `/dev/dementia0` in MiB. The module allocates this RAM when it loads. Must be nonzero. |
| `mode` | `none` | Corruption effect. Must be one of the names in the modes table. |
| `seed` | `0` | PRNG seed. Zero asks the kernel to choose a seed and report it in `dmesg`; supply a nonzero value for repeatable experiments. |
| `verbose` | `0` | With `1`, log every corruption and its details. With `0`, log the first event and then every millionth event. |
| `trigger_after_mb` | `0` | Suppress faults until this many cumulative MiB have been written. |
| `event_interval_mb` | `0` | MiB of applicable I/O per event. Zero disables events unless `event_always=1`; after completed decay, zero can instead mean every applicable request. |
| `event_always` | `0` | With `1`, corrupt every applicable request after the trigger. Cannot be combined with interval, jitter, or decay options. |
| `event_jitter_pct` | `0` | Seeded variation around every interval, from 0 through 100 percent. Requires `event_interval_mb`. |
| `decay_over_mb` | `0` | Number of written MiB over which the interval decreases linearly to `final_interval_mb`. Requires `event_interval_mb`. |
| `final_interval_mb` | `0` | Interval at the end of decay. Cannot exceed `event_interval_mb`; zero means every applicable request after decay completes. |

Useful inspection commands:

```bash
modinfo ./dementia.ko
sudo dmesg -wH
cat /sys/module/dementia/parameters/mode
cat /sys/module/dementia/parameters/seed
```

The initial `dmesg` message records the effective seed and schedule. Unloading the module reports total bytes written and total corruption events. With `verbose=1`, logs include details such as the affected sector, flipped bit, replacement page, or misdirected target.

## Example experiments

### Verify a write fault without involving swap

This is the smallest deterministic smoke test. It writes one block and verifies that the data read back is different.

```bash
sudo insmod ./dementia.ko size_mb=16 mode=flip_byte seed=123 event_always=1 verbose=1
dd if=/dev/zero of=/tmp/expected bs=4096 count=1 status=none
sudo dd if=/tmp/expected of=/dev/dementia0 bs=4096 count=1 conv=fsync status=none
sudo dd if=/dev/dementia0 of=/tmp/actual bs=4096 count=1 status=none
cmp /tmp/expected /tmp/actual || echo "corruption observed"
sudo rmmod dementia
```

### Establish a healthy control

`mode=none` makes the device an ordinary volatile RAM disk. This is useful for checking that a workload fails only when corruption is enabled.

```bash
sudo insmod ./dementia.ko size_mb=256 mode=none
sudo mkswap /dev/dementia0
sudo swapon /dev/dementia0
# Run the control workload here.
sudo swapoff /dev/dementia0
sudo rmmod dementia
```

### Simulate gradual read-side decline

```bash
sudo insmod ./dementia.ko \
  size_mb=1024 \
  mode=wrong_page \
  seed=42 \
  trigger_after_mb=128 \
  event_interval_mb=64 \
  event_jitter_pct=10 \
  decay_over_mb=1024 \
  final_interval_mb=4
sudo mkswap /dev/dementia0
sudo swapon --priority 100 /dev/dementia0
# Apply sustained memory pressure, observe the guest, then swapoff and unload.
```

For reproducible comparisons, keep the seed, kernel, I/O sizes, workload, and concurrency the same. A fixed seed makes the module's random choices deterministic, but changes in request ordering or request merging can still change the observed sequence.

## Included disposable test environment

The repository includes a pinned Debian QEMU lab. Docker prepares the guest image and builds the matching module; each run then uses a fresh qcow2 overlay, so ordinary guest changes are discarded on exit.

Host requirements are Docker, QEMU with `qemu-system-x86_64` and `qemu-img`, and enough disk space for the Debian image. The first run downloads and provisions the pinned image, so it takes longer than later runs.

```bash
# Build, boot a headless VM, and run the complete automated module test suite.
./test_dementia.sh

# Open an interactive serial-console VM.
./run_tty.sh

# From another terminal, connect over SSH (default forwarded port: 2222).
./scripts/ssh_tty.sh

# Open the disposable XFCE lab (currently macOS/QEMU Cocoa only).
./run_de.sh
```

Inside either interactive guest, the current module and this README are available on the read-only image mounted at `/mnt/modules`. Login credentials are `user` / `user` (passwordless `sudo`) or `root` / `root`. Exit the serial console with `Ctrl-a`, then `x`; close the QEMU window to stop the graphical lab.

Useful runner overrides include:

```bash
VM_MEMORY=2G VM_CPUS=2 SSH_PORT=2223 ./run_tty.sh
KEEP_OVERLAY=1 ./run_tty.sh
VM_SWAPPINESS=200 ./test_dementia.sh
DE_VM_MEMORY=6G DE_VM_CPUS=4 ./run_de.sh
```

`KEEP_OVERLAY=1` preserves the otherwise disposable run disk and prints its path at shutdown. Treat preserved overlays as contaminated test artifacts, especially after enabling corrupted swap.
