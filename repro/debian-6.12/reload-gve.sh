#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# reload-gve.sh <path-to-gve.ko | stock>
#
# Swap the running gve module for a test build without losing the VM.
# Unloading gve takes the VM off the network, so run it detached from your SSH session:
#   sudo systemd-run --quiet --wait --collect --unit=gve-reload /full/path/reload-gve.sh /full/path/gve.ko
# If insmod fails, or the GCE metadata server (169.254.169.254) is not reachable
# again within 60 s, it goes back to the distro module and restarts systemd-networkd.
# Output goes to the journal: journalctl -u gve-reload
KO="$1"
check() { i=0; while [ $i -lt 30 ]; do
	curl -s -m 2 -o /dev/null -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/id && return 0
	i=$((i+1)); sleep 2; done; return 1; }
/sbin/modprobe -r gve; echo "modprobe -r rc=$?"
if [ "$KO" = stock ]; then /sbin/modprobe gve; echo "modprobe gve rc=$?"
else /sbin/insmod "$KO"; rc=$?; echo "insmod rc=$rc"; [ $rc -ne 0 ] && { /sbin/modprobe gve; echo "fallback modprobe rc=$?"; }
fi
if check; then echo "network OK, srcversion $(cat /sys/module/gve/srcversion)"; exit 0; fi
echo "network NOT back, falling back to the distro module"
/sbin/modprobe -r gve; /sbin/rmmod gve 2>/dev/null; /sbin/modprobe gve; echo "fallback modprobe rc=$?"
systemctl restart systemd-networkd
check && echo "network OK after fallback" || echo "network STILL DOWN"
exit 1
