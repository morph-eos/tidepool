#!/usr/bin/env bash
# The WiFi watchdog (modules/wifi.nix runs it every minute; the unit sets WIFI_INTERFACE, WIFI_MINUTES, RUNTIME_DIRECTORY and the PATH).
# One ping to the default gateway of the WiFi interface. A run of WIFI_MINUTES failures in a row (no route at all counts as one) restarts the supplicant and the DHCP client, and the count starts again.
# It never reboots: with the disks encrypted a reboot would wait for the passphrase at the console, which is worse than a link that is down.
set -u
state="$RUNTIME_DIRECTORY/failures"
gw="$(ip -4 route show default dev "$WIFI_INTERFACE" | awk 'NR==1 {for (i=1; i<NF; i++) if ($i == "via") {print $(i+1); exit}}')"
if [ -n "$gw" ] && ping -c 1 -W 3 -I "$WIFI_INTERFACE" "$gw" >/dev/null 2>&1; then
  rm -f "$state"
  exit 0
fi
n=$(( $(cat "$state" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$state"
echo "wifi-watchdog: no answer from the gateway (${gw:-none}) on $WIFI_INTERFACE, $n of $WIFI_MINUTES minutes"
if [ "$n" -ge "$WIFI_MINUTES" ]; then
  echo "wifi-watchdog: restarting wpa_supplicant-$WIFI_INTERFACE and dhcpcd"
  rm -f "$state"
  systemctl restart "wpa_supplicant-$WIFI_INTERFACE.service" dhcpcd.service
fi
