# Patch 2/2: reproducing the extack bug on the AF_XDP pool path

`struct netdev_bpf` carries an `extack` only in its `XDP_SETUP_PROG`
arm. For `XDP_SETUP_XSK_POOL`, the core (`xp_assign_dev()`) fills in an
on-stack struct and sets only `command`, `xsk.pool` and `xsk.queue_id`,
so the `extack` field is leftover stack. Since commit `091a3b6ff2b9`
("gve: Use extack to log xdp config verification errors") gve reads that
field on the pool path and passes it to the error-message macros.

The fix changed between versions of the series. In v1, patch 2 made gve pass
NULL on the pool path. A reviewer asked for the cause to be fixed instead, so
in v2 patch 2 is "xsk: initialize the struct netdev_bpf passed to ndo_bpf":
`struct netdev_bpf bpf = {};` in `xp_assign_dev()` and `xp_disable_drv_zc()`.
That makes `extack` NULL on this path for every driver. idpf reads the same
field in `idpf_xsk_pool_setup()`; that was read in the source and not run.

## Why it is usually invisible

`NL_SET_ERR_MSG_MOD()` and `NL_SET_ERR_MSG_FMT_MOD()` guard against a
**NULL** extack but not against a garbage one:

```c
if (__extack)                 /* NULL -> skip */
    __extack->_msg = __msg;   /* non-NULL garbage -> wild store */
```

On the mtu / rx-buf-len checks it is worse: `NL_SET_ERR_MSG_FMT_MOD()`
does an `snprintf(__extack->_msg_buf, ...)`, a buffer write through the
stray pointer.

Kernels built with `CONFIG_INIT_STACK_ALL_ZERO` (the Kconfig default
when the compiler supports it, and what Debian and Ubuntu ship) zero the
struct, so `extack` is NULL and the write is skipped. On any other
kernel it is a write through an uninitialised pointer: leftover stack
with `CONFIG_INIT_STACK_NONE`, a fixed pattern with
`CONFIG_INIT_STACK_ALL_PATTERN`. So the bug does nothing on the usual
distribution kernels and can write through an uninitialized pointer on the others.

## Trigger

At the default queue count on a gVNIC VM (RX 2, TX 2, maximum 2),
`gve_verify_xdp_configuration()` fails its last check,
`2 * tx_queues > max_queues`, which calls
`NL_SET_ERR_MSG_MOD(extack, ...)`. A zero-copy AF_XDP bind reaches it,
provided the MTU is small enough that the core does not refuse the bind
first (on net, `xp_assign_dev()` returned `-EINVAL` before calling the
driver at MTU 4000, where the MTU does not fit one UMEM frame, so use
MTU 1460).

At these queue counts `bind()` returns `-EINVAL` on every kernel; that refusal is the path that
touches `extack`.

## Making it deterministic: pattern stack init

With `CONFIG_INIT_STACK_NONE` the stray pointer is whatever was left on
the stack: it can be NULL, a valid address (silent corruption) or
garbage, so a single run proves little. `CONFIG_INIT_STACK_ALL_PATTERN`
fills every on-stack variable with a fixed byte instead (0xFE with GCC,
see `security/Kconfig.hardening`). `xdp->extack` is then always
`0xfefefefefefefefe`, a non-canonical address, and the store faults on
every run.

Three such kernels were built from the net tree, each booted once:

| Kernel | Tree | Expected on `xsk_trigger ens4 0` |
|---|---|---|
| `...-p2-before+` | patch 1 only | general protection fault in the gve XDP check, address `0xfefefefefefefefe` |
| `...-p2-after+` | patch 1 and v1's patch 2 (gve passes NULL) | `bind failed: Invalid argument`, one `XDP load failed` warning in dmesg, no fault |
| `...-v2-core+` | patch 1 and v2's patch 2 (the core initialiser), no gve change | the same: `bind failed: Invalid argument`, the warning, no fault |

The fault on the first kernel kills the
trigger while it holds the RTNL lock, so the VM needs a reset afterwards.

## Verified, v2 (the XSK core change)

- `net/xdp/xsk_buff_pool.o` and the gve directory build with `W=1` with no
  warnings. Logs are not included here.
- Live on gVNIC GQI-QPL, net `ef3e21c61baa`, pattern stack init, MTU 1460,
  RX 2 / TX 2: the bind is refused with `-EINVAL`, the `XDP load failed`
  warning is logged, and there is no fault. The warning matters: it shows the
  bind reached the function that writes through `extack`. Log in
  `../results/patch2-v2-after-7.4.0-rc3.txt`.

## Verified, v1 (gve passes NULL)

- Patch 1 + 2 build with `W=1` (allmodconfig and allyesconfig, gve
  directory) with no warnings. Logs are not included here.
- Disassembly of `gve_xdp()`: patched passes NULL
  (`xor %esi,%esi`) to the check on the XSK pool path and the real
  `extack` (`mov 0x18(%rsi)`) only on `XDP_SETUP_PROG`; stock passes the
  stack field on both.
- Live on gVNIC GQI-QPL, net `ef3e21c61baa`, pattern stack
  init: without patch 2 a general protection fault at
  `0xfefefefefefefefe` in `gve_verify_xdp_configuration`; with it a clean
  refusal. Logs in `../results/patch2-before-7.4.0-rc3.txt` and
  `../results/patch2-after-7.4.0-rc3.txt`.
