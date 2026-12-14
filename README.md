# sticky-xdp: an XDP program that cannot be removed from gve

On Google Cloud VMs, the Linux driver for the virtual NIC (`gve`, the driver
for gVNIC) can get stuck with an XDP program attached. XDP lets a small
program run inside the NIC driver on every received packet, for example to
filter or count traffic. If the interface's MTU (its largest packet size) is
raised above 2032 while a program is attached, the program can no longer be
removed: the removal is refused, or it appears to succeed while the driver
keeps running the program.

The bug is in kernels since v6.4, including Debian 13's. It takes root to
trigger. The fix is two patches, sent to netdev on 3 December 2026 (v1) and
on 4 December 2026 (v2), and merged into Linux on 10 December 2026, in
v7.4-rc7. This repository holds a reproducer, the patches, and the logs.


https://github.com/user-attachments/assets/97904d89-44ac-48e4-ab3c-22e5d5e6aa51



[1. Reproduce](#1-reproduce) ·
[2. Upstream status](#2-upstream-status) ·
[3. The bug and the fix, in short](#3-the-bug-and-the-fix-in-short) ·
[4. What's here](#4-whats-here) · [5. Details](#5-details)

## 1. Reproduce

About five minutes on a new VM. Debian 13's 6.12 kernel has the bug (tested:
6.12.117), so nothing needs to be built.

You need the `gcloud` CLI logged in to a project where you may create
networks, firewall rules and VMs. This creates one network, one subnet, one
firewall rule (SSH from your address only) and one `n2-standard-4` VM with a
public address. You pay for the VM while it exists; the last block deletes
everything.

**Create a VM** with a gVNIC on a network whose MTU is above 2032:

```sh
P=your-project-id
gcloud compute networks create sticky-xdp-net --project=$P --subnet-mode=custom --mtu=4000
gcloud compute networks subnets create sticky-xdp-subnet --project=$P --network=sticky-xdp-net --region=us-central1 --range=10.77.0.0/24
gcloud compute firewall-rules create sticky-xdp-ssh --project=$P --network=sticky-xdp-net --allow=tcp:22 --source-ranges=$(curl -s https://checkip.amazonaws.com)/32
gcloud compute instances create sticky-xdp-vm --project=$P --zone=us-central1-a --machine-type=n2-standard-4 --image-family=debian-13 --image-project=debian-cloud --network-interface=subnet=sticky-xdp-subnet,nic-type=GVNIC
gcloud compute ssh sticky-xdp-vm --project=$P --zone=us-central1-a
```

| Value | Why |
|---|---|
| `--mtu=4000` | The bug needs the MTU to go above 2032, gve's XDP limit, and a VM cannot use an MTU above its network's. Any value from 2033 to 8896 works. |
| `nic-type=GVNIC` | Asks for a gVNIC explicitly, which is the NIC the `gve` driver runs. |
| `n2-standard-4` | The machine type the logs here come from. On the test VMs it gave the GQI-QPL queue format (one of the ways gve exchanges packet buffers with the host). |
| `--source-ranges=.../32` | Opens SSH to your current public address only. `checkip.amazonaws.com` prints that address; you can type it instead. |
| `10.77.0.0/24`, region, zone, the four `sticky-xdp-*` names | Free choices. The names make the four things easy to delete. |

**Before you run it.** Use a throwaway VM. The script runs as root, changes
the interface's MTU and queue counts and puts them back on exit, and on a
kernel with the bug makes the kernel log one WARNING. Your SSH session may
stall for a moment. It downloads nothing. What needs root and why is
[listed below](#what-needs-root-and-why).

**Run it** on the VM:

```sh
sudo apt-get update && sudo apt-get install -y git gcc libc6-dev ethtool iproute2
git clone https://github.com/AmaanC/sticky-xdp && cd sticky-xdp
sudo repro/reproduce.sh ens4
```

`ens4` is the gVNIC's interface name on a Debian GCE image (`ip -br link`
lists it). On this VM expect `BUG PRESENT`: that is the reproducer working.
The run takes about 15 seconds and ends with one of:

| Last line | Exit | Meaning |
|---|---|---|
| `BUG PRESENT` | 1 | The program could not be removed, or kept running after its link was closed |
| `BUG NOT PRESENT` | 0 | Both removals worked, and a new attach at the high MTU was still refused |
| `INCONCLUSIVE` | 2 | Something else happened, for example the MTU raise itself was refused, or the attach at the high MTU was accepted |
| `CANNOT TEST: reason` | 2 | Wrong driver, MTU limit too low, a missing tool |

To skip the step that makes the kernel print a WARNING, run
`sudo repro/reproduce.sh ens4 --netlink-only` (the flag goes after the
interface name). Sample output on Debian's 6.12:
[unmodified](results/stock-6.12.117.txt),
[with the fix](results/patched-6.12.117.txt). On the net tree (the kernel's
networking fixes branch, which the patches are based on; it builds as
7.4.0-rc3):
[unmodified](results/stock-net-7.4.0-rc3.txt),
[with the fix](results/patched-net-7.4.0-rc3.txt).

**Delete everything** when done. Type `exit` to leave the VM first; these run
on your own machine, in the shell where `P` is still set:

```sh
gcloud compute instances delete sticky-xdp-vm --project=$P --zone=us-central1-a --quiet
gcloud compute firewall-rules delete sticky-xdp-ssh --project=$P --quiet
gcloud compute networks subnets delete sticky-xdp-subnet --project=$P --region=us-central1 --quiet
gcloud compute networks delete sticky-xdp-net --project=$P --quiet
```

### What the script does

1. **Setup.** Sets the receive and transmit queue counts to half the maximum
   (gve accepts XDP only then), compiles the helper `repro/xdp-hold.c`, loads
   the test XDP program (it counts packets and passes them all) and pins it
   under `/sys/fs/bpf` so it stays loaded.
2. **Test 1, netlink** (the interface `ip link` uses). Attach at MTU 1460,
   raise the MTU to the device maximum, remove. Bug: removal fails with
   `EOPNOTSUPP`, shown as `Operation not supported` on 6.12 and as
   `Error: gve: XDP is not supported for mtu 4000.` on newer kernels.
3. **Test 2, bpf_link** (a file descriptor that holds an attachment; closing
   it should detach the program). Attach with a link at MTU 1460, raise the
   MTU, close the link. Bug: a `WARNING ... bpf_xdp_link_release` in the
   kernel log, no program listed, and the packet counter still goes up.
4. **Control.** A new attach at the high MTU must still be refused, so a fix
   cannot pass by simply dropping the check. Skipped only when test 2 left a
   program stuck in the driver.
5. **Cleanup.** Removes anything left in the driver, restores MTU and queues.

### What needs root, and why

The script is started with `sudo` once and refuses to run otherwise. It does
not call `sudo` itself, download anything, or write outside this directory,
`/sys/fs/bpf/gve-xdp-repro` and one temporary file.

| Command | Why it needs root |
|---|---|
| `apt-get install` (before the script) | Installs the compiler, `ethtool` and `ip` |
| `ip link set dev IFACE mtu N`, `ip link set dev IFACE xdpdrv ...`, `ethtool -L IFACE rx N tx N` | Changing the MTU, attaching or removing an XDP program and changing queue counts all need the `CAP_NET_ADMIN` capability (`xdpdrv` means "in the driver", not the slower generic mode) |
| `xdp-hold pin`, `xdp-hold link` | Loading an XDP program needs `CAP_BPF` and `CAP_NET_ADMIN` |
| `mount -t bpf bpf /sys/fs/bpf`, `mkdir` there | Only if that filesystem is not mounted yet; pinning needs it |
| `dmesg` | Reading the kernel log, to find the WARNING, is restricted on Debian (`kernel.dmesg_restrict=1`) |

On a kernel with the bug, each full run leaves one small BPF program and its
counter loaded, in practice until reboot. That is a side effect of the
bpf_link failure. Cleanup takes it out of the driver, so it no longer sees
packets. The script does not need clang, libbpf or bpftool: the test program
is 11 BPF instructions written out in `xdp-hold.c`.

## 2. Upstream status

The fix is in the Linux kernel since v7.4-rc7. It was applied to the net
tree and merged into mainline on 10 December 2026. It is a two-patch series,
sent to netdev, the kernel networking mailing list.

| Version | Sent | Thread | Mails as sent |
|---|---|---|---|
| v2 (applied) | 4 December 2026 | [lore](https://lore.kernel.org/netdev/20261204062857.730993-1-amaan.cheval@gmail.com/T/#t) · [patchwork](https://patchwork.kernel.org/project/netdevbpf/list/?series=1231557) | [`patches/`](patches/) · branch [`archive/v2`](https://github.com/AmaanC/sticky-xdp/tree/archive/v2) |
| v1 | 3 December 2026 | [lore](https://lore.kernel.org/netdev/20261203061215.487858-1-amaan.cheval@gmail.com/T/#t) · [patchwork](https://patchwork.kernel.org/project/netdevbpf/list/?series=1230209) | [`patches/v1/`](patches/v1/) · branch [`archive/v1`](https://github.com/AmaanC/sticky-xdp/tree/archive/v1) |

**Review video (6.5 min), updated for v2.** A walk-through of the bug, both
patches, the testing, the commit message as sent, likely reviewer questions,
and the other problems found near the series:
[video/gve-xdp-series-review-small.mp4](video/gve-xdp-series-review-small.mp4).
The other problems are listed, with file, line and status, in
[docs/found-along-the-way.md](docs/found-along-the-way.md).

For kernel developers:

| | |
|---|---|
| Applied | 10 December 2026, to netdev/net: patch 1 as [`e6df06398b2c`](https://git.kernel.org/netdev/net/c/e6df06398b2c), patch 2 as [`f973fc680174`](https://git.kernel.org/netdev/net/c/f973fc680174). Reviewed-by Maciej Fijalkowski on patch 2; applied by Willem de Bruijn |
| Series | `[PATCH net v2 0/2] gve, xsk: fix XDP removal after a config change and an uninitialized extack` |
| Base | netdev/net `ef3e21c61baa74e39a49b75318bd4541562ec43f` (builds as 7.4.0-rc3); both patches apply with `git am` |
| Fixes | Patch 1: two gve commits from v6.4. Patch 2: the two driver commits that began reading the pointer, idpf's from v6.18 and gve's from v6.19 (since backported to 6.18.y). Both carry `Cc: stable` |
| Stable | 7.3.y and 6.18.y need both patches, and both apply cleanly. 6.12.y and 6.6.y need patch 1 only, in the adapted form of [`fix-6.12.diff`](repro/debian-6.12/fix-6.12.diff); that backport is being prepared. 6.1.y has no XDP in gve. Checked on 10 December 2026 against 7.3.8, 6.18.67, 6.12.121 and 6.6.164 |
| Check the files | `sha256sum -c patches/SHA256SUMS` |

## 3. The bug and the fix, in short

**The bug.** `gve_xdp()`, the function the kernel calls to install or remove
an XDP program on gve, checks whether the current settings allow XDP before
it looks at what was asked. So the check also runs when a program is being
removed. gve does not stop the MTU from being raised while a program is
attached. Once it is above 2032, every removal is refused.

The same check guards AF_XDP sockets. An AF_XDP socket ("XSK" in the kernel)
lets a program receive packets straight from a NIC queue. In zero-copy mode
the driver registers the socket's memory, a "pool", on a queue when the
socket is bound, and must release it when the socket is closed.

| What is removed, and how | What happens |
|---|---|
| A program, with `ip link set dev X xdp off` | Refused with `EOPNOTSUPP` until the MTU is lowered again |
| A program, by closing its `bpf_link` | The kernel logs a WARNING and forgets the link. `ip link` shows no program, but the driver keeps running it on received packets and it stays loaded |
| A program, when the device goes away (for example the driver is unloaded) | The kernel logs a WARNING and carries on with the removal |
| A zero-copy pool, by closing the AF_XDP socket | The kernel logs `Failed to disable zero-copy!` and carries on, although the driver has not released the pool |

**Impact.** gve devices that use XDP in the driver, or AF_XDP zero-copy, and
whose MTU is raised past the XDP limit afterwards. For a pool bound with no
program attached, raising the queue counts does the same. Reproduced on both
queue formats that support XDP: GQI-QPL (n2-standard-4) on 6.12.117 and on
the net tree, and DQO-RDA (c3-standard-4) on the net tree. It needs
`CAP_NET_ADMIN`.

**The fix.** Patch 1/2 runs the check only when something is installed, never
on removal; installing at an unsupported MTU is still refused. Patch 2/2,
now "xsk: initialize the struct netdev_bpf passed to ndo_bpf", fixes a
second problem that gve hits in the same function: on the AF_XDP path the
XSK core passes drivers an uninitialised pointer for error messages
(`extack`), and gve and idpf read it. Kernels
built with `CONFIG_INIT_STACK_ALL_ZERO`, which is what distributions ship,
are unaffected; on others a refused bind writes through that pointer
([docs/patch-2-extack.md](docs/patch-2-extack.md)).

## 4. What's here

```
.
├── README.md
├── repro/                          scripts and helpers to run on a test VM
│   ├── reproduce.sh                the reproducer for patch 1: start here
│   ├── xdp-hold.c                  its helper: loads the test program, holds a bpf_link
│   ├── unregister-test.sh          patch 1: unload gve with a program attached (cuts the network, reboots)
│   ├── xsk/                        tests that use an AF_XDP socket
│   │   ├── xsk_trigger.c           binds one zero-copy AF_XDP socket, then closes it
│   │   ├── pool-after-mtu-raise.sh     patch 1: close the socket after an MTU raise
│   │   └── pool-after-queue-raise.sh   patch 1: close it after a queue count raise
│   └── debian-6.12/                to try the fix on Debian 13 without building a kernel
│       ├── fix-6.12.diff           patch 1 adapted to 6.12
│       └── reload-gve.sh           swaps the gve module without losing the VM
├── patches/                        the series as prepared for netdev (v2)
│   ├── 0000-cover-letter.patch
│   ├── 0001-gve-do-not-verify-the-XDP-configuration-on-program-o.patch
│   ├── 0002-xsk-initialize-the-struct-netdev_bpf-passed-to-ndo_b.patch
│   ├── SHA256SUMS
│   └── v1/                         v1 as sent, with its own SHA256SUMS
├── results/                        output of real runs (17 logs)
│   ├── stock-*.txt, patched-*.txt  reproduce.sh: stock = unmodified kernel, patched = with the fix
│   ├── dqo-rda-*.txt               the same two runs on the DQO-RDA queue format
│   ├── warn-6.12.117.txt           the full kernel WARNING
│   ├── unregister-*.txt            unregister-test.sh, on DQO-RDA
│   ├── pool-*.txt                  the two pool scripts, four logs
│   ├── selftest-queues-*.txt       the kernel selftest drivers/net/queues.py with the fix
│   └── patch2-*.txt                xsk_trigger before and after patch 2 (v1's gve version and v2's core version)
├── docs/
│   ├── patch-1-findings.md         the first investigation, on Debian's 6.12
│   ├── patch-2-extack.md           why the patch 2 bug is usually invisible, and how to make it show
│   ├── debian-6.12.md              building and loading the fix as a module on Debian 13
│   ├── reproduce-constants.md      every fixed value in reproduce.sh, and why
│   └── found-along-the-way.md      other problems found near the series during review
├── video/                          the review video
│   └── gve-xdp-series-review-small.mp4
├── LICENSE
└── .gitignore                      names of the two helper programs the scripts compile
```

**Running the `repro/xsk/` tests.** `sudo repro/xsk/pool-after-mtu-raise.sh
ens4` and `sudo repro/xsk/pool-after-queue-raise.sh ens4` show the pool row
of the table above. The first needs a network MTU between 2033 and 3826 and the second at most
3826 (both were run on 3000), so the
`--mtu=4000` network from section 1 does not work; create one with
`--mtu=3000`. The upper bound comes from the socket's buffer size: gve
enables a zero-copy pool only when one buffer (4096 bytes minus 256 of
headroom) holds the device's maximum MTU plus the 14-byte Ethernet header.
`xsk_trigger` on its own is the trigger for patch 2 and needs a specially
built kernel ([docs/patch-2-extack.md](docs/patch-2-extack.md)).

**Running `repro/unregister-test.sh`.** It unloads the gve driver while a
program is attached, so the VM loses its network; the script writes
`~/unreg-<kernel>.log` and reboots. Run `repro/reproduce.sh` once first (it
builds the helper), then
`sudo nohup sh repro/unregister-test.sh ens3 >/dev/null 2>&1 &`, and read the
log when the VM is back.

## 5. Details

### Tested on

| What | Kernel | Unmodified | With the fix |
|---|---|---|---|
| `repro/reproduce.sh` | netdev/net `ef3e21c61baa` (7.4.0-rc3) | [`BUG PRESENT`](results/stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/patched-net-7.4.0-rc3.txt) |
| `repro/reproduce.sh` | 6.12.117 (Debian 13) | [`BUG PRESENT`](results/stock-6.12.117.txt), [WARNING trace](results/warn-6.12.117.txt) from an earlier loader, same call path | [`BUG NOT PRESENT`](results/patched-6.12.117.txt) |
| `repro/reproduce.sh`, DQO-RDA | net, 7.4.0-rc3 | [`BUG PRESENT`](results/dqo-rda-stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/dqo-rda-patched-net-7.4.0-rc3.txt) |
| `repro/unregister-test.sh`, DQO-RDA | net, 7.4.0-rc3 | [WARNING](results/unregister-stock-net-7.4.0-rc3.txt) at `net/core/dev.c:10691`, the `WARN_ON` in `dev_xdp_uninstall()` (inlined, so the trace names `unregister_netdevice_many_notify`) | [no warning](results/unregister-patched-net-7.4.0-rc3.txt) |
| `repro/xsk/pool-after-mtu-raise.sh` | net, 7.4.0-rc3 | [`BUG PRESENT`](results/pool-stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/pool-patched-net-7.4.0-rc3.txt) |
| `repro/xsk/pool-after-queue-raise.sh` | net, 7.4.0-rc3 | [`BUG PRESENT`](results/pool-queues-stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/pool-queues-patched-net-7.4.0-rc3.txt) |
| `repro/xsk/xsk_trigger` (patch 2) | net, 7.4.0-rc3, pattern stack init | [general protection fault](results/patch2-before-7.4.0-rc3.txt) | [bind refused, no fault](results/patch2-v2-after-7.4.0-rc3.txt) with v2's core change; [the same](results/patch2-after-7.4.0-rc3.txt) with v1's gve change |

All runs were on GCE n2-standard-4 VMs with a gVNIC in GQI-QPL mode, except
the two DQO-RDA rows, which ran on a c3-standard-4 VM on the same MTU 4000
network.

- On DQO-RDA, gve only allows XDP with HW-GRO off and 2048-byte RX buffers,
  and a c3 VM boots with neither. Before `repro/reproduce.sh` there, run
  `sudo ethtool -K ens3 rx-gro-hw off` and
  `sudo ethtool -G ens3 rx-buf-len 2048` (`ens3` is the gVNIC's name on c3;
  on n2 it is `ens4`). Both settings reset on reboot. Without them the
  script stops with `CANNOT TEST`.

- On net, "with the fix" is a full kernel with both patches. On 6.12 it is
  the upstream v6.12.117 gve source (same `srcversion` as Debian's module) plus
  [`fix-6.12.diff`](repro/debian-6.12/fix-6.12.diff), built as a module
  ([how](docs/debian-6.12.md)).
- The two pool tests ran on a second VM on an MTU 3000 network.
- Patch 2 was tested on kernels built with
  `CONFIG_INIT_STACK_ALL_PATTERN`, which makes the uninitialised pointer the
  same on every run: one with patch 1 only, one with patch 1 and v1's gve
  change, and one with patch 1 and v2's XSK core change. idpf, the other
  driver that reads the pointer, was read and not run.
- The DQO-RDA, pool and unregister rows are from v1's kernel (patch 1 and
  v1's gve change to the pool path, which did not touch the removal paths).
  `repro/reproduce.sh` on GQI-QPL was repeated with both v2 patches.
- The kernel selftest `drivers/net/queues.py` passes with the series applied
  ([log](results/selftest-queues-net-7.4.0-rc3.txt)). `drivers/net/xdp.py` was not run; it needs
  a second host.

### Not tested

Read in the source only: the pool tests on DQO-RDA (only
`repro/reproduce.sh` and `repro/unregister-test.sh` were run there), and
pool disable after an HW-GRO, header split or RX buffer size change (three
other settings the same check looks at).

## License

GPL-2.0, see [LICENSE](LICENSE). The gve driver itself is dual GPL-2.0 OR MIT.
