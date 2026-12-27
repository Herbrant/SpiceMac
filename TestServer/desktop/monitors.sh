#!/bin/sh
# Does what GNOME and KDE do when the virtual graphics card reports other monitors: gives each one
# its preferred resolution, side by side. The agent leaves it to them.
arrange() {
    previous=
    set --
    for output in $(xrandr | awk '$2 == "connected" { print $1 }'); do
        set -- "$@" --output "$output" --preferred ${previous:+--right-of "$previous"}
        previous=$output
    done
    for output in $(xrandr | awk '$2 == "disconnected" { print $1 }'); do
        set -- "$@" --output "$output" --off
    done
    xrandr "$@"
}
udevadm monitor --udev --subsystem-match=drm | while read -r line; do
    case $line in UDEV*) arrange ;; esac
done
