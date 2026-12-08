#!/bin/bash
set -euo pipefail

# Configure the incus-spawn base system.
#
# Runs inside the target filesystem — either via chroot (container build)
# or directly in a kickstart %post (VM build). Assumes packages are already
# installed; this script only does post-install configuration.

echo "Creating agentuser..."
useradd -m -u 1000 -G systemd-journal agentuser
chown -R agentuser:agentuser /home/agentuser
mkdir -p /home/agentuser/inbox
chown agentuser:agentuser /home/agentuser/inbox
echo 'agentuser ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/agentuser

echo "Masking systemd services..."
systemctl mask \
    systemd-homed.service \
    systemd-pcrlock-file-system.service \
    systemd-pcrlock-firmware-code.service \
    systemd-pcrlock-firmware-config.service \
    systemd-pcrlock-machine-id.service \
    systemd-pcrlock-make-policy.service \
    systemd-pcrlock-secureboot-authority.service \
    systemd-pcrlock-secureboot-policy.service \
    systemd-tpm2-clear.service \
    systemd-time-wait-sync.service \
    systemd-timesyncd.service \
    systemd-boot-update.service \
    systemd-boot-check-no-failures.service \
    systemd-boot-clear-sysfail.service \
    systemd-sysupdate.timer \
    systemd-sysupdate-reboot.timer \
    systemd-sysupdate-update.timer \
    unbound-anchor.timer \
    fstrim.timer \
    selinux-autorelabel-mark.service \
    systemd-firstboot.service \
    systemd-homed-firstboot.service \
    dnf-makecache.timer
# dnf-makecache.timer refreshes package metadata in the background about an hour
# after boot, through the proxy, for a box that may never run dnf; dnf refreshes
# what it needs when it does run (Sanne/incus-spawn#1238).

# Pin SELinux off. These images deliberately ship without an SELinux policy (the
# stock Incus Fedora image has none), so nothing on the filesystem is ever labelled.
# A policy can still arrive later as a transitive dependency of a package a template
# installs -- `perl` pulls in selinux-policy-targeted, which writes
# /etc/selinux/config with SELINUX=enforcing. In a container that file is inert, but
# a VM then boots enforcing over a completely unlabelled root: the incus-agent lands
# in init_t, is denied `listen` on its vsock_socket, and never starts, so the VM is
# unreachable and `isx shell` just times out. Creating the file here wins, but only
# narrowly: selinux-policy does own this path, as %config(noreplace) %ghost, so rpm
# itself never writes it; its %post writes the enforcing default only when
# `[ ! -s /etc/selinux/config ]`. The file must therefore exist and never be empty --
# truncating it would let the next policy install reset it to enforcing.
# Relabelling is NOT an alternative fix: even with every context restored, the
# targeted policy has no rule letting the agent listen on vsock.
# See Sanne/incus-spawn#842.
mkdir -p /etc/selinux
cat > /etc/selinux/config << 'SELINUXEOF'
# incus-spawn: these images ship without a labelled filesystem, so SELinux must
# stay off even if a package install later pulls in an SELinux policy.
SELINUX=disabled
SELINUXTYPE=targeted
SELINUXEOF

# Let ordinary users ping. Fedora's ping has no cap_net_raw and relies on
# unprivileged ICMP sockets, which 50-default.conf opens with
# `-net.ipv4.ping_group_range = 0 2147483647`. In an unprivileged container the
# kernel accepts only a range whose first and last GIDs are mapped, and isx maps
# 165536 IDs, so that write fails silently and the kernel's default `1 0` (read
# as `65534 65534` in a container) stays, which admits no group. `0 65535`
# covers every user and group Fedora creates and leaves a margin below the map.
# No `-` prefix: if the map ever shrinks below it, systemd-sysctl fails and the
# instance shows degraded rather than ping breaking silently. A VM accepts it too.
# See Sanne/incus-spawn#2845.
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/60-isx-ping.conf << 'PINGEOF'
# incus-spawn: let ordinary users open ICMP echo sockets (Sanne/incus-spawn#2845).
net.ipv4.ping_group_range = 0 65535
PINGEOF

# Mask static device node permissions — in unprivileged containers, /dev/net/tun
# and /dev/fuse are injected by Incus (host-managed) and can't be fchmod'd from
# inside the user namespace.
mkdir -p /etc/tmpfiles.d
printf '# Container override: skip static device node permissions.\n# Host-injected device nodes cannot be fchmod'"'"'d inside the user namespace.\n' \
  > /etc/tmpfiles.d/static-nodes-permissions.conf

