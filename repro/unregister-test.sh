#!/bin/sh
# Device unregister with an XDP program that gve refuses to remove.
#
# Attaches a program at MTU 1460, raises the MTU to 4000, then unloads the
# gve module, which unregisters the device. On an affected kernel the core
# logs a WARNING from dev_xdp_uninstall() (net/core/dev.c).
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
# format; on GQI-QPL they fail harmlessly.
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
ethtool -L "$IF" rx 2 tx 2
sleep 3
mkdir -p /sys/fs/bpf/unreg
"$HOLD" pin /sys/fs/bpf/unreg/prog /sys/fs/bpf/unreg/count || { echo "CANNOT TEST: load failed"; exit 1; }
ip link set dev "$IF" mtu 1460
ip link set dev "$IF" xdpdrv pinned /sys/fs/bpf/unreg/prog || { echo "CANNOT TEST: attach refused"; exit 1; }
ip link set dev "$IF" mtu 4000
ip -d link show dev "$IF"
dmesg -C
rmmod gve
sleep 3
echo "=== dmesg after rmmod gve ==="
dmesg
sync
sleep 2
reboot
