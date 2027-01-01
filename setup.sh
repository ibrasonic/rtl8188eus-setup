#!/usr/bin/env bash

# Prepare a TP-Link TL-WN722N v2/v3 (USB ID 2357:010c) for managed,
# monitor, and AP modes on a Kali VMware guest.

# Stop on failed commands, unset variables, and failed pipeline stages so the
# script cannot continue to a misleading success message after an error.
set -Eeuo pipefail

backup_dir=
blacklist_existed=false
configuration_changed=false
apt_log_file=
setup_complete=false
modules_file=/etc/initramfs-tools/modules
blacklist_file=/etc/modprobe.d/rtl8xxxu-blacklist.conf

cleanup_backup() {
	if [[ -n "$apt_log_file" ]]; then
		rm -f -- "$apt_log_file"
	fi
	if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
		rm -f -- "$backup_dir/modules" "$backup_dir/blacklist"
		rmdir -- "$backup_dir"
	fi
}

# Restore only files changed by this script. Rebuilding the initramfs afterward
# makes the restored configuration effective if a later boot-image check fails.
restore_configuration() {
	printf 'Restoring the previous driver and initramfs configuration...\n' >&2
	if ! cp -- "$backup_dir/modules" "$modules_file"; then
		printf 'Could not restore %s; manual recovery is required.\n' "$modules_file" >&2
		return
	fi

	if [[ "$blacklist_existed" == true ]]; then
		if ! cp -- "$backup_dir/blacklist" "$blacklist_file"; then
			printf 'Could not restore %s; manual recovery is required.\n' "$blacklist_file" >&2
			return
		fi
	else
		rm -f -- "$blacklist_file"
	fi

	if update-initramfs -u -k all; then
		printf 'Previous configuration restored successfully.\n' >&2
	else
		printf 'Configuration files were restored, but initramfs rebuilding failed.\n' >&2
		printf 'Run "update-initramfs -u -k all" after resolving the reported error.\n' >&2
	fi
}

on_exit() {
	local status=$?

	trap - ERR EXIT INT TERM
	if (( status != 0 )) && [[ "$configuration_changed" == true && "$setup_complete" != true ]]; then
		restore_configuration
	fi
	cleanup_backup
	exit "$status"
}

report_error() {
	local line=$1
	local status=$2

	printf 'Setup failed at line %s with exit status %s.\n' "$line" "$status" >&2
	exit "$status"
}

# Report unexpected failures, roll back persistent configuration on exit, and
# translate interruption signals into conventional nonzero exit statuses.
trap 'status=$?; report_error "$LINENO" "$status"' ERR
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Print screen-reader-friendly phase progress. Percentages represent completed
# setup stages rather than elapsed time because apt and DKMS duration varies.
progress() {
	printf '\n[%3d%%] %s\n' "$1" "$2"
}

# Kali's mirror redirector can occasionally select a temporarily unavailable
# mirror. Retry the complete apt operation so a later request can use another
# mirror, and prefer IPv4 after the first failure when IPv6 has no route.
apt_with_retries() {
	local attempt
	local -a options

	for attempt in 1 2 3; do
		options=(-o Acquire::Retries=2 -o DPkg::Lock::Timeout=120)
		if (( attempt > 1 )); then
			options+=(-o Acquire::ForceIPv4=true)
		fi

		apt_log_file=$(mktemp)
		if DEBIAN_FRONTEND=noninteractive apt-get "${options[@]}" "$@" 2>&1 | tee "$apt_log_file"; then
			rm -f -- "$apt_log_file"
			apt_log_file=
			return 0
		fi

		if ! grep -qiE 'Failed to fetch|Temporary failure resolving|Network is unreachable|Connection timed out|Could not connect|Cannot initiate the connection|Could not get lock|Unable to acquire the dpkg frontend lock|Hash Sum mismatch|File has unexpected size|404 Not Found' "$apt_log_file"; then
			printf 'Package operation failed with a non-transient error; automatic repair would be unsafe.\n' >&2
			rm -f -- "$apt_log_file"
			apt_log_file=
			return 1
		fi

		rm -f -- "$apt_log_file"
		apt_log_file=
		if (( attempt < 3 )); then
			printf 'A temporary network, mirror, or package-lock error occurred.\n' >&2
			printf 'Retrying in 5 seconds (attempt %d of 3).\n' "$((attempt + 1))" >&2
			sleep 5
		fi
	done

	printf 'Package operation failed after 3 attempts. Check the network or Kali mirror status.\n' >&2
	return 1
}

# The package names and initramfs layout below are specific to Kali Linux.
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

