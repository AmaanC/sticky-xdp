#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Reproducer: gve refuses to REMOVE an XDP program once the MTU has been raised
# past the XDP limit, and on the bpf_link path the program is leaked and keeps
# running while the core reports none attached.
#
#   sudo ./reproduce.sh IFACE [--netlink-only]
#
# Exit status: 0 = bug not present, 1 = bug present, 2 = could not test.
# See ../README.md for what each step shows and ../docs/reproduce-constants.md
# for every fixed value used here.

set -u
export PATH="$PATH:/sbin:/usr/sbin"

IF="${1:-}"
NETLINK_ONLY=0
[ "${2:-}" = "--netlink-only" ] && NETLINK_ONLY=1

# --- fixed values (each one is explained in docs/reproduce-constants.md) -------
LOW_MTU=1460                        # an MTU at which gve accepts XDP
XDP_MTU_LIMIT=2032                  # gve GQI-QPL: 2048 - 14 - 2
PIN_DIR=/sys/fs/bpf/gve-xdp-repro   # where the test program and its counter are pinned
TRAFFIC_ADDR=169.254.169.254        # GCE metadata server, always reachable from a GCE VM
TRAFFIC_PORT=80
# -----------------------------------------------------------------------------

HERE="$(cd "$(dirname "$0")" && pwd)"
HOLD="$HERE/xdp-hold"
HOLD_PID=""
HOLD_OUT="$(mktemp)"
NEED_FLUSH=0
RESULT_NETLINK="not run"
RESULT_LINK="not run"
RESULT_CONTROL="not run"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
run()  { printf '  $ %s\n' "$*"; "$@" 2>&1 | sed 's/^/    /'; return "${PIPESTATUS[0]}"; }
cant() { say "CANNOT TEST: $*"; exit 2; }

attached() { ip link show dev "$IF" | grep -q 'prog/xdp'; }
show()     { ip link show dev "$IF" | grep -oE 'mtu [0-9]+|prog/xdp id [0-9]+' | tr '\n' ' ' | sed 's/^/    state: /'; echo; }
count()    { "$HOLD" count "$PIN_DIR/count"; }
traffic()  { local i; for i in 1 2 3 4 5; do timeout 2 bash -c ": </dev/tcp/$TRAFFIC_ADDR/$TRAFFIC_PORT" 2>/dev/null; done; sleep 1; }
warns()    { dmesg | grep -cE 'WARNING:.*(bpf_xdp_link_release|dev_xdp_detach_link)'; }

cleanup() {
	trap - EXIT INT TERM
	step "Cleanup"
	[ -n "$HOLD_PID" ] && kill "$HOLD_PID" 2>/dev/null && wait "$HOLD_PID" 2>/dev/null
	if attached || [ "$NEED_FLUSH" = 1 ]; then
		ip link set dev "$IF" mtu "$LOW_MTU"
		ip link set dev "$IF" xdpdrv off 2>/dev/null
		if [ "$NEED_FLUSH" = 1 ]; then
			# The driver still holds a program the core has forgotten. Attaching
			# another one over netlink replaces it; removing that one cleans up.
			ip link set dev "$IF" xdpdrv pinned "$PIN_DIR/prog" && ip link set dev "$IF" xdpdrv off
			say "  flushed the leaked program out of the driver (one program reference stays leaked until reboot)"
		fi
	fi
	[ -n "${ORIG_MTU:-}" ] && ip link set dev "$IF" mtu "$ORIG_MTU"
	[ -n "${ORIG_RX:-}" ] && [ "$ORIG_RX/$ORIG_TX" != "$WANT_Q/$WANT_Q" ] && ethtool -L "$IF" rx "$ORIG_RX" tx "$ORIG_TX" >/dev/null 2>&1
	rm -rf "$PIN_DIR" "$HOLD_OUT"
	sleep 1
	show
}

