#!/bin/bash
# s0ix-sleeptest.sh: N sleeps of SECONDS each, every one ended by an RTC wake,
# the way the issues ask for a test ("sudo pmset relative wake 240; sudo pmset
# sleepnow"), with a pause after each wake so the kext publishes and the app
# records the sleep before the next one.
#
#   sudo bash s0ix-sleeptest.sh [N] [SECONDS]      default 1 x 240 s
#
# The menu bar app's Tests pane runs this with one administrator prompt.
# Create /tmp/S0ixStandby-test.stop to stop after the current sleep.
set -u

N=${1:-1}
D=${2:-240}
STOP=/tmp/S0ixStandby-test.stop
SETTLE=90

case $N in ''|*[!0-9]*) echo "N must be a number" >&2; exit 2 ;; esac
case $D in ''|*[!0-9]*) echo "SECONDS must be a number" >&2; exit 2 ;; esac
if [ "$N" -lt 1 ] || [ "$N" -gt 10 ]; then echo "N: 1 to 10" >&2; exit 2; fi
if [ "$D" -lt 60 ] || [ "$D" -gt 3600 ]; then echo "SECONDS: 60 to 3600" >&2; exit 2; fi
if [ "$(id -u)" -ne 0 ]; then echo "needs root: sudo bash $0 $N $D" >&2; exit 1; fi

rm -f "$STOP"
i=1
while [ "$i" -le "$N" ]; do
	if [ -e "$STOP" ]; then echo "stopped before sleep $i"; rm -f "$STOP"; exit 4; fi
	echo "sleep $i of $N: ${D} s, RTC wake"
	pmset relative wake "$D" || { echo "pmset relative wake failed" >&2; exit 3; }
	sleep 2
	t0=$(date +%s)
	pmset sleepnow >/dev/null
	# Back once the wall clock has moved past the sleep; if the machine didn't
	# sleep, this waits the same time awake and the app records nothing.
	while [ $(( $(date +%s) - t0 )) -lt $(( D - 5 )) ]; do sleep 5; done
	echo "woke after sleep $i ($(( $(date +%s) - t0 )) s)"
	if [ "$i" -lt "$N" ]; then sleep "$SETTLE"; fi
	i=$(( i + 1 ))
done
rm -f "$STOP"
echo "done: $N sleep(s)"
