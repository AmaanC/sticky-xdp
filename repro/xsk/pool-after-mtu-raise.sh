#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# pool-after-mtu-raise.sh - does gve refuse to disable an AF_XDP zero-copy
# pool after the MTU was raised past the XDP limit? (the pool half of
# patch 1)
#
# Enables a zero-copy pool on RX queue 0 at MTU 1460, raises the MTU to
# the device maximum, closes the socket, and looks for the core's
# "Failed to disable zero-copy!" warning.
#
#   BUG PRESENT      (exit 1)  the warning appeared
#   BUG NOT PRESENT  (exit 0)  pool enabled, MTU raised, socket closed, no warning
#   CANNOT TEST      (exit 2)  with the reason
#
# usage: sudo repro/xsk/pool-after-mtu-raise.sh <ifname>
#
# Changes, and puts back on exit: the MTU and the RX/TX queue counts.
# On a kernel with the bug the driver does not release the pool on queue 0;
# reboot the VM afterwards.

set -u
export PATH=$PATH:/sbin:/usr/sbin
IF=${1:-}
HERE=$(cd "$(dirname "$0")" && pwd)
LOW_MTU=1460		# an MTU where gve accepts XDP (default GCE VPC MTU)
XDP_MTU_LIMIT=2032	# largest MTU gve allows with XDP on GQI-QPL
QUEUE=0			# RX queue the socket binds to

cannot() { echo "CANNOT TEST: $*"; exit 2; }

[ -n "$IF" ] || cannot "usage: $0 <ifname>"
[ "$(id -u)" = 0 ] || cannot "run as root"
[ -d "/sys/class/net/$IF" ] || cannot "no interface $IF"
drv=$(basename "$(readlink "/sys/class/net/$IF/device/driver")")
[ "$drv" = gve ] || cannot "$IF uses $drv, not gve"
gcc -O2 -Wall -o "$HERE/xsk_trigger" "$HERE/xsk_trigger.c" ||
	cannot "could not build xsk_trigger"

ORIG_MTU=$(cat "/sys/class/net/$IF/mtu")
HIGH_MTU=$(ip -d link show dev "$IF" | grep -o 'maxmtu [0-9]*' | cut -d' ' -f2)
[ "${HIGH_MTU:-0}" -gt "$XDP_MTU_LIMIT" ] ||
	cannot "device max MTU ${HIGH_MTU:-?} is not above $XDP_MTU_LIMIT"
[ "${HIGH_MTU:-0}" -le 3826 ] ||
	cannot "device max MTU $HIGH_MTU is above 3826; gve refuses zero-copy there, use a network with MTU 3000 (see README)"
ORIG_RX=$(ethtool -l "$IF" | awk '/^Current/{c=1} c&&/^RX:/{print $2}')
ORIG_TX=$(ethtool -l "$IF" | awk '/^Current/{c=1} c&&/^TX:/{print $2}')
MAX_Q=$(ethtool -l "$IF" | awk '/^Pre-set/{p=1} /^Current/{p=0} p&&/^RX:/{print $2}')
WANT_Q=$((MAX_Q / 2))
[ "$WANT_Q" -ge 1 ] || cannot "device has fewer than 2 queues"

restore() {
	ip link set dev "$IF" mtu "$ORIG_MTU" 2>/dev/null
	ethtool -L "$IF" rx "$ORIG_RX" tx "$ORIG_TX" >/dev/null 2>&1
}
trap restore EXIT

echo "== Setup"
echo "  kernel $(uname -r), gve srcversion $(cat /sys/module/gve/srcversion)"
echo "  $IF: mtu $ORIG_MTU (max $HIGH_MTU), queues rx $ORIG_RX tx $ORIG_TX (max $MAX_Q)"
echo "  \$ ethtool -L $IF rx $WANT_Q tx $WANT_Q"
ethtool -L "$IF" rx "$WANT_Q" tx "$WANT_Q" >/dev/null 2>&1
echo "  \$ ip link set dev $IF mtu $LOW_MTU"
ip link set dev "$IF" mtu "$LOW_MTU" || cannot "could not set MTU $LOW_MTU"

before=$(dmesg | grep -c 'Failed to disable zero-copy')

echo
echo "== Test: enable a zero-copy pool at MTU $LOW_MTU, raise MTU to $HIGH_MTU, close the socket"
echo "  \$ xsk_trigger $IF $QUEUE $HIGH_MTU"
"$HERE/xsk_trigger" "$IF" "$QUEUE" "$HIGH_MTU" | sed 's/^/    /'
rc=${PIPESTATUS[0]}
sleep 2		# the pool is released from a workqueue after close()
after=$(dmesg | grep -c 'Failed to disable zero-copy')
new=$((after - before))
echo "    new 'Failed to disable zero-copy!' warnings: $new"
[ "$new" -gt 0 ] && dmesg | grep -A3 'Failed to disable zero-copy' | tail -4 | sed 's/^/    /'

echo
echo "== Result"
case $rc in
0) ;;
4) cannot "the zero-copy bind was refused, so no pool was enabled" ;;
*) cannot "xsk_trigger failed (exit $rc)" ;;
esac
if [ "$new" -gt 0 ]; then
	echo "  pool disable : BUG: the driver refused to disable the pool at MTU $HIGH_MTU"
	echo "BUG PRESENT"
	exit 1
fi
echo "  pool disable : ok: pool disabled at MTU $HIGH_MTU, no warning"
echo "BUG NOT PRESENT"
exit 0
