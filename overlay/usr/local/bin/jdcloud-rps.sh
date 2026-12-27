#!/bin/sh
# Enable 4-core RPS packet steering on the given interface
for f in /sys/class/net/$1/queues/rx-*/rps_cpus; do
    [ -w "$f" ] && echo f > "$f"
done
