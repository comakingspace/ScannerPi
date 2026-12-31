#!/bin/bash

datafolder="{{ datafolder }}"
{% raw %}
mkdir -p "$datafolder"
cd "$datafolder"

SCANNER_DEVICE=""
# Canon Electronics USB vendor id. Used for a dependency-free presence check
# via sysfs, so we don't require lsusb/usbutils on the Pi.
SCANNER_USB_VENDOR="1083"
# How often (seconds) to ping the watchdog / check the USB link during a scan.
POLL_INTERVAL=2
# Hard cap (seconds) on a single scan, as a last-resort backstop against a
# scanimage that is stuck even though the device still appears connected.
SCAN_MAX_SECONDS=300
# Scratch file for scanimage's own output. Kept on tmpfs (/run) so idle polling
# doesn't write to the SD card, and only echoed to the journal on real errors.
SCAN_LOG="$(mktemp -p /run scand-XXXXXX.log 2>/dev/null || mktemp)"
trap 'rm -f "$SCAN_LOG"' EXIT

/bin/systemd-notify --ready

# Is the scanner physically plugged in? Reads sysfs directly (no lsusb needed).
scanner_connected(){
	local f
	for f in /sys/bus/usb/devices/*/idVendor; do
		[ -r "$f" ] || continue
		if [ "$(cat "$f" 2>/dev/null)" = "$SCANNER_USB_VENDOR" ]; then
			return 0
		fi
	done
	return 1
}

# Probe for the SANE device path. Silent; callers log state transitions.
discover_scanner(){
	# Bound scanimage -L too: enumeration can stall on a half-dead bus.
	SCANNER_DEVICE=$(timeout 30 scanimage -L 2>/dev/null | grep -oP "canon_dr:[^']+")
	[ -n "$SCANNER_DEVICE" ]
}

# Block until the scanner is both plugged in and addressable by SANE, pinging
# the watchdog while we wait so systemd doesn't kill and restart the service.
# Logs only the transitions (started waiting / ready), not every poll.
wait_for_scanner(){
	SCANNER_DEVICE=""
	local announced=0
	until scanner_connected && discover_scanner; do
		if [ "$announced" -eq 0 ]; then
			echo "Scanner not available, waiting for it to (re)connect..."
			announced=1
		fi
		/bin/systemd-notify WATCHDOG=1
		sleep 5
	done
	echo "Scanner ready: $SCANNER_DEVICE"
}

poll_scanner(){
	# Run the scan in the background so we stay responsive: while it runs we
	# (a) ping the watchdog so long batches aren't killed, and (b) watch the
	# USB link so a mid-scan disconnect aborts in ~POLL_INTERVAL seconds
	# instead of hanging until the watchdog fires.
	scanimage -d "$SCANNER_DEVICE" \
		--source "ADF Duplex" \
		--batch="$datafolder/${1}_%d.png" \
		--format=png \
		--swdeskew=yes \
		--rollerdeskew=yes \
		--page-height 500 \
		--resolution=300 >"$SCAN_LOG" 2>&1 &
	local pid=$!
	local waited=0
	local rc=0

	while kill -0 "$pid" 2>/dev/null; do
		if ! scanner_connected; then
			echo "Scanner vanished mid-scan, aborting..."
			kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			rc=124
			break
		fi
		if [ "$waited" -ge "$SCAN_MAX_SECONDS" ]; then
			echo "Scan stuck for ${SCAN_MAX_SECONDS}s, aborting..."
			kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			rc=124
			break
		fi
		/bin/systemd-notify WATCHDOG=1
		sleep "$POLL_INTERVAL"
		waited=$((waited + POLL_INTERVAL))
	done

	if [ "$rc" -eq 0 ]; then
		wait "$pid"
		rc=$?
	fi

	# Surface scanimage's own output only when something actually went wrong;
	# rc=7 ("feeder out of documents") is the normal idle case, so stay quiet.
	if [ "$rc" -ne 0 ] && [ "$rc" -ne 7 ]; then
		cat "$SCAN_LOG"
	fi
	return "$rc"
}

process_pages(){
	echo "Processing scanned pages for $1"
	pages=($(ls -v "$1"_*.png))
	sheet=1

	for ((i=0; i<${#pages[@]}; i+=2)); do
		# One or two PNGs: the back is missing if the page count is odd.
		local pngs=("${pages[@]:i:2}")
		local pdfname="${1}_sheet${sheet}.pdf"

		# Only delete the scans once their PDF is safely written.
		if create_pdf "$pdfname" "${pngs[@]}"; then
			rm -f "${pngs[@]}"
		else
			echo "Failed to create $pdfname, keeping ${pngs[*]}"
			rm -f "$pdfname.part"
		fi

		sheet=$((sheet + 1))
	done
}

# Usage: create_pdf <pdf> <png>...  Returns non-zero on failure.
create_pdf(){
	local pdfname="$1"
	shift

	echo "Creating PDF $pdfname from $*"
	# Write under a temporary name so uploadd never picks up a partial PDF.
	magick "$@" -strip -colorspace Gray -sampling-factor 4:2:0 -compress jpeg -quality 85 \
		"pdf:$pdfname.part" && mv "$pdfname.part" "$pdfname"
}

# Wait for the scanner before the first scan.
wait_for_scanner

while true; do
	# If the scanner has been switched off / closed / unplugged, don't poke a
	# dead device handle (that is what used to hang the service). Wait for it.
	if ! scanner_connected; then
		wait_for_scanner
	fi

	name=$(date "+%F-%H-%M-%S")

	poll_scanner "$name"
	rc=$?

	if ls "$name"_*.png 1> /dev/null 2>&1; then
		echo "Scan detected, processing $name"
		(process_pages "$name") &
	fi

	case "$rc" in
		0)
			# Pages scanned successfully.
			;;
		7)
			# ADF empty: normal idle state, nothing to do (stay quiet).
			;;
		124)
			echo "Scan aborted (scanner gone or stuck), recovering..."
			wait_for_scanner
			;;
		*)
			echo "Scanner error (exit code $rc), recovering..."
			sleep 3
			wait_for_scanner
			;;
	esac

	/bin/systemd-notify WATCHDOG=1
done
{% endraw %}
