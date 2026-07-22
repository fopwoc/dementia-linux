#!/usr/bin/env bash
set -euo pipefail

readonly WORKSPACE=/workspace
readonly VM_DIR="${VM_DIR:-$WORKSPACE/vm}"
readonly BASE_DIR="$VM_DIR/base"
readonly BASE="$BASE_DIR/$IMAGE_ID.qcow2"
readonly TEXT_TEMPLATE="$VM_DIR/templates/text.qcow2"
readonly TEXT_READY="$VM_DIR/templates/text.ready"
readonly SEED="$VM_DIR/seed.iso"
readonly GRAPHICAL_TEMPLATE="$VM_DIR/templates/graphical.qcow2"
readonly GRAPHICAL_READY="$VM_DIR/templates/graphical.ready"
readonly DE_SEED="$VM_DIR/de-seed.iso"
readonly SSH_DIR="$VM_DIR/ssh"
readonly PROVISION_LOG="$VM_DIR/logs/text-provision.log"
readonly DE_PROVISION_LOG="$VM_DIR/logs/de-provision.log"
readonly IMAGE_ID="${IMAGE_ID:-unknown}"
readonly IMAGE_URL="${IMAGE_URL:-}"
readonly IMAGE_SHA512="${IMAGE_SHA512:-}"
readonly EXPECTED_KERNEL_RELEASE="${EXPECTED_KERNEL_RELEASE:-}"
readonly VM_SWAPPINESS="${VM_SWAPPINESS:-}"
readonly DE_DISK_SIZE="${DE_DISK_SIZE:-}"
readonly DEBIAN_SNAPSHOT="${DEBIAN_SNAPSHOT:-}"
readonly HOST_UID="${HOST_UID:-0}"
readonly HOST_GID="${HOST_GID:-0}"

log() {
    printf '%s\n' "$*"
}

verify_base() {
    local actual
    actual="$(sha512sum "$BASE" | cut -d ' ' -f 1)"
    if [[ "$actual" != "$IMAGE_SHA512" ]]; then
        printf 'Checksum mismatch for %s\nexpected: %s\nactual:   %s\n' \
            "$BASE" "$IMAGE_SHA512" "$actual" >&2
        return 1
    fi
    qemu-img check -q "$BASE"
}

prepare() {
    : "${IMAGE_URL:?IMAGE_URL is required}"
    : "${IMAGE_SHA512:?IMAGE_SHA512 is required}"
    : "${EXPECTED_KERNEL_RELEASE:?EXPECTED_KERNEL_RELEASE is required}"
    : "${VM_SWAPPINESS:?VM_SWAPPINESS is required}"

    if [[ ! "$HOST_UID" =~ ^[0-9]+$ || ! "$HOST_GID" =~ ^[0-9]+$ ]]; then
        printf 'HOST_UID and HOST_GID must be numeric.\n' >&2
        exit 2
    fi
    if [[ ! "$VM_SWAPPINESS" =~ ^(0|[1-9]|[1-9][0-9]|1[0-9][0-9]|200)$ ]]; then
        printf 'VM_SWAPPINESS must be an integer from 0 through 200.\n' >&2
        exit 2
    fi

    mkdir -p "$BASE_DIR" "$VM_DIR/templates" "$VM_DIR/runs" "$SSH_DIR" "$VM_DIR/cloud-init" "$VM_DIR/logs" "$WORKSPACE/out"

    if [[ ! -f "$WORKSPACE/out/modules.iso" ]]; then
        local empty_modules
        empty_modules="$(mktemp -d)"
        xorriso -as mkisofs -quiet -volid DEMENTIA_MODULES -output "$WORKSPACE/out/modules.iso" "$empty_modules"
        rmdir "$empty_modules"
    fi

    if [[ ! -f "$BASE" ]]; then
        log "Downloading $IMAGE_ID"
        curl \
            --fail \
            --location \
            --retry 3 \
            --continue-at - \
            --output "$BASE.part" \
            "$IMAGE_URL"
        mv "$BASE.part" "$BASE"
    else
        log "Using existing base: $BASE"
    fi

    verify_base
    chmod 0444 "$BASE"

    if [[ ! -f "$SSH_DIR/id_ed25519" ]]; then
        ssh-keygen -q -N '' -t ed25519 -f "$SSH_DIR/id_ed25519"
    fi

    cat >"$VM_DIR/cloud-init/meta-data" <<'EOF'
instance-id: debian-tty
local-hostname: debian
EOF

    cat >"$VM_DIR/cloud-init/user-data" <<EOF
#cloud-config
disable_root: false
ssh_pwauth: true

users:
  - default
  - name: user
    gecos: Lab User
    groups: [sudo]
    shell: /bin/bash
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat "$SSH_DIR/id_ed25519.pub")

