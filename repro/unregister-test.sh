#!/bin/sh
# Device unregister with an XDP program that gve refuses to remove.
#
# Attaches a program at MTU 1460, raises the MTU to the device maximum, then
# unloads the gve module, which unregisters the device. On an affected kernel
# the core logs a WARNING from dev_xdp_uninstall() in net/core/dev.c; that
# function is inlined, so the trace names unregister_netdevice_many_notify.
#
# THIS CUTS THE NETWORK: with gve unloaded the VM is unreachable, so the
# script writes ~/unreg-<kernel>.log and then reboots. Run it detached:
#
#   sudo nohup sh unregister-test.sh ens3 >/dev/null 2>&1 &
#
# and read the log after the VM is back. It needs xdp-hold, which
# reproduce.sh builds, somewhere under your home directory.
#
# The two ethtool lines are what gve needs for XDP on the DQO-RDA queue
# format; on GQI-QPL they fail harmlessly. The logs in results/ are from a
# c3-standard-4 VM (4 queues, network MTU 4000).
IF=${1:-ens3}
LOG=/home/$SUDO_USER/unreg-$(uname -r).log
exec > "$LOG" 2>&1
set -x
uname -r
HOLD=$(find /home/$SUDO_USER -name xdp-hold -type f | head -1)
[ -n "$HOLD" ] || { echo "CANNOT TEST: xdp-hold not found"; exit 1; }
ethtool -K "$IF" rx-gro-hw off
ethtool -G "$IF" rx-buf-len 2048
sleep 3
# gve allows XDP with rx == tx <= half the maximum queue count
Q=$(ethtool -l "$IF" | awk '/^RX:/{rx[++r]=$2} /^TX:/{tx[++t]=$2} END{m=rx[1]<tx[1]?rx[1]:tx[1]; print int(m/2)}')
MAXMTU=$(ip -d link show dev "$IF" | grep -oE 'maxmtu [0-9]+' | cut -d' ' -f2)
[ "${Q:-0}" -ge 1 ] || { echo "CANNOT TEST: fewer than 2 queues"; exit 1; }
[ "${MAXMTU:-0}" -gt 2034 ] || { echo "CANNOT TEST: max MTU ${MAXMTU:-unknown} is not above the XDP limit"; exit 1; }
ethtool -L "$IF" rx "$Q" tx "$Q"
sleep 3
mkdir -p /sys/fs/bpf/unreg
"$HOLD" pin /sys/fs/bpf/unreg/prog /sys/fs/bpf/unreg/count || { echo "CANNOT TEST: load failed"; exit 1; }
ip link set dev "$IF" mtu 1460
ip link set dev "$IF" xdpdrv pinned /sys/fs/bpf/unreg/prog || { echo "CANNOT TEST: attach refused"; exit 1; }
ip link set dev "$IF" mtu "$MAXMTU" || { echo "CANNOT TEST: MTU raise refused"; exit 1; }
ip -d link show dev "$IF"
dmesg -C
rmmod gve
sleep 3
echo "=== dmesg after rmmod gve ==="
dmesg
sync
sleep 2
reboot
