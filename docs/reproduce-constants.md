# Constants in `repro/reproduce.sh`, and why

| Value | Name in `repro/reproduce.sh` | Why |
|---|---|---|
| `1460` | `LOW_MTU` | An MTU where gve accepts XDP. It is the default MTU of a GCE VPC network; any value up to 2032 would do. |
| `2032` | `XDP_MTU_LIMIT` | The largest MTU gve allows with XDP on GQI-QPL: `GVE_DEFAULT_RX_BUFFER_SIZE` (2048) minus the Ethernet header (14) minus `GVE_RX_PAD` (2). Used only to refuse to run when the device maximum is not above it. |
| device max MTU | `HIGH_MTU`, read from `ip -d link` (`maxmtu`) | The MTU the test raises to. Not fixed: on GCE it equals the VPC network MTU (4000 on the test VM). |
| RX = TX = max/2 queues | `WANT_Q` | gve accepts XDP only when RX and TX queue counts are equal and at most half the maximum, because it adds one XDP TX queue per RX queue. |
| `/sys/fs/bpf/gve-xdp-repro` | `PIN_DIR` | Where the test program and its counter map are pinned so that `ip` and `xdp-hold` can share them. Removed on exit. |
| `169.254.169.254:80` | `TRAFFIC_ADDR`, `TRAFFIC_PORT` | The GCE metadata server. Five TCP connects to it produce the inbound packets that show whether the program still runs. It exists on every GCE VM and needs no firewall rule. |
| `XDP_FLAGS_DRV_MODE`, `xdpdrv` | `xdp-hold.c` | Forces native (driver) XDP so the request reaches `gve_xdp()` and never falls back to generic XDP. |