chpasswd:
  expire: false
  users:
    - name: root
      password: root
      type: text
    - name: user
      password: user
      type: text

write_files:
  - path: /etc/ssh/sshd_config.d/99-lab-password-login.conf
    permissions: '0644'
    content: |
      PasswordAuthentication yes
      PermitRootLogin yes
  - path: /etc/sysctl.d/99-dementia-lab.conf
    permissions: '0644'
    content: |
      vm.swappiness = $VM_SWAPPINESS

runcmd:
  - [sh, -c, 'install -d /mnt/modules && mount -L DEMENTIA_MODULES -t iso9660 -o ro /mnt/modules && printf "%s\n" "LABEL=DEMENTIA_MODULES /mnt/modules iso9660 ro,nofail 0 0" >> /etc/fstab']
  - [sh, -c, 'export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y --no-install-recommends htop stress tmux && apt-get clean && rm -rf /var/lib/apt/lists/*']
  - [systemctl, restart, ssh]
  - [systemctl, disable, --now, apt-daily.timer, apt-daily-upgrade.timer]
  - [systemctl, disable, unattended-upgrades.service]
  - [sysctl, --system]
  - [sh, -c, 'install -d /etc/dementia-lab && mountpoint -q /mnt/modules && test "\$(uname -r)" = "$EXPECTED_KERNEL_RELEASE" && test "\$(cat /proc/sys/vm/swappiness)" = "$VM_SWAPPINESS" && printf "KERNEL_RELEASE=%s\\nVM_SWAPPINESS=%s\\n" "\$(uname -r)" "\$(cat /proc/sys/vm/swappiness)" > /etc/dementia-lab/kernel.env && touch /var/lib/dementia-linux-text-ready']

power_state:
  delay: now
  mode: poweroff
  message: Text laboratory template prepared
  condition: test -f /var/lib/dementia-linux-text-ready
EOF

    xorriso \
        -as mkisofs \
        -quiet \
        -volid cidata \
        -joliet \
        -rock \
        -output "$SEED.tmp" \
        -graft-points \
        "meta-data=$VM_DIR/cloud-init/meta-data" \
        "user-data=$VM_DIR/cloud-init/user-data"
    mv "$SEED.tmp" "$SEED"

    if [[ ! -f "$TEXT_TEMPLATE" || ! -f "$TEXT_READY" ]]; then
        # A previous interrupted provisioning attempt is not a valid template.
        rm -f -- "$TEXT_TEMPLATE" "$TEXT_READY"
        (
            cd "$VM_DIR/templates"
            qemu-img create -q -f qcow2 -F qcow2 -b "../base/$IMAGE_ID.qcow2" text.qcow2
        )

        log "Booting tty profile provisioning"
        if ! timeout --signal=TERM "${PROVISION_TIMEOUT:-15m}" \
            qemu-system-x86_64 \
                -name debian-tty \
                -machine q35,accel=tcg \
                -cpu max \
                -m "${PROVISION_MEMORY:-2G}" \
                -smp "${PROVISION_CPUS:-2}" \
                -drive "file=$TEXT_TEMPLATE,if=virtio,format=qcow2" \
                -drive "file=$SEED,if=virtio,format=raw,media=cdrom,readonly=on" \
                -display none \
                -serial "file:$PROVISION_LOG" \
                -monitor none \
                -netdev user,id=net0 \
                -device virtio-net-pci,netdev=net0 \
                -drive "file=$WORKSPACE/out/modules.iso,if=virtio,format=raw,media=cdrom,readonly=on" \
                -no-reboot; then
            tail -n 100 "$PROVISION_LOG" >&2 || true
            rm -f -- "$TEXT_TEMPLATE"
            printf 'Text template provisioning failed; discarded partial template.\n' >&2
            exit 1
        fi

        qemu-img check -q "$TEXT_TEMPLATE"
        : >"$TEXT_READY"
    else
        log "Using sealed text profile: $TEXT_TEMPLATE"
        qemu-img check -q "$TEXT_TEMPLATE"
    fi

    chmod 0444 "$TEXT_TEMPLATE" "$TEXT_READY"
    chown -R "$HOST_UID:$HOST_GID" "$VM_DIR"

    log "Prepared text profile:"
    log "  verified base:  $BASE"
    log "  sealed template: $TEXT_TEMPLATE"
    log "  cloud-init ISO: $SEED"
    log "  vm.swappiness:  $VM_SWAPPINESS"
    log "  SSH key:        $SSH_DIR/id_ed25519"
    log "  provision log:  $PROVISION_LOG"
}