# --- preflight ---------------------------------------------------------------
[ -n "$IF" ] || { say "usage: sudo $0 IFACE [--netlink-only]"; exit 2; }
[ "$(id -u)" = 0 ] || cant "must run as root"
[ -d "/sys/class/net/$IF" ] || cant "no such interface: $IF"
for t in ip ethtool cc dmesg timeout; do command -v "$t" >/dev/null || cant "missing tool: $t"; done
DRV="$(basename "$(readlink "/sys/class/net/$IF/device/driver" 2>/dev/null)" 2>/dev/null)"
[ "$DRV" = gve ] || cant "$IF uses driver '${DRV:-unknown}', this reproducer is for gve"
attached && cant "$IF already has an XDP program attached"
if [ "$NETLINK_ONLY" = 0 ] && [ "$(cat /proc/sys/kernel/panic_on_warn)" != 0 ]; then
	cant "kernel.panic_on_warn is set and the bpf_link step triggers a WARN; use --netlink-only"
fi

ORIG_MTU="$(cat "/sys/class/net/$IF/mtu")"
HIGH_MTU="$(ip -d link show dev "$IF" | grep -oE 'maxmtu [0-9]+' | cut -d' ' -f2)"
[ "${HIGH_MTU:-0}" -gt "$XDP_MTU_LIMIT" ] || cant "max MTU of $IF is ${HIGH_MTU:-unknown}, need more than $XDP_MTU_LIMIT (create the VPC network with a larger MTU)"

read -r MAX_RX MAX_TX ORIG_RX ORIG_TX < <(ethtool -l "$IF" | awk '/^RX:/{rx[++r]=$2} /^TX:/{tx[++t]=$2} END{print rx[1], tx[1], rx[2], tx[2]}')
WANT_Q=$(( (MAX_RX < MAX_TX ? MAX_RX : MAX_TX) / 2 ))
[ "$WANT_Q" -ge 1 ] || cant "gve needs rx == tx <= max/2 queues for XDP, but max is $MAX_RX/$MAX_TX"

step "Setup"
say "  kernel $(uname -r), gve srcversion $(cat /sys/module/gve/srcversion 2>/dev/null || echo built-in)"
say "  $IF: mtu $ORIG_MTU (max $HIGH_MTU), queues rx $ORIG_RX tx $ORIG_TX (max $MAX_RX/$MAX_TX)"
trap cleanup EXIT
trap 'exit 2' INT TERM
cc -O2 -Wall -o "$HOLD" "$HERE/xdp-hold.c" || cant "could not build xdp-hold.c"
mountpoint -q /sys/fs/bpf || mount -t bpf bpf /sys/fs/bpf || cant "could not mount bpffs on /sys/fs/bpf"
rm -rf "$PIN_DIR"; mkdir -p "$PIN_DIR"
"$HOLD" pin "$PIN_DIR/prog" "$PIN_DIR/count" || cant "could not load the test XDP program"
if [ "$ORIG_RX/$ORIG_TX" != "$WANT_Q/$WANT_Q" ]; then
	run ethtool -L "$IF" rx "$WANT_Q" tx "$WANT_Q" || cant "could not set queue counts"
	sleep 2
fi

# --- test 1: netlink path ----------------------------------------------------
step "Test 1: attach over netlink at MTU $LOW_MTU, raise MTU to $HIGH_MTU, remove"
run ip link set dev "$IF" mtu "$LOW_MTU"
run ip link set dev "$IF" xdpdrv pinned "$PIN_DIR/prog" || cant "attach at MTU $LOW_MTU was refused (on DQO-RDA, first run: ethtool -K $IF rx-gro-hw off; ethtool -G $IF rx-buf-len 2048)"
show
if ! run ip link set dev "$IF" mtu "$HIGH_MTU"; then
	RESULT_NETLINK="not reproducible: the MTU change is refused while XDP is attached"
	run ip link set dev "$IF" xdpdrv off
