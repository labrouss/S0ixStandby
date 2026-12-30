#!/bin/bash
# dock-diff.sh — what a dock session leaves behind in macOS.
#
# Takes a snapshot of the I/O Registry (IOService and IOUSB planes) and of
# system_profiler's USB / Thunderbolt / PCI view at three points: before the
# dock is plugged in, while it is connected, and after it is unplugged. Then
# shows what is still there after the unplug that wasn't there before, and the
# kernel log lines about USB, Thunderbolt and PCI from the unplug onward.
#
#   bash dock-diff.sh            (follow the prompts)
#   bash dock-diff.sh DIR        (keep the snapshots in DIR)
#
# Read only. Run it on a boot where the dock hasn't been used yet.

set -u
DIR="${1:-$HOME/dock-diff-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$DIR" || exit 1

# Registry tree without the parts that change by themselves (ids, retain and
# busy counts, timings), so a diff shows only entries that came or went.
reg() {
	ioreg -w0 -p "$1" | sed -E 's/, id 0x[0-9a-f]+//; s/, busy [0-9]+( \([0-9]+ ms\))?//; s/, retain [0-9]+//; s/, [0-9]+ ms//'
}

snap() {
	local tag="$1"
	reg IOService > "$DIR/$tag-ioservice.txt"
	reg IOUSB     > "$DIR/$tag-iousb.txt"
	system_profiler SPUSBDataType SPThunderboltDataType SPPCIDataType 2>/dev/null > "$DIR/$tag-profiler.txt"
	date '+%Y-%m-%d %H:%M:%S' > "$DIR/$tag-time.txt"
	echo "   saved $tag ($(wc -l < "$DIR/$tag-ioservice.txt") registry lines)"
}

# Entries (class + name) present in B but not in A, ignoring tree position.
only_in() {
	sed -E 's/^[ |]*\+-o //' "$2" | sort -u > "$DIR/.b"
	sed -E 's/^[ |]*\+-o //' "$1" | sort -u > "$DIR/.a"
	comm -13 "$DIR/.a" "$DIR/.b"
	rm -f "$DIR/.a" "$DIR/.b"
}

echo "== dock-diff, snapshots in $DIR"
echo "1) The dock is NOT connected. Press Enter."; read -r
snap before
echo "2) Plug in the dock, wait until its devices (USB, network, monitors) are up, then press Enter."; read -r
snap docked
echo "3) Unplug the dock, wait 30 s, then press Enter."; read -r
snap after

{
	echo "== dock-diff $(cat "$DIR/before-time.txt") .. $(cat "$DIR/after-time.txt")"
	echo
	echo "-- added by the dock (docked, not before): $(only_in "$DIR/before-ioservice.txt" "$DIR/docked-ioservice.txt" | wc -l | tr -d ' ') entries"
	echo
	echo "-- LEFT BEHIND: in the registry after the unplug, not before (IOService)"
	only_in "$DIR/before-ioservice.txt" "$DIR/after-ioservice.txt"
	echo
	echo "-- LEFT BEHIND: USB plane"
	only_in "$DIR/before-iousb.txt" "$DIR/after-iousb.txt"
	echo
	echo "-- gone after the unplug that was there before (IOService)"
	only_in "$DIR/after-ioservice.txt" "$DIR/before-ioservice.txt"
	echo
	echo "-- system_profiler, before vs after (USB / Thunderbolt / PCI)"
	diff "$DIR/before-profiler.txt" "$DIR/after-profiler.txt"
	echo
	echo "-- kernel log from the unplug on: USB, Thunderbolt, PCI, terminations"
	log show --start "$(cat "$DIR/docked-time.txt")" --style compact --predicate 'sender == "kernel" OR process == "kernel"' 2>/dev/null |
		grep -iE 'usb|xhc|thunderbolt|tbt|pcie?|terminat|detach|disconnect|surprise|hot ?plug|link down' | tail -200
} > "$DIR/report.txt"

echo
echo "== report: $DIR/report.txt"
sed -n '1,80p' "$DIR/report.txt"
