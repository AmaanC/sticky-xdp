# Findings

Everything here was observed on one GCE VM (n2-standard-4, Debian 13, kernel
`6.12.117+deb13-cloud-amd64`, gve 1.0.0, GQI-QPL, max 2 RX / 2 TX queues, VPC
MTU 4000) on 2026-11-25, unless marked *inferred* (read from source, not
measured) or *not tested*.

## Root cause

v6.12.117, `drivers/net/ethernet/google/gve/gve_main.c`:

```c
static int gve_xdp(struct net_device *dev, struct netdev_bpf *xdp)
{
	...
	err = verify_xdp_configuration(dev);	/* runs for every command */
	if (err)
		return err;
	switch (xdp->command) {
	case XDP_SETUP_PROG:
		return gve_set_xdp(priv, xdp->prog, xdp->extack);	/* prog == NULL means remove */
```

`verify_xdp_configuration()` returns `-EOPNOTSUPP` when
`dev->mtu > GVE_DEFAULT_RX_BUFFER_SIZE - sizeof(struct ethhdr) - GVE_RX_PAD`
(2032). `gve_netdev_ops` has no `ndo_change_mtu`, so the core accepts any MTU up
to the device maximum while a program is attached. From then on every
`XDP_SETUP_PROG` is refused, including removal.

## Observed

1. **Netlink removal is refused.** `ip link set dev ens4 xdp off` at MTU 4000:
   `RTNETLINK answers: Operation not supported`; the program stays listed;
   dmesg: `gve 0000:00:04.0 ens4: XDP is not supported for mtu 4000.` Lowering
   the MTU to 1460 makes the same command succeed.

2. **bpf_link close leaks a running program.** `close()` on the link fd
   returns 0. dmesg:
   `WARNING: CPU: 0 PID: 3668 at net/core/dev.c:9839 bpf_xdp_link_release+0x150/0x160`.
   Line 9839 is `WARN_ON(dev_xdp_install(dev, mode, bpf_op, NULL, 0, NULL));`
   in `dev_xdp_detach_link()`; RAX in the trace is `ffffffa1` (-95,
   `EOPNOTSUPP`). Afterwards `ip link` and `bpftool net` list no program and no
   link exists, but the program's packet counter keeps increasing and
   `ethtool -S` `rx_xdp_pass` keeps growing.

3. **Getting the driver clean again.** Lowering the MTU alone does nothing, and
   `xdp off` then returns 0 without reaching the driver (the core believes
   nothing is attached). Attaching any program over netlink at a low MTU
   replaces the leaked one in the driver; removing that one leaves the driver
   clean.

4. **One program reference is never released.** After step 3 the leaked program
   is no longer run, but it is still loaded (`bpftool prog show`), also after
   unloading and reloading the driver. Seen twice, one program per occurrence.
   *Inferred* cause: `dev_xdp_install()` calls `bpf_prog_change_xdp()` only when
   the driver call succeeds. The failed detach therefore never removes the
   program from the XDP dispatcher, which holds its own reference
   (`kernel/bpf/dispatcher.c`), and the later attach calls
   `bpf_prog_change_xdp(NULL, new)` because the core thinks nothing was
   attached. Not confirmed by tracing, and not confirmed that a reboot is the
   only way to release it.

## The fix

Run the check only when something is being installed. See
[repro/debian-6.12/fix-6.12.diff](../repro/debian-6.12/fix-6.12.diff). With a module built from v6.12.117
plus that diff:

- netlink removal at MTU 4000 succeeds;
- bpf_link close at MTU 4000: no WARNING, program stops, program is freed;
- a new attach at MTU 4000 is still refused with `EOPNOTSUPP`.

An unpatched build of the same source had the same `srcversion` as the Debian
module and reproduced the bug, so the difference is the patch.

## Not tested

- Device unregister with a stuck program (`dev_xdp_uninstall()`, which also
  only `WARN_ON`s). Every driver reload in these tests had nothing attached.
- The `XDP_SETUP_XSK_POOL` half of the fix (no AF_XDP socket was used).
- Kernels other than 6.12.117, and the DQO queue formats (gve refuses XDP there
  on 6.12 anyway).
- The same sequence with the other conditions the check tests (LRO enabled, or
  queue counts changed after attach) in place of the MTU.

## Environment notes

- The VM's kernel logs an unrelated WARNING at boot
  (`arch/x86/mm/pat/set_memory.c:665`), so the taint flag alone says nothing.
- The VPC gateway does not answer ping; the metadata server is used to generate
  traffic.
- The trace in `../results/warn-6.12.117.txt` is from an earlier libbpf-based
  helper (`Comm: loader`); `reproduce.sh` triggers the same WARNING from `xdp-hold`.
