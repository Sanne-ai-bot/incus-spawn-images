#!/bin/bash
set -euo pipefail

# Bootstrap the base image's root filesystem: the packages in base-packages.txt
# plus any given, installed with dnf --installroot, then configured by
# configure-base.sh in a chroot. build.sh (container) and build-vm-scratch.sh
# (VM) both start from it, so their roots differ only by what each adds.
#
# Usage: bootstrap-rootfs.sh <release> <rootfs> [extra-package...]
# Runs as root in a Fedora container of that release.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RELEASE="${1:?Usage: $0 <release> <rootfs> [extra-package...]}"
ROOTFS="${2:?Usage: $0 <release> <rootfs> [extra-package...]}"
shift 2

# Install the English message translations only, image-wide (Sanne/incus-spawn-images#63).
# The image carries rpm's %_install_langs in the file Fedora's own container image
# uses, so a template's later `dnf install` skips every other language, as the
# bootstrap does: tens of MB for a typical template. A person who sets another
# language in a box sees English messages; deleting the file and reinstalling a
# package brings its translations back.
# `dnf --installroot --use-host-config` reads rpm's macros from the build host, never
# from the root, and the fedora container sets the same value; HOME's .rpmmacros makes
# the bootstrap say it itself rather than depend on the container it runs in.
INSTALL_LANGS='%_install_langs en_US'
mkdir -p "${ROOTFS}/etc/rpm"
echo "${INSTALL_LANGS}" > "${ROOTFS}/etc/rpm/macros.image-language-conf"
RPM_HOME=$(mktemp -d)
trap 'rm -rf "${RPM_HOME}"' EXIT
echo "${INSTALL_LANGS}" > "${RPM_HOME}/.rpmmacros"

echo "Bootstrapping rootfs..."
mapfile -t PACKAGES < <(grep -Ev '^[[:space:]]*(#|$)' "${SCRIPT_DIR}/base-packages.txt")
HOME="${RPM_HOME}" dnf --use-host-config \
    --installroot="${ROOTFS}" \
    --releasever="${RELEASE}" \
    --setopt=install_weak_deps=False \
    --setopt=keepcache=False \
    --setopt=tsflags=nodocs \
    --exclude='kernel*' \
    -y install \
    "${PACKAGES[@]}" "$@"

# Remove bloat packages that ship in the base but aren't needed
echo "Removing unnecessary packages..."
dnf --use-host-config --installroot="${ROOTFS}" -y remove \
    glibc-all-langpacks geolite2-city geolite2-country 2>/dev/null || true

# Run shared base configuration inside the rootfs
echo "Configuring base system..."
cp "${SCRIPT_DIR}/configure-base.sh" "${ROOTFS}/tmp/configure-base.sh"
chroot "${ROOTFS}" bash /tmp/configure-base.sh
rm -f "${ROOTFS}/tmp/configure-base.sh"