prepare_de() {
    : "${DE_DISK_SIZE:?DE_DISK_SIZE is required}"
    : "${DEBIAN_SNAPSHOT:?DEBIAN_SNAPSHOT is required}"

    if [[ ! "$HOST_UID" =~ ^[0-9]+$ || ! "$HOST_GID" =~ ^[0-9]+$ ]]; then
        printf 'HOST_UID and HOST_GID must be numeric.\n' >&2
        exit 2
    fi
    if [[ ! "$DE_DISK_SIZE" =~ ^[1-9][0-9]*[GM]$ ]]; then
        printf 'DE_DISK_SIZE must look like 8G or 4096M.\n' >&2
        exit 2
    fi
    for file in "$TEXT_TEMPLATE" "$TEXT_READY" "$WORKSPACE/out/modules.iso"; do
        if [[ ! -f "$file" ]]; then
            printf 'Missing graphical-profile prerequisite: %s\n' "$file" >&2
            exit 1
        fi
    done

    mkdir -p "$VM_DIR/templates" "$VM_DIR/runs" "$VM_DIR/cloud-init" "$VM_DIR/logs"

    cat >"$VM_DIR/cloud-init/meta-data-de" <<EOF
instance-id: debian-de
local-hostname: debian
EOF

    cat >"$VM_DIR/cloud-init/user-data-de" <<EOF
#cloud-config
growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true

write_files:
  - path: /etc/apt/sources.list.d/debian.sources
    permissions: '0644'
    content: |
      Types: deb
      URIs: https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT/
      Suites: trixie
      Components: main
      Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

      Types: deb
      URIs: https://snapshot.debian.org/archive/debian-security/$DEBIAN_SNAPSHOT/
      Suites: trixie-security
      Components: main
      Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
  - path: /etc/apt/apt.conf.d/99snapshot
    permissions: '0644'
    content: |
      Acquire::Check-Valid-Until "false";
  - path: /etc/lightdm/lightdm.conf.d/50-dementia-autologin.conf
    permissions: '0644'
    content: |
      [LightDM]
      logind-check-graphical=false

      [Seat:*]
      autologin-user=user
      autologin-user-timeout=0
      user-session=xfce

runcmd:
  - [sh, -c, 'export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y --no-install-recommends xserver-xorg xfce4 xfce4-terminal mousepad lightdm lightdm-gtk-greeter firefox-esr chromium dbus-x11 desktop-base fonts-dejavu-core && apt-get clean && rm -rf /var/lib/apt/lists/*']
  - [systemctl, set-default, graphical.target]
  - [systemctl, enable, lightdm.service]
  - [sh, -c, 'install -d -o user -g user /home/user/Desktop /home/user/.config/xfce4/xfconf/xfce-perchannel-xml && if test -r /etc/xdg/xfce4/panel/default.xml; then cp /etc/xdg/xfce4/panel/default.xml /home/user/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml; fi && ln -sfn /mnt/modules/README.md /home/user/Desktop/README.md && cp /usr/share/applications/xfce4-terminal.desktop /home/user/Desktop/Terminal.desktop && cp /usr/share/applications/firefox-esr.desktop /home/user/Desktop/Firefox.desktop && cp /usr/share/applications/chromium.desktop /home/user/Desktop/Chromium.desktop && chmod 0755 /home/user/Desktop/Terminal.desktop /home/user/Desktop/Firefox.desktop && chown -R user:user /home/user/Desktop /home/user/.config']
  - [sh, -c, 'test -x /usr/bin/startxfce4 && test -x /usr/bin/firefox-esr && test -x /usr/bin/chromium && test "\$(systemctl get-default)" = graphical.target && systemctl is-enabled --quiet lightdm.service && touch /var/lib/dementia-linux-graphical-ready']

power_state:
  delay: now
  mode: poweroff
  message: Graphical laboratory template prepared
  condition: test -f /var/lib/dementia-linux-graphical-ready
EOF

    xorriso \
        -as mkisofs \
        -quiet \
        -volid cidata \
        -joliet \
        -rock \
        -output "$DE_SEED.tmp" \
        -graft-points \
        "meta-data=$VM_DIR/cloud-init/meta-data-de" \
        "user-data=$VM_DIR/cloud-init/user-data-de"
    mv "$DE_SEED.tmp" "$DE_SEED"

    if [[ ! -f "$GRAPHICAL_TEMPLATE" || ! -f "$GRAPHICAL_READY" ]]; then
        rm -f -- "$GRAPHICAL_TEMPLATE" "$GRAPHICAL_READY"
        (
            cd "$VM_DIR/templates"
            qemu-img create -q -f qcow2 -F qcow2 -b text.qcow2 graphical.qcow2 "$DE_DISK_SIZE"
        )

        log "Booting XFCE profile provisioning"
        if ! timeout --signal=TERM "${DE_PROVISION_TIMEOUT:-30m}" \
            qemu-system-x86_64 \
                -name debian-de-provision \
                -machine q35,accel=tcg \
                -cpu max \
                -m "${DE_PROVISION_MEMORY:-4G}" \
                -smp "${DE_PROVISION_CPUS:-4}" \
                -drive "file=$GRAPHICAL_TEMPLATE,if=virtio,format=qcow2" \
                -drive "file=$DE_SEED,if=virtio,format=raw,media=cdrom,readonly=on" \
                -drive "file=$WORKSPACE/out/modules.iso,if=virtio,format=raw,media=cdrom,readonly=on" \
                -display none \
                -serial "file:$DE_PROVISION_LOG" \
                -monitor none \
                -netdev user,id=net0 \
                -device virtio-net-pci,netdev=net0 \
                -no-reboot; then
            tail -n 150 "$DE_PROVISION_LOG" >&2 || true
            rm -f -- "$GRAPHICAL_TEMPLATE"
            printf 'Graphical template provisioning failed; discarded partial template.\n' >&2
            exit 1
        fi

        qemu-img check -q "$GRAPHICAL_TEMPLATE"
        : >"$GRAPHICAL_READY"
    else
        log "Using sealed XFCE profile: $GRAPHICAL_TEMPLATE"
        qemu-img check -q "$GRAPHICAL_TEMPLATE"
    fi

    chmod 0444 "$GRAPHICAL_TEMPLATE" "$GRAPHICAL_READY"
    chown -R "$HOST_UID:$HOST_GID" "$VM_DIR"

    log "Prepared graphical profile:"
    log "  parent template: $TEXT_TEMPLATE"
    log "  XFCE template:   $GRAPHICAL_TEMPLATE"
    log "  virtual size:    $DE_DISK_SIZE"
    log "  package snapshot: $DEBIAN_SNAPSHOT"
    log "  provision log:   $DE_PROVISION_LOG"
}

case "${1:-prepare}" in
    prepare) prepare ;;
    prepare-de) prepare_de ;;
    *)
        printf 'Usage: %s {prepare|prepare-de}\n' "$0" >&2
        exit 2
        ;;
esac
