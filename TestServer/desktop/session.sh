#!/bin/sh
# Runs inside X. Commands arrive on the second serial port, one per line; the answer ends with a
# line that holds only a dot.
xsetroot -solid '#205080'
openbox &
spice-vdagent -d
/monitors.sh &
xterm -geometry 80x24+40+40 &
exec < /dev/ttyS1 > /dev/ttyS1 2>&1
stty raw -echo
echo "desktop ready" > /dev/ttyS0
while read -r line; do
    eval "$line"
    # After a change of resolution the agent leaves the last X events unread until another comes. A
    # real desktop always has some; here the selection of the mouse gives one.
    echo | xclip -selection primary
    printf '\n.\n'
done