elif run ip link set dev "$IF" xdpdrv off && ! attached; then
	RESULT_NETLINK="ok: program removed at MTU $HIGH_MTU"
else
	show
	RESULT_NETLINK="BUG: removal refused at MTU $HIGH_MTU, program still attached"
	say "  lowering the MTU to get rid of it:"
	run ip link set dev "$IF" mtu "$LOW_MTU"
	run ip link set dev "$IF" xdpdrv off
fi
show

# --- test 2: bpf_link path ---------------------------------------------------
if [ "$NETLINK_ONLY" = 0 ] && [ "${RESULT_NETLINK#not reproducible}" = "$RESULT_NETLINK" ]; then
	step "Test 2: attach with a bpf_link at MTU $LOW_MTU, raise MTU to $HIGH_MTU, close the link"
	WARN_BEFORE="$(warns)"
	run ip link set dev "$IF" mtu "$LOW_MTU"
	"$HOLD" link "$IF" "$PIN_DIR/prog" > "$HOLD_OUT" 2>&1 &
	HOLD_PID=$!
	sleep 1
	attached || cant "bpf_link attach failed: $(cat "$HOLD_OUT")"
	show
	run ip link set dev "$IF" mtu "$HIGH_MTU"
	say "  closing the link"
	kill "$HOLD_PID"; wait "$HOLD_PID"; HOLD_PID=""
	sed 's/^/    /' "$HOLD_OUT"; rm -f "$HOLD_OUT"
	show
	C1="$(count)"; traffic; C2="$(count)"
	WARN_NEW=$(( $(warns) - WARN_BEFORE ))
	say "    packets seen by the program after the link was closed: $((C2 - C1))  (counter $C1 -> $C2)"
	say "    new kernel WARNINGs from the XDP link release path: $WARN_NEW"
	[ "$WARN_NEW" -gt 0 ] && dmesg | grep -E 'WARNING:.*(bpf_xdp_link_release|dev_xdp_detach_link)' | tail -1 | sed 's/^/    /'
	if attached; then
		RESULT_LINK="unexpected: program still listed after the link was closed"
	elif [ "$C2" -gt "$C1" ]; then
		RESULT_LINK="BUG: no program listed on $IF, but it processed $((C2 - C1)) more packets (leaked in the driver), $WARN_NEW kernel WARNING(s)"
		NEED_FLUSH=1
	elif [ "$WARN_NEW" -gt 0 ]; then
		RESULT_LINK="BUG: kernel WARNING on link release (no packets counted afterwards)"
		NEED_FLUSH=1
	else
		RESULT_LINK="ok: link closed cleanly at MTU $HIGH_MTU, program stopped, no WARNING"
	fi
fi

# --- control: a new attach at the high MTU must still be refused -------------
if [ "$NEED_FLUSH" = 0 ] && ! attached; then
	step "Control: a fresh attach at MTU $HIGH_MTU must still be refused"
	run ip link set dev "$IF" mtu "$HIGH_MTU"
	if run ip link set dev "$IF" xdpdrv pinned "$PIN_DIR/prog"; then
		RESULT_CONTROL="FAILED: attach was accepted at MTU $HIGH_MTU"
	else
		RESULT_CONTROL="ok: attach refused at MTU $HIGH_MTU"
	fi
else
	RESULT_CONTROL="skipped (driver needs cleanup first)"
fi

cleanup

step "Result"
say "  netlink removal : $RESULT_NETLINK"
say "  bpf_link close  : $RESULT_LINK"
say "  control         : $RESULT_CONTROL"
case "$RESULT_NETLINK$RESULT_LINK" in
	*BUG*) say "BUG PRESENT"; exit 1 ;;
esac
case "$RESULT_NETLINK$RESULT_LINK$RESULT_CONTROL" in
	*"not reproducible"*|*unexpected*|*FAILED*) say "INCONCLUSIVE"; exit 2 ;;
esac
say "BUG NOT PRESENT"
exit 0
