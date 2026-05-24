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

discover_scanner(){
	echo "Searching for scanner..."
	# Bound scanimage -L too: enumeration can stall on a half-dead bus.
	SCANNER_DEVICE=$(timeout 30 scanimage -L 2>/dev/null | grep -oP "canon_dr:[^']+")
	if [ -n "$SCANNER_DEVICE" ]; then
		echo "Found scanner: $SCANNER_DEVICE"
		return 0
	fi
	echo "No scanner found"
	return 1
}

# Block until the scanner is both plugged in and addressable by SANE, pinging
# the watchdog while we wait so systemd doesn't kill and restart the service.
wait_for_scanner(){
	SCANNER_DEVICE=""
	until scanner_connected && discover_scanner; do
		echo "Waiting for scanner to (re)connect..."
		/bin/systemd-notify WATCHDOG=1
		sleep 5
	done
}

poll_scanner(){
	echo "Papers, please!"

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
		--resolution=300 2>&1 &
	local pid=$!
	local waited=0

	while kill -0 "$pid" 2>/dev/null; do
		if ! scanner_connected; then
			echo "Scanner vanished mid-scan, aborting..."
			kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			return 124
		fi
		if [ "$waited" -ge "$SCAN_MAX_SECONDS" ]; then
			echo "Scan stuck for ${SCAN_MAX_SECONDS}s, aborting..."
			kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			return 124
		fi
		/bin/systemd-notify WATCHDOG=1
		sleep "$POLL_INTERVAL"
		waited=$((waited + POLL_INTERVAL))
	done

	wait "$pid"
	return $?
}

process_pages(){
	echo "Processing scanned pages for $1"
	pages=($(ls -v "$1"_*.png))
	sheet=1

	for ((i=0; i<${#pages[@]}; i+=2)); do
		front="${pages[$i]}"
		back="${pages[$i+1]}"

		echo "Sheet $sheet: compressing $front $back"
		convert -strip -interlace Plane -sampling-factor 4:2:0 -colorspace Gray -quality 85% "$front" "${front%.*}.jpg" &
		if [ -n "$back" ]; then
			convert -strip -interlace Plane -sampling-factor 4:2:0 -colorspace Gray -quality 85% "$back" "${back%.*}.jpg" &
		fi
		wait

		pdfname="${1}_sheet${sheet}.pdf"
		echo "Creating PDF $pdfname"
		if [ -n "$back" ]; then
			convert "${front%.*}.jpg" "${back%.*}.jpg" "$pdfname"
		else
			convert "${front%.*}.jpg" "$pdfname"
		fi

		sheet=$((sheet + 1))
	done

	rm -f "$1"_*.png "$1"_*.jpg
}

# Wait for the scanner before the first scan.
wait_for_scanner

while true; do
	# If the scanner has been switched off / closed / unplugged, don't poke a
	# dead device handle (that is what used to hang the service). Wait for it.
	if ! scanner_connected; then
		echo "Scanner disconnected, waiting for reconnect..."
		wait_for_scanner
	fi

	name=$(date "+%F-%H-%M-%S")

	poll_scanner "$name"
	rc=$?

	if ls "$name"_*.png 1> /dev/null 2>&1; then
		echo "There was a scan! :D"
		(process_pages "$name") &
	fi

	case "$rc" in
		0)
			# Pages scanned successfully.
			;;
		7)
			# ADF empty: normal idle state, nothing to do.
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
