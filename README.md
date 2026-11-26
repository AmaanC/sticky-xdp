# gve: an XDP program cannot be removed after the MTU is raised

Reproducer for a bug in the Linux `gve` driver (Google Compute Engine virtual
NIC, `drivers/net/ethernet/google/gve`).

`gve_xdp()` runs its "is XDP allowed in this configuration" check before it
looks at what is being asked, so the check also runs when a program is being
**removed**. gve has no `ndo_change_mtu`, so nothing stops the MTU from being
raised past the XDP limit while a program is attached. After that:

| How the program is removed | What happens |
|---|---|
| netlink (`ip link set dev X xdp off`) | refused with `EOPNOTSUPP`; the program stays attached until the MTU is lowered again |
| closing a `bpf_link` | the core only `WARN_ON`s and carries on: the kernel logs a WARNING, `ip link` shows no program, but the program **keeps running** in the driver, and one program reference is never released |

Confirmed on Debian 13's `6.12.117` and on netdev/net at `ef3e21c61baa`
(7.4.0-rc3), gve 1.0.0, GQI-QPL queue format. Details and analysis are in
[docs/findings.md](docs/findings.md).

**The fix.** Two patches in [`patches/`](patches/), not yet sent. 1/2 runs
the check only when something is installed (a program or an AF_XDP pool),
never on removal. 2/2 stops passing an extack on the AF_XDP pool path, where
`struct netdev_bpf` does not carry one.

## Run it

On a throwaway GCE VM that has a gVNIC and a VPC network MTU above 2032:

```sh
sudo apt-get install -y gcc ethtool iproute2    # a C compiler, ethtool, ip
sudo ./reproduce.sh ens4
```

It takes about 15 seconds and prints `BUG PRESENT` (exit 1), `BUG NOT PRESENT`
(exit 0) or `CANNOT TEST: reason` (exit 2). `--netlink-only` skips the step
that triggers the kernel WARNING.

Sample runs on net: [stock](results/stock-net-7.4.0-rc3.txt),
[with the series](results/patched-net-7.4.0-rc3.txt). On 6.12:
[stock kernel](results/stock-6.12.117.txt),
[with the fix](results/patched-6.12.117.txt),
[the kernel WARNING](results/warn-6.12.117.txt).

What it needs: root, `ip`, `ethtool`, `cc`, and bpffs at `/sys/fs/bpf`. It does
not need clang, libbpf or bpftool: the test program is 11 BPF instructions
written out in `xdp-hold.c` and loaded with the raw `bpf(2)` syscall.

What it changes, and puts back on exit: the interface MTU and its RX/TX queue
counts. Each change interrupts traffic for a moment, so an SSH session over the
same interface may stall briefly. On a kernel with the bug, each run leaves one
small BPF program allocated until reboot (that leak is part of the bug).

## What the script does

1. **Setup.** Sets RX and TX queues to half the maximum, loads the test XDP
   program (counts packets, passes everything) and pins it.
2. **Test 1, netlink.** Attach at MTU 1460, raise the MTU to the device
   maximum, remove. Bug: removal fails with `Operation not supported`.
3. **Test 2, bpf_link.** Attach with a link at MTU 1460, raise the MTU, close
   the link. Bug: a `WARNING ... bpf_xdp_link_release` in dmesg, no program
   listed, and the packet counter still goes up.
4. **Control.** A new attach at the high MTU must still be refused, so a fix
   cannot pass by simply dropping the check. Run only when tests 1 and 2 pass.
5. **Cleanup.** Removes anything left in the driver, restores MTU and queues.

## Fixed values

