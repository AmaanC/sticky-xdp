# Testing the fix on 6.12

[`fix-6.12.diff`](../repro/debian-6.12/fix-6.12.diff) is the fix adapted to v6.12.117, where the check is called
`verify_xdp_configuration(dev)`. It moves the check out of the top of
`gve_xdp()` so it runs only when something is being installed (a program or an
XSK pool), never on removal.

Tested on Debian 13, kernel `6.12.117+deb13-cloud-amd64`, Secure Boot off (an
unsigned module must be loadable).

```sh
sudo apt-get install -y linux-headers-$(uname -r) git make

# gve source for exactly the running kernel version (sparse, a few MB)
git clone --depth 1 --branch v6.12.117 --filter=blob:none --sparse https://github.com/gregkh/linux
cd linux && git sparse-checkout set drivers/net/ethernet/google/gve
git apply /full/path/repro/debian-6.12/fix-6.12.diff
cd drivers/net/ethernet/google/gve
make -C /lib/modules/$(uname -r)/build M=$PWD modules

# swap the module (drops the network for a few seconds, see the script header)
sudo systemd-run --quiet --wait --collect --unit=gve-reload /full/path/repro/debian-6.12/reload-gve.sh $PWD/gve.ko
sudo /full/path/repro/reproduce.sh ens4        # expect: BUG NOT PRESENT

# back to the distro module
sudo systemd-run --quiet --wait --collect --unit=gve-reload /full/path/repro/debian-6.12/reload-gve.sh stock
```

Sanity check that the source matches the running kernel: build once without the
patch and compare `modinfo ./gve.ko | grep srcversion` with
`cat /sys/module/gve/srcversion`. On the test VM both were
`284752EFC4FD9DF5FB4B969`.
