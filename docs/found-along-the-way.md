# Found along the way: other problems near the series

Local review runs on the two patches (several rounds, three reviewers, 26 November to
3 December 2026) reported problems in the code around the series. **None is caused or
made worse by the series.** This page lists every one, so each can be followed up and
ranked. Line numbers are for net at `ef3e21c61baa`.

How to read "Established":

- **run**: seen on a test VM, with a log in `results/`.
- **read**: the code path was read line by line and the report holds; it was not
  triggered.
- **reported**: a review said so; nobody has checked it against the source yet.

## Summary

| # | Severity | Problem | Where | Established | In the cover letter | Next step |
|---|---|---|---|---|---|---|
| 1 | High | Pool enable and disable swap the RX queue's XDP memory model on a live ring (DQO-RDA) | `gve_main.c:1697`, `1745`, `1757`, `1279`, `1294` | read | no | reproduce on c3-standard-4, then fix |
| 2 | High (one review), Medium (another) | Pool disable unmaps the pool before the queue is stopped | `gve_main.c:1734-1750`, `xsk_buff_pool.c:458`, `gve_rx_dqo.c:763` | read | yes | reorder: stop NAPI, then unmap; fix with 7 |
| 3 | Medium | MTU can be raised past the XDP limit under an attached program | no `ndo_change_mtu` in `gve_main.c`; `gve_rx.c:855-856` | run (the state), read (the frames) | yes | follow-up patch drafted; needs a two-host test |
| 4 | Medium | `gve_set_xdp()`: removal still fails if the ring rebuild fails | `gve_main.c:1640-1648`, `net/core/dev.c:10824-10825` | read | yes | make removal always clear the program; needs fault injection to test |
| 5 | Medium | XSK core passes drivers an unzeroed `struct netdev_bpf`; idpf reads extack from it | `xsk_buff_pool.c:147`, `172`, `249-251`; `idpf/xsk.c:568`, `582`, `592`, `604` | read; run for gve (patch 2) | yes | done: this is patch 2 of v2, sent 4 December 2026 |
| 6 | Medium | `xsk_pools` bitmap freed and reallocated on every reset and resume | `gve_main.c:711-712`, `757`, `1328` | read (free and allocation); consequences not run | no | allocate once in probe; test with a forced reset |
| 7 | Medium | A pool disable that fails after the unmap leaves rings on a pool the core frees | `gve_main.c:1747`, `1923`; `xsk_buff_pool.c:157-160`, `353` | read | no | same fix as 2 and 4 |
| 8 | Medium | `gve_reg_xsk_pool()` never releases its XSK memory-model registration | `gve_main.c:1294` | read | no | fix with 1 |
| 9 | Medium | Pool enable and disable index `priv->rx` after a failed restart left it NULL | `gve_main.c:1940`, `1740-1750` | reported | no | read the path first |
| 10 | Medium | `gve_xsk_done_dqo()` leaks an XSK buffer on redirect error, a page on TX error | `gve_rx_dqo.c:690`, `701`, `774` | reported | no | read the path first |
| 11 | Low | A reset that returns fewer queues makes pool disable fail before it unmaps | `gve_main.c:1729-1730`, `534-552` | reported as a supposition | no | only if such a reset can happen with a pool bound |

## Suggested order

1. **5**, the core zeroing. Done: a reviewer of v1 asked for it, and in v2 it replaces
   v1's gve-only patch 2.
2. **1 and 8**, the memory model. Highest severity, not disclosed anywhere yet, and it
   happens at valid configurations. Needs a reproduction first.
3. **2 and 7**, the unmap order. Already disclosed; a reorder in one function.
4. **3**, the MTU check. Changes behaviour, so it wants the two-host test.
5. **6**, the bitmap. Then read 9 and 10 before deciding anything about them.

## Detail per item

### 1. Memory model swap (High)

- **pool-off:** `gve_xsk_pool_disable()` rebuilds the DQO-RDA rings (`:1745`), which
  registers a `MEM_TYPE_PAGE_POOL` model on the new ring. `gve_unreg_xsk_pool()`
  (`:1757`, `:1279`) then unregisters that fresh model on the live ring.