| Value | Where | Why |
|---|---|---|
| `1460` | `reproduce.sh`, `LOW_MTU` | An MTU where gve accepts XDP. It is the default MTU of a GCE VPC network; any value up to 2032 would do. |
| `2032` | `reproduce.sh`, `XDP_MTU_LIMIT` | The largest MTU gve allows with XDP on GQI-QPL: `GVE_DEFAULT_RX_BUFFER_SIZE` (2048) minus the Ethernet header (14) minus `GVE_RX_PAD` (2). Used only to refuse to run when the device maximum is not above it. |
| device max MTU | `reproduce.sh`, `HIGH_MTU`, read from `ip -d link` (`maxmtu`) | The MTU the test raises to. Not fixed: on GCE it equals the VPC network MTU (4000 on the test VM). |
| RX = TX = max/2 queues | `reproduce.sh`, `WANT_Q` | gve accepts XDP only when RX and TX queue counts are equal and at most half the maximum, because it adds one XDP TX queue per RX queue. |
| `/sys/fs/bpf/gve-xdp-repro` | `reproduce.sh`, `PIN_DIR` | Where the test program and its counter map are pinned so that `ip` and `xdp-hold` can share them. Removed on exit. |
| `169.254.169.254:80` | `reproduce.sh`, `TRAFFIC_ADDR`, `TRAFFIC_PORT` | The GCE metadata server. Five TCP connects to it produce the inbound packets that show whether the program still runs. It exists on every GCE VM and needs no firewall rule. |
| `XDP_FLAGS_DRV_MODE`, `xdpdrv` | `xdp-hold.c`, `reproduce.sh` | Forces native (driver) XDP so the request reaches `gve_xdp()` and never falls back to generic XDP. |
| `net/core/dev.c:9839` | `results/`, `docs/findings.md` | Line of the `WARN_ON` in `dev_xdp_detach_link()` in v6.12.117. It differs in other versions; the script matches on the function name. |

## Tested on

| Kernel | VM | Format | Stock | Fixed |
|---|---|---|---|---|
| 6.12.117 (Debian 13) | n2-standard-4, gVNIC, MTU 4000 | GQI-QPL | `BUG PRESENT` | `BUG NOT PRESENT` |
| netdev/net `ef3e21c61baa` (7.4.0-rc3) | n2-standard-4, gVNIC, MTU 4000 | GQI-QPL | `BUG PRESENT` | `BUG NOT PRESENT` |

On 6.12 "fixed" is the Debian source of the same version plus
[`test-6.12/fix-6.12.diff`](test-6.12/fix-6.12.diff), built as a module. On
net it is a full kernel with both patches applied. Patch 2/2 was tested
separately on two pattern-stack-init kernels (fault without it, clean with
it), see [patch2/](patch2/).

The AF_XDP pool disable half of 1/2 needs a network MTU between 2033 and
3826, because gve only enables a zero-copy pool when one UMEM frame holds
the device's maximum MTU. On a second n2-standard-4 VM on an MTU 3000
network, `sudo patch2/test-pool-disable.sh ens4` gives `BUG PRESENT` on the
unmodified kernel ([log](results/pool-stock-net-7.4.0-rc3.txt), `Failed to
disable zero-copy!`) and `BUG NOT PRESENT` with the series
([log](results/pool-patched-net-7.4.0-rc3.txt)).
`patch2/test-pool-queues.sh` shows the same without an MTU change: with a
pool bound and no program attached, raising the queue counts makes the pool
disable fail on the unmodified kernel
([log](results/pool-queues-stock-net-7.4.0-rc3.txt)) and not with the series
([log](results/pool-queues-patched-net-7.4.0-rc3.txt)).

`drivers/net/queues.py` passes with the series applied; `drivers/net/xdp.py`
has not been run (it needs a second host).

## What's here

| | |
|---|---|
| [`reproduce.sh`](reproduce.sh), [`xdp-hold.c`](xdp-hold.c) | The reproducer and its helper (loads and pins the test program, holds a `bpf_link`, reads the counter). The script builds the helper. |
| [`patches/`](patches/) | The `[PATCH net 0/2]` cover letter and both patches, based on netdev/net `ef3e21c61baa`, and their SHA-256 (`sha256sum -c patches/SHA256SUMS`). |
| [`results/`](results/) | Output of real runs: stock, fixed, and the kernel WARNING. |
| [`docs/findings.md`](docs/findings.md) | Root cause in code, what was observed, what is inferred, what was not tested. |
| [`patch2/`](patch2/) | Patch 2/2: why its bug is latent, a trigger, and a deterministic before and after test. |
| [`test-6.12/`](test-6.12/) | The fix adapted to 6.12, how to build it as a module, and a script that swaps the gve module without losing the VM. |

## Upstream status

The series in `patches/` is the version prepared for netdev.

## License

GPL-2.0, as the driver. See [LICENSE](LICENSE).
