#!/bin/sh
# Lets a computer have the Kindle's drive while KOReader is away, then gives it back.
#
# Run by KOReader's launcher from /var/tmp after KOReader exits with code 86 (see
# kindleusb.lua). KOReader froze volumd, the system's storage daemon; this thaws it so it
# exports the drive as it would under the stock interface, waits until the computer
# ejects it or the cable is pulled, and freezes it again before KOReader comes back.
# Nothing here may touch /mnt/us between the thaw and the remount.

FBINK=/var/tmp/fbink
GADGET=/sys/devices/platform/fsl-usb2-udc/gadget
WAIT_FOR_COMPUTER=45   # seconds for the computer to take the drive before giving up
WAIT_FOR_REMOUNT=90    # seconds for the drive to come back (it is checked first)

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

# Two lines in the middle of a cleared screen.
show() {
    [ -x "$FBINK" ] || return 0
    "$FBINK" -q -c -f -m -M -S 3 "$1" 2>/dev/null
    [ -n "${2:-}" ] && "$FBINK" -q -m -y -8 "$2" 2>/dev/null
    return 0
}

connected() { [ "$(cat "$GADGET/connected" 2>/dev/null)" = "1" ]; }
# volumd names the partition here for as long as the computer has it.
exported() { [ -n "$(cat "$GADGET/gadget-lun0/file" 2>/dev/null)" ]; }
back() { grep -q ' /mnt/base-us ' /proc/mounts && [ -f /mnt/us/koreader/reader.lua ]; }

log "usb mode: start (computer connected: $(cat "$GADGET/connected" 2>/dev/null))"
show "USB" "Connecting to the computer..."
killall -CONT volumd

waited=0
while ! exported && [ "$waited" -lt "$WAIT_FOR_COMPUTER" ]; do
    sleep 1
    waited=$((waited + 1))
    # volumd may have missed the plug while frozen: ask for it once more, halfway.
    if [ "$waited" -eq 20 ] && connected; then
        show "USB" "Unplug the cable and plug it in again"
    fi
done

if exported; then
    log "usb mode: drive exported after ${waited}s"
    show "USB" "Eject or unplug to return to your books"
    while exported; do sleep 1; done
    log "usb mode: drive released"
    show "USB" "Returning..."
else
    log "usb mode: no computer took the drive in ${waited}s"
    show "USB" "No computer found. Returning..."
fi

waited=0
while ! back && [ "$waited" -lt "$WAIT_FOR_REMOUNT" ]; do
    sleep 1
    waited=$((waited + 1))
done
back || log "usb mode: drive not back after ${waited}s"
# Let the remount settle before volumd is frozen in the middle of it.
sleep 2
killall -STOP volumd
log "usb mode: done"
