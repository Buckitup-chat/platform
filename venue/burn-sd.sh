#!/bin/bash
# Writes the venue firmware to the Pi's own microSD slot while the Pi runs
# from another disk (USB SSD). Erases the card.
#
#   sudo venue/burn-sd.sh [firmware, default ~/nerves/platform-venue.fw of the sudo user]
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
home="$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)"
fw="${1:-$home/nerves/platform-venue.fw}"
card=/dev/mmcblk0

[ -f "$fw" ] || { echo "no firmware at $fw" >&2; exit 1; }
[ -b "$card" ] || { echo "no card in the microSD slot ($card)" >&2; exit 1; }
if findmnt -rno SOURCE / | grep -q "^$card"; then
  echo "the running system is on $card; refusing to overwrite it" >&2; exit 1
fi
if grep -q "^$card" /proc/mounts; then
  echo "$card is mounted; unmount it first" >&2; exit 1
fi

lsblk -o NAME,SIZE,MODEL "$card"
fwup -a -i "$fw" -t complete -d "$card"
sync
echo "BURN-OK: $fw -> $card"
