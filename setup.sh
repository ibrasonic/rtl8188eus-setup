#!/usr/bin/env bash

set -Eeuo pipefail

trap 'printf "Setup failed at line %s.\n" "$LINENO" >&2' ERR

if [[ ! -r /etc/os-release ]]; then
	printf 'Cannot identify this Linux distribution.\n' >&2
	exit 1
fi

# shellcheck source=/dev/null
source /etc/os-release
if [[ "${ID:-}" != "kali" ]]; then
	printf 'This script supports Kali Linux only; detected: %s.\n' "${PRETTY_NAME:-unknown}" >&2
	exit 1
fi

adapter_found=false
for device_path in /sys/bus/usb/devices/*; do
	if [[ -r "$device_path/idVendor" && -r "$device_path/idProduct" ]] &&
		[[ "$(< "$device_path/idVendor")" == "2357" ]] &&
		[[ "$(< "$device_path/idProduct")" == "010c" ]]; then
		adapter_found=true
		break
	fi
done

if [[ "$adapter_found" != true ]]; then
	printf 'TP-Link TL-WN722N v2/v3 (USB ID 2357:010c) was not detected.\n' >&2
	printf 'Connect the adapter to the Kali guest in VMware, then run this script again.\n' >&2
	exit 1
fi

if (( EUID != 0 )); then
	exec sudo -- bash "$(readlink -f "$0")" "$@"
fi

printf 'Installing the current Kali kernel, headers, and RTL8188EUS driver...\n'
apt update
DEBIAN_FRONTEND=noninteractive apt install -y \
	build-essential \
	dkms \
	ethtool \
	initramfs-tools \
	iw \
	linux-headers-amd64 \
	linux-image-amd64 \
	realtek-rtl8188eus-dkms

target_kernel=$(basename "$(readlink -f /vmlinuz)")
target_kernel=${target_kernel#vmlinuz-}
if [[ -z "$target_kernel" || ! -d "/lib/modules/$target_kernel" ]]; then
	printf 'Could not identify the newly installed kernel.\n' >&2
	exit 1
fi

if ! modinfo -k "$target_kernel" 8188eu >/dev/null; then
	printf 'The 8188eu driver was not built for kernel %s.\n' "$target_kernel" >&2
	printf 'Review "dkms status" and the DKMS build log before rebooting.\n' >&2
	exit 1
fi

modules_file=/etc/initramfs-tools/modules
for module in mptbase mptscsih mptspi sd_mod; do
	if ! grep -qxF "$module" "$modules_file"; then
		printf '%s\n' "$module" >> "$modules_file"
	fi
done

printf '%s\n' 'blacklist rtl8xxxu' > /etc/modprobe.d/rtl8xxxu-blacklist.conf

printf 'Building boot images for installed kernels...\n'
update-initramfs -u -k all

initrd="/boot/initrd.img-$target_kernel"
if [[ ! -r "$initrd" ]]; then
	printf 'Boot image not found: %s\n' "$initrd" >&2
	exit 1
fi

initrd_contents=$(lsinitramfs "$initrd")
for module in mptbase mptscsih mptspi sd_mod; do
	if ! grep -q "/$module\\.ko" <<< "$initrd_contents"; then
		printf 'VMware storage module %s is missing from %s.\n' "$module" "$initrd" >&2
		exit 1
	fi
done

printf '\nSetup completed successfully for kernel %s.\n' "$target_kernel"
printf 'Reboot Kali, reconnect the USB adapter to VMware, and verify with:\n\n'
printf '  ethtool -i wlan0\n'
printf "  iw list | sed -n '/Supported interface modes:/,/Band/p'\n\n"
printf 'Expected driver: 8188eu\n'
printf 'Expected modes include: managed, AP, and monitor\n'
