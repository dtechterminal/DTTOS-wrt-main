# DTTOS-wrt-main

The shared source of DTTOS, the firmware with the Cortex web UI for routers
with the EcoNet EN7528 chip, and now also the Airoha EN7523. The OpenWrt base and patches, the packages, the
web UI version ([luci-cortex](https://github.com/dtechterminal/luci-cortex)
pin) and the build live here. Each router has a small repository of its own
with only what is different on it.

| Router | Repository | State |
|---|---|---|
| Nokia G-2425G | [g2425g-openwrt](https://github.com/dtechterminal/g2425g-openwrt) | released |
| DASAN H660GM-A | [dttos-h660gm-a](https://github.com/dtechterminal/dttos-h660gm-a) | released, without fibre and phone |
| Richerlink RH821GWV-DG (Hathway) | [dttos-rh821gwv-dg](https://github.com/dtechterminal/dttos-rh821gwv-dg) | released; runs on one router, fibre included; experimental |
| GX Group MT41P (Airoha EN7523) | [dttos-mt41p](https://github.com/dtechterminal/dttos-mt41p) | released; runs on one router, without fibre and phone; experimental |

**No firmware is published here.** Get it from your router's repository.

How a change reaches the routers:

1. A change lands on `main` here and its tests pass.
2. Every router in `ci/children.tsv` marked `yes` is told, builds with the new
   parent, checks its image and publishes a pre-release.
3. A router's own change builds only that router.
4. Routers in use are offered a release only after it is signed and promoted.

A failed build publishes nothing, and that router stays on its last good
parent (`parent.lock` in its repository).

DTTOS is based on OpenWrt. OpenWrt is a registered trademark of Software
Freedom Conservancy. DTTOS is not affiliated with or endorsed by OpenWrt or
Software Freedom Conservancy.

Each router's repository has its own install guide. The research behind the
drivers is in [notes/](notes/).

## License

GPL-2.0, see [LICENSE](LICENSE). Some packages carry their own licence, named
in their files.
