# patches

`[PATCH net 0/2]` as it will be sent to netdev. **Draft: nothing has been
sent.** `sha256sum -c SHA256SUMS` checks the files.

| | |
|---|---|
| Base | netdev/net `ef3e21c61baa74e39a49b75318bd4541562ec43f` ("net/tcp-ao: fix reset key lookup for IPv4 segments on IPv6 listeners"), which builds as 7.4.0-rc3 |
| Applies | `git am`, exit 0, no fuzz. The `index` lines of both diffs match the blobs of `gve_main.c` at that commit |
| 0001 verified | On that base, gVNIC GQI-QPL: `BUG PRESENT` without, `BUG NOT PRESENT` with ([results](../results/)) |
| 0002 verified | Builds; the generated code passes NULL on the pool path. Live test: fault without it, clean refusal with it ([results](../results/), [patch2](../patch2/)) |

The 6.12 adaptation that was tested first is in [`../test-6.12/`](../test-6.12/).
