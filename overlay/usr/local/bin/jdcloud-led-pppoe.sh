#!/bin/sh
# PPPoE status LEDs: green = connected, red = disconnected/dial failed, blue off
GREEN=/sys/class/leds/green:status
RED=/sys/class/leds/red:status
BLUE=/sys/class/leds/blue:status

led_set() {
    [ -d "$1" ] || return 0
    [ -w "$1/trigger" ] && echo none > "$1/trigger" 2>/dev/null || true
    [ -w "$1/brightness" ] && echo "$2" > "$1/brightness" 2>/dev/null || true
}

set_green() {
    led_set "$BLUE" 0
    led_set "$RED" 0
    led_set "$GREEN" 1
}

set_red() {
    led_set "$BLUE" 0
    led_set "$GREEN" 0
    led_set "$RED" 1
}

case "$1" in
    green|up|connected) set_green ;;
    red|down|fail|failed) set_red ;;
    auto|boot|"")
        if ip -4 -o addr show dev pppoe-wan 2>/dev/null | grep -q "inet "; then
            set_green
        else
            set_red
        fi
        ;;
    *) set_red ;;
esac