adapter_is_connected() {
	local device_path

	for device_path in /sys/bus/usb/devices/*; do
		if [[ -r "$device_path/idVendor" && -r "$device_path/idProduct" ]] &&
			[[ "$(< "$device_path/idVendor")" == "2357" ]] &&
			[[ "$(< "$device_path/idProduct")" == "010c" ]]; then
			return 0
		fi
	done
	return 1
}

# Read the USB identifiers directly from sysfs before changing the system.
# This confirms that VMware passed the supported adapter to the Kali guest.
if ! adapter_is_connected; then
	printf 'TP-Link TL-WN722N v2/v3 (USB ID 2357:010c) was not detected.\n' >&2
	printf 'Connect the adapter to the Kali guest in VMware, then run this script again.\n' >&2
	exit 1
fi

# Package installation and boot-image changes require administrator access.
# Resolving the script path also supports invocation as "bash setup.sh".
if (( EUID != 0 )); then
	exec sudo -- bash "$(readlink -f "$0")" "$@"
fi

progress 10 'Kali and the RTL8188EUS adapter were detected.'

# Completing an interrupted dpkg configuration is safe and does not remove
# packages. Other dependency repairs are left to the user because they may
# propose unrelated package removals.
if ! dpkg_audit=$(dpkg --audit); then
	printf 'Could not inspect the package database safely.\n' >&2
	exit 1
fi
if [[ -n "$dpkg_audit" ]]; then
	printf 'An interrupted package configuration was detected:\n%s\n' "$dpkg_audit" >&2
	printf 'Completing pending package configuration before continuing...\n' >&2
	if ! DEBIAN_FRONTEND=noninteractive dpkg --configure -a; then
		printf 'Pending package configuration could not be completed safely.\n' >&2
		exit 1
	fi
fi

# Refresh Kali's package indexes, then install the current kernel and matching
# headers. DKMS uses the headers and compiler to build 8188eu for that kernel.
# The remaining tools rebuild boot images and verify the active Wi-Fi driver.
progress 15 'Refreshing Kali package information.'
apt_with_retries update

progress 25 'Installing the kernel, headers, tools, and RTL8188EUS driver.'
apt_with_retries install -y \
	build-essential \
	dkms \
	ethtool \
	initramfs-tools \
	iw \
	linux-headers-amd64 \
	linux-image-amd64 \
	realtek-rtl8188eus-dkms

progress 55 'Required packages were installed.'

# /vmlinuz points to the kernel Kali intends to boot next. Use its version for
# validation instead of assuming that the currently running kernel is newest.
target_kernel=$(basename "$(readlink -f /vmlinuz)")
target_kernel=${target_kernel#vmlinuz-}
if [[ -z "$target_kernel" || ! -d "/lib/modules/$target_kernel" ]]; then
	printf 'Could not identify the newly installed kernel.\n' >&2
	exit 1
fi

progress 60 "Target kernel $target_kernel was identified."

# Confirm that DKMS produced a usable 8188eu module before disabling rtl8xxxu.
# A package can be registered with DKMS without a successful kernel build.
if ! modinfo -k "$target_kernel" 8188eu >/dev/null; then
	printf 'The initial 8188eu build is missing; retrying DKMS for kernel %s.\n' "$target_kernel" >&2
	if ! dkms autoinstall -k "$target_kernel" || ! depmod "$target_kernel"; then
		printf 'DKMS could not build 8188eu safely. Review "dkms status" and its build log.\n' >&2
		exit 1
	fi
	if ! modinfo -k "$target_kernel" 8188eu >/dev/null; then
		printf 'DKMS completed without producing a usable 8188eu module.\n' >&2
		exit 1
	fi
fi

progress 70 'The 8188eu driver build was verified.'

# The adapter may have been disconnected during a long package operation. Stop
# before changing driver selection if VMware no longer presents it to Kali.
if ! adapter_is_connected; then
	printf 'The adapter was disconnected during setup. No driver configuration was changed.\n' >&2
	exit 1
fi

# Back up every persistent file this script is about to change. The EXIT trap
# restores these files and rebuilds initramfs if a later operation fails.
if [[ ! -f "$modules_file" ]]; then
	printf 'Expected initramfs configuration file is missing: %s\n' "$modules_file" >&2
	exit 1
fi
backup_dir=$(mktemp -d /tmp/rtl8188eus-setup.XXXXXX)
cp -- "$modules_file" "$backup_dir/modules"
if [[ -f "$blacklist_file" ]]; then
	cp -- "$blacklist_file" "$backup_dir/blacklist"
	blacklist_existed=true
fi
configuration_changed=true

# The official VMware image may expose its root disk through an LSI Fusion-MPT
# SCSI controller. These modules must be in the early boot image so Linux can
# discover /dev/sda and mount Kali's root filesystem. Add each only once.
for module in mptbase mptscsih mptspi sd_mod; do
	if ! grep -qxF "$module" "$modules_file"; then
		printf '%s\n' "$module" >> "$modules_file"
	fi
done

progress 75 'VMware storage modules were configured.'

# Both rtl8xxxu and 8188eu recognize this adapter. Prevent the generic driver
# from claiming it first because 8188eu exposes the required AP capability.
printf '%s\n' 'blacklist rtl8xxxu' > "$blacklist_file"

progress 80 'The competing rtl8xxxu driver was blacklisted.'

# Rebuild every installed kernel's early boot image to apply both the VMware
# storage modules and the driver blacklist on the next boot.
progress 85 'Building boot images for installed kernels.'
update-initramfs -u -k all

# Verify that the preferred kernel has a readable boot image before rebooting.
initrd="/boot/initrd.img-$target_kernel"
if [[ ! -r "$initrd" ]]; then
	printf 'Boot image not found: %s\n' "$initrd" >&2
	exit 1
fi

# Inspect the generated image rather than assuming update-initramfs included
# every requested storage module. Missing one could cause an initramfs shell.
initrd_contents=$(lsinitramfs "$initrd")
for module in mptbase mptscsih mptspi sd_mod; do
	if ! grep -q "/$module\\.ko" <<< "$initrd_contents"; then
		printf 'VMware storage module %s is missing from %s.\n' "$module" "$initrd" >&2
		exit 1
	fi
done

progress 95 'The boot image and VMware storage modules were verified.'
setup_complete=true

# Do not reboot automatically: the learner may have unsaved work or be using
# SSH or a screen reader. Print the exact post-reboot verification commands.
progress 100 "Setup completed successfully for kernel $target_kernel."
printf 'Reboot Kali, reconnect the USB adapter to VMware, and verify with:\n\n'
printf '  ethtool -i wlan0\n'
printf "  iw list | sed -n '/Supported interface modes:/,/Band/p'\n\n"
printf 'Expected driver: 8188eu\n'
printf 'Expected modes include: managed, AP, and monitor\n'