# Patch nsswitch.conf: remove mDNS resolve entry so .local domains use dnsmasq.
sed -i 's/resolve \[!UNAVAIL=return\] //' /etc/nsswitch.conf
rm -f /etc/resolv.conf

echo "Enabling systemd-networkd..."
mkdir -p /etc/systemd/network
systemctl enable systemd-networkd

echo "Installing network watchdog..."
mkdir -p /etc/systemd/system
cat > /usr/local/bin/isx-network-watchdog << 'WDEOF'
#!/bin/bash
NETWORK_FILE=/etc/systemd/network/10-eth0.network
[ -r "$NETWORK_FILE" ] || exit 0

EXPECTED_IP=
GATEWAY=
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        Address=*)
            if [ -z "$EXPECTED_IP" ]; then
                EXPECTED_IP=${line#Address=}
                EXPECTED_IP=${EXPECTED_IP%%/*}
            fi
            ;;
        Gateway=*)
            if [ -z "$GATEWAY" ]; then
                GATEWAY=${line#Gateway=}
            fi
            ;;
    esac
    [ -n "$EXPECTED_IP" ] && [ -n "$GATEWAY" ] && break
done < "$NETWORK_FILE"

[ -z "$EXPECTED_IP" ] || [ -z "$GATEWAY" ] && exit 0

# Look on every link, not by name: a container's NIC is eth0, but a VM's keeps its
# predictable name (enp5s0), and isx matches the VM's .network file by MAC instead.
# `to <address>` matches that exact address. Only ip does the matching: the container
# image has no awk, and an empty read would restart networkd on every run.
if [ -z "$(ip -4 -o addr show to "$EXPECTED_IP" 2>/dev/null)" ]; then
    # A guest with no link but lo has no NIC to put the address on: an airgapped branch
    # of an instance, whose disk still holds its source's static file. Restarting
    # networkd cannot help it. Asked only here, so a healthy guest runs no extra ip.
    NIC=
    while IFS= read -r line; do
        name=${line#*: }
        name=${name%%:*}
        name=${name%%@*}
        if [ -n "$name" ] && [ "$name" != lo ]; then
            NIC=$name
            break
        fi
    done <<< "$(ip -o link show 2>/dev/null)"
    [ -n "$NIC" ] || exit 0
    CURRENT=$(ip -4 -br addr show scope global 2>/dev/null | tr -s ' \n' ' ')
    CURRENT=${CURRENT% }
    logger -t isx-watchdog "IP mismatch: expected=$EXPECTED_IP current=$CURRENT, restarting networkd"
    systemctl restart systemd-networkd
    exit 0
fi

if ! ping -c1 -W2 "$GATEWAY" >/dev/null 2>&1; then
    logger -t isx-watchdog "Gateway $GATEWAY unreachable, restarting networkd"
    systemctl restart systemd-networkd
fi
WDEOF
chmod +x /usr/local/bin/isx-network-watchdog

cat > /etc/systemd/system/isx-network-watchdog.service << 'SVCEOF'
[Unit]
Description=incus-spawn network connectivity watchdog
After=systemd-networkd.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/isx-network-watchdog
SVCEOF

cat > /etc/systemd/system/isx-network-watchdog.timer << 'TMREOF'
[Unit]
Description=incus-spawn network watchdog timer

[Timer]
OnBootSec=10s
OnUnitActiveSec=30s

[Install]
WantedBy=timers.target
TMREOF
systemctl enable isx-network-watchdog.timer

cat >> /home/agentuser/.bashrc << 'BASHEOF'
PROMPT_COMMAND="printf '\033]0;isx:%s\007' \"${HOSTNAME}\""
if [ -f /usr/share/bash-completion/bash_completion ]; then
  . /usr/share/bash-completion/bash_completion
fi
BASHEOF
chown agentuser:agentuser /home/agentuser/.bashrc

echo "Stripping non-essential files..."
find /usr/share/doc /usr/share/man /usr/share/info -type f -delete 2>/dev/null || true
rm -rf /usr/share/licenses /usr/share/groff
# tar's message translations are four fifths of what it adds, and an English
# system never reads them. Only tar, the base set's newest package, is trimmed
# this way; other packages keep theirs (Sanne/incus-spawn#3038). rpm still owns
# these files, so a later dnf upgrade or reinstall of tar puts them back.
rm -f /usr/share/locale/*/LC_MESSAGES/tar.mo

echo "Cleaning caches..."
dnf clean all 2>/dev/null || true
rm -rf /var/cache/libdnf5 /tmp/* /var/tmp/*
rm -rf /var/log/*
