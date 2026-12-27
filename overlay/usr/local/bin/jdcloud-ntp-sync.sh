#!/bin/sh
# Trigger an immediate chrony burst and wait for the clock to be stepped/synced.
# Started on PPPoE ip-up (and by the 30-minute fallback timer).
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

chronyc onoffline >/dev/null 2>&1 || true

i=0
while [ "$i" -lt 80 ]; do
    # Re-burst every 2 seconds in case the first packets go out before the route settles.
    if [ $((i % 4)) -eq 0 ]; then
        chronyc burst 4/4 >/dev/null 2>&1 || true
    fi
    leap=$(chronyc tracking 2>/dev/null | awk -F: '/^Leap status/ {gsub(/^[ \t]+/, "", $2); print $2}')
    if [ "$leap" = "Normal" ]; then
        exit 0
    fi
    sleep 0.5
    i=$((i + 1))
done
exit 0
