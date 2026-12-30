#!/bin/bash
# Validate that Barrot BR8554 USB Bluetooth adapters are usable at runtime.
set -euo pipefail

STRICT=1

usage() {
	cat <<'EOF'
Usage: validate_barrot_runtime.sh [--no-strict]

Checks the loaded btusb module marker, enumerates Barrot 33fa:0010/0012 USB
devices, maps them to hci adapters, and reports whether each controller is up
with a non-zero Bluetooth address. Counts errors over the last 30 minutes
and shows the last failure for down controllers since registration.

Options:
  --no-strict  Always exit 0 after printing the report.
  -h, --help   Show this help message.
EOF
}

while (($#)); do
	case "$1" in
		--no-strict)
			STRICT=0
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "Unknown argument: $1" >&2
			usage >&2
			exit 1
			;;
	esac
done

status=0
marker_found=0
error_threshold="${BARROT_ERROR_THRESHOLD:-10}"

if ! [[ "${error_threshold}" =~ ^[0-9]+$ ]]; then
	echo "BARROT_ERROR_THRESHOLD must be a non-negative integer." >&2
	exit 2
fi

module_has_marker() {
	local module_path="$1"
	case "${module_path}" in
		*.xz) xz -dc "${module_path}" ;;
		*.gz) gzip -dc "${module_path}" ;;
		*.zst) zstd -dcq "${module_path}" ;;
		*) cat "${module_path}" ;;
	esac | grep -a "Barrot BR8554 init quirks" >/dev/null
}

echo "kernel_release=$(uname -r)"
if modinfo btusb >/dev/null 2>&1; then
	btusb_path="$(modinfo -n btusb)"
	echo "btusb_module=${btusb_path}"
	echo "btusb_vermagic=$(modinfo -F vermagic btusb)"
	if module_has_marker "${btusb_path}"; then
		marker_found=1
		echo "barrot_patch_marker=present"
	else
		echo "barrot_patch_marker=missing"
		status=1
	fi
else
	echo "btusb_module=missing"
	status=1
fi

echo
echo "usb_barrot_devices:"
if command -v lsusb >/dev/null 2>&1; then
	lsusb -d 33fa:0010 || true
	lsusb -d 33fa:0012 || true
else
	echo "  lsusb not found"
fi

find_usb_parent() {
	local path="$1"
	while [ "${path}" != "/" ]; do
		if [ -f "${path}/idVendor" ] && [ -f "${path}/idProduct" ]; then
			printf '%s\n' "${path}"
			return 0
		fi
		path="$(dirname "${path}")"
	done
	return 1
}

echo
echo "barrot_hci_adapters:"
found_hci=0
barrot_hcis=()
declare -A registered_us=()
error_pattern='(command .* timeout|Opcode .* failed|ACL packet for unknown connection handle|Controller not accepting commands)'
for hci_path in /sys/class/bluetooth/hci[0-9]*; do
	[ -e "${hci_path}" ] || continue
	hci="$(basename "${hci_path}")"
	case "${hci}" in
		*:*) continue ;;
	esac
	device_path="$(readlink -f "${hci_path}/device")"
	usb_parent="$(find_usb_parent "${device_path}" || true)"
	[ -n "${usb_parent}" ] || continue

	vendor="$(cat "${usb_parent}/idVendor")"
	product="$(cat "${usb_parent}/idProduct")"
	case "${vendor}:${product}" in
		33fa:0010|33fa:0012) ;;
		*) continue ;;
	esac

	found_hci=1
	barrot_hcis+=("${hci}")
	registered_us[$hci]="$(udevadm info -q property -p "$hci_path" 2>/dev/null |
		sed -n 's/^USEC_INITIALIZED=//p' || true)"
	hciconfig_out="$(hciconfig -a "${hci}" 2>/dev/null || true)"
	address="$(printf '%s\n' "${hciconfig_out}" | sed -n 's/.*BD Address: \([^ ]*\).*/\1/p' | head -1)"
	if [ -z "${address}" ]; then
		address="$(cat "${hci_path}/address" 2>/dev/null || echo unknown)"
	fi
	dev_type="$(cat "${hci_path}/type" 2>/dev/null || echo unknown)"
	flags="$(printf '%s\n' "${hciconfig_out}" | sed -n '/UP RUNNING\|DOWN/p' | head -1 | xargs || true)"
	printf '  %s usb=%s:%s path=%s type=%s address=%s flags="%s"\n' \
		"${hci}" "${vendor}" "${product}" "$(basename "${usb_parent}")" \
		"${dev_type}" "${address}" "${flags}"

	if [[ $address == unknown || $address == 00:00:00:00:00:00 || $flags != *"UP RUNNING"* ]]; then
		status=1
		if [[ ${registered_us[$hci]} =~ ^[0-9]+$ ]]; then
			journalctl -k -o short-monotonic --no-pager --grep "Bluetooth: $hci: $error_pattern" -n 1 |
				awk -F '[][]' -v start="${registered_us[$hci]}" '$2 * 1000000 >= start {print "    last failure: " $0}' || true
		fi
	fi
done

if [ "${found_hci}" -eq 0 ]; then
	echo "  none"
	status=1
fi

echo
echo "recent_barrot_kernel_messages:"
if [ ${#barrot_hcis[@]} -gt 0 ]; then
	journal_pattern="Barrot BR8554"
	for hci in "${barrot_hcis[@]}"; do
		journal_pattern+="|Bluetooth: ${hci}:"
	done
	if ! recent_messages="$(journalctl -k --since "-30 min" --no-pager -o short-monotonic |
		awk -v pattern="$journal_pattern" '$0 ~ pattern')"; then
		echo "Kernel journal unavailable. Error counts are incomplete." >&2
		status=1
	fi
	printf '%s\n' "${recent_messages}" | tail -80
	echo
	echo "barrot_error_counts_30m (failure_threshold=${error_threshold}):"
	for hci in "${barrot_hcis[@]}"; do
		error_count="$(awk -F '[][]' -v start="${registered_us[$hci]}" -v pattern="Bluetooth: $hci: $error_pattern" '
			$2 * 1000000 >= start + 0 && $0 ~ pattern { count++ }
			END { print count + 0 }
		' <<<"$recent_messages")"
		printf '  %s=%s\n' "${hci}" "${error_count}"
		if [ "${error_count}" -gt "${error_threshold}" ]; then
			status=1
		fi
	done
else
	echo "  no Barrot HCI adapters found"
fi

if [ "${marker_found}" -eq 1 ] && [ "${status}" -eq 0 ]; then
	echo
	echo "result=ok"
else
	echo
	echo "result=failed"
fi

if [ "${STRICT}" -eq 1 ]; then
	exit "${status}"
fi
