#!/bin/sh
# Stops the Amazon services that have nothing to do while KOReader runs with the Kindle's
# own interface stopped, and starts them again when KOReader's launcher is gone.
#
#   kindlequiet.sh <pid of KOReader's launcher> <job> [<job>…]
#
# Run from /var/tmp (see kindleusb.lua). KOReader's launcher stops these itself when the
# interface is left running; with it stopped it leaves them, and one of them (tmd, which
# talks to the stopped interface) has been found using the whole processor for hours.
# The waiting half of this must not sit on /mnt/us: a computer may be given the drive.

LAUNCHER=$1
shift
PIDFILE=/var/tmp/bindery-quiet.pid

for job in "$@"; do
    stop "$job" >/dev/null 2>&1
done

# One waiter is enough, however often KOReader restarts under the same launcher.
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    exit 0
fi

cd /
(
    while kill -0 "$LAUNCHER" 2>/dev/null; do sleep 30; done
    for job in "$@"; do
        start "$job" >/dev/null 2>&1
    done
    rm -f "$PIDFILE"
) >/dev/null 2>&1 &
echo $! > "$PIDFILE"