- **pool-on:** `gve_xsk_pool_enable()` calls `gve_reg_xsk_pool()` (`:1697`, `:1294`) on
  the live ring before the rebuild, registering the XSK model over the page_pool model
  without unregistering it.
- **Reach:** a program plus a zero-copy socket on DQO-RDA. No odd configuration needed.
- **Open:** the consequences (leak only, or a use of a stale model) are not confirmed.
- **Seen by:** two reviewers independently.

### 2. Unmap before stop (High or Medium)

- `gve_xsk_pool_disable()` calls `xsk_pool_dma_unmap()` at `:1734-1738`, which sets
  `pool->dev = NULL` (`xsk_buff_pool.c:458`). `napi_disable_locked()` comes only at
  `:1750`. An RX poll in between calls `xsk_buff_dma_sync_for_cpu()`
  (`gve_rx_dqo.c:763`) through the cleared pointer.
- **Reach:** a program and a zero-copy socket on a running queue, closing the socket
  under traffic. A race window, not deterministic.
- **Came in with:** `fd8e40321a12`.
- **Seen by:** three reviewers independently.

### 3. MTU under an attached program (Medium)

- gve has no `ndo_change_mtu`, so the core accepts any MTU up to `max_mtu` while a
  program is attached. The GQI receive path runs the program only on frames that fit
  one buffer, so larger frames would reach the stack without it.
- **Run:** attach at 1460, raise to 4000 (this is the state the series' reproducer
  uses). **Not run:** what frames the program then sees; that needs a second host.
- **Draft:** a follow-up commit exists from the first review round.

### 4. Removal can fail in the ring rebuild (Medium)

- On an error from `gve_configure_rings_xdp()`, `gve_set_xdp()` jumps to `out` before
  it clears `priv->xdp_prog` and puts the old program. On a `bpf_link` release the core
  only warns (`dev.c:10824`), so the program keeps running, as in the MTU case.
- **Reach:** an allocation or device failure during removal.

### 5. Unzeroed `struct netdev_bpf` in the XSK core (Medium)

- `xp_assign_dev()` and `xp_disable_drv_zc()` declare `struct netdev_bpf bpf;` with no
  initialiser and set only `command`, `xsk.pool` and `xsk.queue_id`. It has been that
  way since `173d3adb6f43` (2018).
- Only gve and idpf read `extack` on this path. v1's patch 2 changed gve alone, and
  `idpf_xsk_pool_setup()` would still have passed it to `NL_SET_ERR_MSG_FMT_MOD()`.
- **Fix:** `= {}` in both functions. This is patch 2 of v2, and it covers both drivers.

### 6. `xsk_pools` across a reset (Medium)

- `gve_free_control_plane_resources()` frees the bitmap (`:711-712`) and
  `gve_alloc_control_plane_resources()` allocates a zeroed one (`:757`). After a reset
  `gve_reg_xdp_info()` re-registers only pools whose bit is set (`:1328`), so a bound
  pool is forgotten. If recovery fails the pointer stays NULL and a later socket close
  runs `clear_bit()` on it.
- **Open:** not triggered; a forced reset with a bound socket would settle it.

### 7. Failed disable after the unmap (Medium)

- If the ring rebuild at `:1747` fails, the function returns after the pool is already
  unmapped and before `gve_unreg_xsk_pool()`. The core warns and frees the pool
  (`xsk_buff_pool.c:157-160`, `353`) while the rings still reference it.

### 8. XSK memory-model registration never released (Medium)

- `gve_reg_xsk_pool()` registers a memory model at `:1294` on each registration; no
  path releases it. Part of the same area as item 1.

### 9 and 10. Reported once, not verified

- **9:** after a failed restart (`:1940`) `priv->rx` may be NULL while pool enable and
  disable still index it (`:1740-1750`).
- **10:** `gve_xsk_done_dqo()` error paths at `gve_rx_dqo.c:690`, `701`, `774`.
- Both came from one review round. Read the code before spending time on either.

### 11. Queue clamp at reset (Low)

- `gve_xsk_pool_disable()` returns `-EINVAL` at `:1729-1730` when the queue id is at or
  above the current RX queue count, before clearing the bit and unmapping. A reset that
  came back with fewer MSI-X vectors (`:534-552`) could put a bound pool there.
- No such reset has been shown to happen with a pool bound.
