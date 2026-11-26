# sticky-xdp: an XDP program that cannot be removed from gve

On the Linux `gve` driver (the Google Cloud virtual NIC, gVNIC), an XDP
program cannot be removed once the MTU has been raised past the driver's XDP
limit. This repository holds a reproducer, the fix, and the logs.

Contents: [1. Reproduce](#1-reproduce) ·
[2. Upstream status](#2-upstream-status) ·
[3. The bug and the fix, in short](#3-the-bug-and-the-fix-in-short) ·
[4. What's here](#4-whats-here) · [5. Details](#5-details)

## 1. Reproduce

About five minutes on a new VM. The stock Debian 13 kernel has the bug.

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
| `n2-standard-4` | The machine type the logs here come from. It gives the GQI-QPL queue format. |
| `debian-13` | Its `6.12` kernel has the bug, so nothing needs to be built to see it. |
| `10.77.0.0/24`, `us-central1`, `us-central1-a` | Any private range, region and zone. |
| `--source-ranges=.../32` | Opens SSH to your current public address only. `checkip.amazonaws.com` just prints that address. |
| `sticky-xdp-net`, `-subnet`, `-ssh`, `-vm` | Names of the four things created, so they are easy to delete afterwards. |

**Run it** on the VM:

```sh
sudo apt-get install -y git gcc ethtool iproute2
git clone https://github.com/AmaanC/sticky-xdp && cd sticky-xdp
sudo repro/reproduce.sh ens4
```

`ens4` is the gVNIC's interface name on a Debian GCE image (`ip -br link`
lists it). The run takes about 15 seconds and ends with one of:

| Last line | Exit | Meaning |
|---|---|---|
| `BUG PRESENT` | 1 | The program could not be removed, or kept running after its link was closed |
| `BUG NOT PRESENT` | 0 | Both removals worked, and a new attach at the high MTU was still refused |
| `CANNOT TEST: reason` | 2 | Wrong driver, MTU limit too low, a missing tool |

`--netlink-only` skips the step that makes the kernel print a WARNING.
Sample output: [unmodified kernel](results/stock-net-7.4.0-rc3.txt),
[with the fix](results/patched-net-7.4.0-rc3.txt).

**Delete everything** when done:

```sh
gcloud compute instances delete sticky-xdp-vm --project=$P --zone=us-central1-a --quiet
gcloud compute firewall-rules delete sticky-xdp-ssh --project=$P --quiet
gcloud compute networks subnets delete sticky-xdp-subnet --project=$P --region=us-central1 --quiet
gcloud compute networks delete sticky-xdp-net --project=$P --quiet
```

### What the script does

1. **Setup.** Sets RX and TX queues to half the maximum, builds `xdp-hold`,
   loads the test XDP program (counts packets, passes everything) and pins it.
2. **Test 1, netlink.** Attach at MTU 1460, raise the MTU to the device
   maximum, remove. Bug: removal fails with `Operation not supported`.
3. **Test 2, bpf_link.** Attach with a link at MTU 1460, raise the MTU, close
   the link. Bug: a `WARNING ... bpf_xdp_link_release` in dmesg, no program
   listed, and the packet counter still goes up.
4. **Control.** A new attach at the high MTU must still be refused, so a fix
   cannot pass by simply dropping the check. Run only when tests 1 and 2 pass.
5. **Cleanup.** Removes anything left in the driver, restores MTU and queues.

### What needs root, and why

The script is started with `sudo` once and refuses to run otherwise. It does
not call `sudo` itself, download anything, or touch files outside this
directory, `/sys/fs/bpf/gve-xdp-repro` and one temporary file.

| Command | Why it needs root |
|---|---|
| `apt-get install` (before the script) | Installs the compiler, `ethtool` and `ip` |
| `ip link set dev IFACE mtu N` | Changing an interface's MTU needs `CAP_NET_ADMIN` |
| `ip link set dev IFACE xdpdrv ...` | Attaching and removing an XDP program needs `CAP_NET_ADMIN` |
| `ethtool -L IFACE rx N tx N` | Changing queue counts needs `CAP_NET_ADMIN` |
| `xdp-hold pin`, `xdp-hold link` | Loading a BPF program and creating a `bpf_link` need `CAP_BPF` and `CAP_NET_ADMIN` |
| `mount -t bpf bpf /sys/fs/bpf`, `mkdir` there | Only if bpffs is not mounted yet; pinning needs it |
| `dmesg` | Reading the kernel log, to find the WARNING, is root-only on Debian |

What it changes, and puts back on exit: the interface MTU and its RX/TX queue
counts. Each change interrupts traffic for a moment, so an SSH session over
the same interface may stall briefly. On a kernel with the bug, each run
leaves one small BPF program allocated until reboot; that leak is the bug.
It does not need clang, libbpf or bpftool: the test program is 11 BPF
instructions written out in `xdp-hold.c`.

## 2. Upstream status

| | |
|---|---|
| Series | `[PATCH net 0/2] gve: fix XDP program and XSK pool removal after a config change`, in [`patches/`](patches/) |
| State | **Not yet sent to netdev.** This line will carry the list link once it is |
| Base | netdev/net `ef3e21c61baa74e39a49b75318bd4541562ec43f` (builds as 7.4.0-rc3); both patches apply with `git am`, no fuzz |
| Fixes | Patch 1: two commits from v6.4. Patch 2: one commit from v6.19. Both are marked for stable |
| Check the files | `sha256sum -c patches/SHA256SUMS` |

## 3. The bug and the fix, in short

**The bug.** `gve_xdp()` checks whether the current settings allow XDP before
it looks at what was asked, so the check also runs when a program is being
removed. gve does not stop the MTU from being raised while a program is
attached. Once it is above 2032, every removal is refused.

| How the program is removed | What happens |
|---|---|
| netlink (`ip link set dev X xdp off`) | Refused with `EOPNOTSUPP` until the MTU is lowered again |
| closing a `bpf_link` | The kernel logs a WARNING and forgets the link. `ip link` shows no program, but the driver keeps running it on every packet, and it stays loaded until reboot |
| closing an AF_XDP zero-copy socket | The kernel logs `Failed to disable zero-copy!` and carries on while the driver still has the pool registered |

**Impact.** Any Google Cloud VM with a gVNIC that uses native XDP or AF_XDP
zero-copy and whose MTU or queue counts change afterwards, on kernels since
v6.4. It takes root (`CAP_NET_ADMIN`) to trigger. The visible effects are a
program that cannot be removed, or one that keeps filtering traffic with
nothing listed as attached.

**The fix.** Patch 1/2 runs the check only when something is installed, never
on removal; installing at an unsupported MTU is still refused. Patch 2/2
fixes a second problem in the same function: on the AF_XDP path the driver
passed an error-message pointer that is not valid there, which is a stray
write on kernels built without stack zeroing
([docs/patch-2-extack.md](docs/patch-2-extack.md)).

## 4. What's here

```
.
├── README.md
├── repro/                          everything you can run
│   ├── reproduce.sh                the reproducer for patch 1: start here
│   ├── xdp-hold.c                  its helper: loads the test program, holds a bpf_link
│   ├── xsk/                        tests that use an AF_XDP socket ("XSK" in the kernel)
│   │   ├── xsk_trigger.c           binds one zero-copy AF_XDP socket, then closes it
│   │   ├── pool-after-mtu-raise.sh     patch 1: close the socket after an MTU raise
│   │   └── pool-after-queue-raise.sh   patch 1: close it after a queue count raise
│   └── debian-6.12/                the fix adapted to Debian 13's 6.12 kernel
│       ├── fix-6.12.diff
│       └── reload-gve.sh           swaps the gve module without losing the VM
├── patches/                        the series as prepared for netdev
│   ├── 0000-cover-letter.patch
│   ├── 0001-gve-do-not-verify-the-XDP-configuration-on-program-r.patch
│   ├── 0002-gve-do-not-pass-extack-to-the-XDP-check-on-XSK-pool-.patch
│   └── SHA256SUMS
├── results/                        output of real runs (11 logs)
│   ├── stock-*.txt, patched-*.txt  repro/reproduce.sh, unmodified and fixed kernels
│   ├── warn-6.12.117.txt           the kernel WARNING
│   ├── pool-*.txt                  the two repro/xsk/pool-*.sh tests
│   └── patch2-*.txt                xsk_trigger on the two patch 2 test kernels
├── docs/
│   ├── patch-1-findings.md         root cause in code, what was observed, what was not tested
│   ├── patch-2-extack.md           why the patch 2 bug is usually invisible, and how to make it show
│   └── debian-6.12.md              building and loading the fix as a module on Debian 13
├── LICENSE                         GPL-2.0, as the driver
└── .gitignore                      names of the two helper programs the scripts compile
```

**What `repro/xsk/` is.** XSK is the kernel's short name for an AF_XDP socket,
a way for a program to receive packets straight from a NIC queue. In
zero-copy mode the driver registers the socket's memory (a "pool") on a
queue when the socket is bound, and must unregister it when the socket is
closed. The unregister step goes through the same check as program removal,
so it has the same bug. The two `pool-*.sh` scripts show that, and
`xsk_trigger` on its own is the trigger for patch 2.

## 5. Details

### Tested on

| What | Kernel | Unmodified | With the fix |
|---|---|---|---|
| `repro/reproduce.sh` | netdev/net `ef3e21c61baa` (7.4.0-rc3) | [`BUG PRESENT`](results/stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/patched-net-7.4.0-rc3.txt) |
| `repro/reproduce.sh` | 6.12.117 (Debian 13) | [`BUG PRESENT`](results/stock-6.12.117.txt), [the WARNING](results/warn-6.12.117.txt) | [`BUG NOT PRESENT`](results/patched-6.12.117.txt) |
| `repro/xsk/pool-after-mtu-raise.sh` | net, 7.4.0-rc3 | [`BUG PRESENT`](results/pool-stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/pool-patched-net-7.4.0-rc3.txt) |
| `repro/xsk/pool-after-queue-raise.sh` | net, 7.4.0-rc3 | [`BUG PRESENT`](results/pool-queues-stock-net-7.4.0-rc3.txt) | [`BUG NOT PRESENT`](results/pool-queues-patched-net-7.4.0-rc3.txt) |
| `repro/xsk/xsk_trigger` (patch 2) | net, 7.4.0-rc3, pattern stack init | [general protection fault](results/patch2-before-7.4.0-rc3.txt) | [bind refused, no fault](results/patch2-after-7.4.0-rc3.txt) |

All runs were on GCE n2-standard-4 VMs with a gVNIC in GQI-QPL mode. The
other queue format with XDP support, DQO-RDA, shares the code but was not
run.

- On net, "with the fix" is a full kernel with both patches. On 6.12 it is
  the Debian source of the same version plus
  [`fix-6.12.diff`](repro/debian-6.12/fix-6.12.diff), built as a module
  ([how](docs/debian-6.12.md)).
- The two pool tests need a network MTU between 2033 and 3826, because gve
  only enables a zero-copy pool when one socket buffer holds the device's
  maximum MTU. They ran on a second VM on an MTU 3000 network.
- Patch 2 was tested on two kernels built with
  `CONFIG_INIT_STACK_ALL_PATTERN`, which makes the stray pointer the same
  on every run ([details](docs/patch-2-extack.md)).
- The kernel selftest `drivers/net/queues.py` passes with the series
  applied. `drivers/net/xdp.py` was not run; it needs a second host.

### Not tested

The device unregister path, the DQO-RDA format, and pool disable after an
HW-GRO, header split or RX buffer size change were read in the source only.
More in [docs/patch-1-findings.md](docs/patch-1-findings.md).

### Fixed values in the script

| Value | Name in `repro/reproduce.sh` | Why |
|---|---|---|
| `1460` | `LOW_MTU` | An MTU where gve accepts XDP. It is the default MTU of a GCE VPC network; any value up to 2032 would do. |
| `2032` | `XDP_MTU_LIMIT` | The largest MTU gve allows with XDP on GQI-QPL: `GVE_DEFAULT_RX_BUFFER_SIZE` (2048) minus the Ethernet header (14) minus `GVE_RX_PAD` (2). Used only to refuse to run when the device maximum is not above it. |
| device max MTU | `HIGH_MTU`, read from `ip -d link` (`maxmtu`) | The MTU the test raises to. Not fixed: on GCE it equals the VPC network MTU (4000 on the test VM). |
| RX = TX = max/2 queues | `WANT_Q` | gve accepts XDP only when RX and TX queue counts are equal and at most half the maximum, because it adds one XDP TX queue per RX queue. |
| `/sys/fs/bpf/gve-xdp-repro` | `PIN_DIR` | Where the test program and its counter map are pinned so that `ip` and `xdp-hold` can share them. Removed on exit. |
| `169.254.169.254:80` | `TRAFFIC_ADDR`, `TRAFFIC_PORT` | The GCE metadata server. Five TCP connects to it produce the inbound packets that show whether the program still runs. It exists on every GCE VM and needs no firewall rule. |
| `XDP_FLAGS_DRV_MODE`, `xdpdrv` | `xdp-hold.c` | Forces native (driver) XDP so the request reaches `gve_xdp()` and never falls back to generic XDP. |
| `net/core/dev.c:9839` | `results/`, `docs/` | Line of the `WARN_ON` in `dev_xdp_detach_link()` in v6.12.117. It differs in other versions; the script matches on the function name. |

## License

GPL-2.0, as the driver. See [LICENSE](LICENSE).
