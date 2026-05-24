#!/bin/bash

datafolder="{{ datafolder }}"
{% raw %}
mkdir -p "$datafolder"
cd "$datafolder"

SCANNER_DEVICE=""

/bin/systemd-notify --ready

discover_scanner(){
	echo "Searching for scanner..."
	SCANNER_DEVICE=$(scanimage -L 2>/dev/null | grep -oP "canon_dr:[^']+")
	if [ -n "$SCANNER_DEVICE" ]; then
		echo "Found scanner: $SCANNER_DEVICE"
		return 0
	else
		echo "No scanner found"
		return 1
	fi
}

poll_scanner(){
	echo "Papers, please!"

	scanimage -d "$SCANNER_DEVICE" \
		--source "ADF Duplex" \
		--batch="$datafolder/${1}_%d.png" \
		--format=png \
		--swdeskew=yes \
		--rollerdeskew=yes \
		--page-height 500 \
		--resolution=300 2>&1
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

# Initial scanner discovery
while ! discover_scanner; do
	echo "Waiting for scanner to appear..."
	sleep 5
done

while true; do
	name=$(date "+%F-%H-%M-%S")

	poll_scanner "$name"
	rc=$?

	if ls "$name"_*.png 1> /dev/null 2>&1; then
		echo "There was a scan! :D"
		(process_pages "$name") &
	fi

	# If scan failed with anything other than "no documents" (rc=7) or success (rc=0),
	# the scanner likely disconnected — try to re-discover it
	if [ $rc -ne 0 ] && [ $rc -ne 7 ]; then
		echo "Scanner error (exit code $rc), attempting recovery..."
		sleep 3
		if ! discover_scanner; then
			echo "Scanner not found, waiting for reconnect..."
			while ! discover_scanner; do
				sleep 5
				/bin/systemd-notify WATCHDOG=1
			done
		fi
	fi

	# call watchdog
	/bin/systemd-notify WATCHDOG=1

done
{% endraw %}