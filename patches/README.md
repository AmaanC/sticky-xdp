# patches

`[PATCH net 0/2]` as it will be sent to netdev. **Draft: nothing has been
sent.** `sha256sum -c SHA256SUMS` checks the files.

| | |
|---|---|
| Base | netdev/net `ef3e21c61baa74e39a49b75318bd4541562ec43f` ("net/tcp-ao: fix reset key lookup for IPv4 segments on IPv6 listeners"), which builds as 7.4.0-rc3 |
| Applies | `git am`, exit 0, no fuzz. The `index` lines of both diffs match the blobs of `gve_main.c` at that commit |
| 0001 verified | On that base, gVNIC GQI-QPL: `BUG PRESENT` without, `BUG NOT PRESENT` with ([results](../results/)) |
| 0002 verified | Builds; the generated code passes NULL on the pool path. Live test: [`patch2/VERIFY.md`](../patch2/VERIFY.md) |

Before sending, [`tools/pre-send-check.sh`](../tools/pre-send-check.sh) must
print `ok`. It fails today, on purpose: the reproducer `Link:` is a
placeholder until the public repository exists, the draft notes are still in
the patches, and there is no Signed-off-by (only the author adds it).

The 6.12 adaptation that was tested first is in [`../test-6.12/`](../test-6.12/).
