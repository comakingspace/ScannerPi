#!/bin/bash

datafolder="{{ datafolder }}"
url="{{ cloud_url }}"
user="{{ cloud_user }}"
pass="{{ cloud_pass }}"
# disable return on empty for loop
shopt -s nullglob

/bin/systemd-notify --ready

while true; do
for f in "$datafolder"/*.pdf; do
	fname=$(basename "$f")
	echo "Uploading -> $fname"
	# Public File Drop share: authenticate with the share token as the user and
	# upload to the modern public DAV endpoint (/public.php/dav/files/<token>/).
	curl -u "$user:$pass" -H 'X-Requested-With: XMLHttpRequest' -k --fail \
		-T "$f" "$url/public.php/dav/files/$user/$fname" && rm "$f"
done

/bin/systemd-notify WATCHDOG=1
sleep 60

done