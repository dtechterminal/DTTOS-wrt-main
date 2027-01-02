#!/bin/sh
# Host test: the counters of a line are true when the hardware forwards.
# The C code is the router's own, taken out of openwrt-patches: flow_path_*() and
# nf_flow_path_count() of the kernel, econet_ppe_acct.h and en75_acct_add32()
# of econet-eth. test.c plays the chip (accounting groups that clear on read,
# 32-bit port counters) and the devices, and compares with what it sent.
#   tools/test/true-counters/test.sh
. "$(dirname "$0")/../apart.sh"
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/true-counters.XXXXXX")
trap 'rm -rf "$W"' EXIT

# the patch that carries both, and of a patch in it the lines that FILE gets
P=$(grep -l '^+++ b/package/kernel/econet-eth/patches/.*-count-everything-the-ppe-forwards.patch$' "$TOP"/openwrt-patches/*.patch)
added() {
	awk -v f="+++ b/$1" '
		/^(diff --git|-- $)/ { on = 0; next }
		substr($0, 1, 1) != "+" { next }
		{ l = substr($0, 2) }
		l ~ /^--- / { on = 0; next }
		l ~ /^\+\+\+ / { on = (l == f); next }
		on && l ~ /^\+/ { print substr(l, 2) }' "$P"
}
mkdir -p "$W/net"
added include/net/flow_path.h > "$W/net/flow_path.h"
added net/core/flow_offload.c > "$W/flow_path.c"
added econet_ppe_acct.h > "$W/econet_ppe_acct.h"
added econet_ppe.h | sed -n '/^static inline void en75_acct_add32/,/^}/p' > "$W/add32.h"
added net/netfilter/nf_flow_table_ip.c | sed -n '/^static void nf_flow_path_count/,/^}/p' > "$W/path_count.h"
for f in net/flow_path.h flow_path.c econet_ppe_acct.h add32.h path_count.h; do
	[ -s "$W/$f" ] || { echo "FAIL $f is not in $P"; exit 1; }
done

# <linux/...> are empty files: everything is in pc/kernel.h
for h in linux/types.h linux/netdevice.h linux/export.h linux/if_arp.h linux/if_ether.h linux/if_pppox.h linux/if_vlan.h; do
	mkdir -p "$W/$(dirname "$h")"; : > "$W/$h"
done
"${CC:-cc}" -g -O1 -Wall -Werror -Wno-unused-function -fsanitize=address,undefined -fno-sanitize-recover=all \
	-I"$W" -I"$HERE/pc" -include "$HERE/pc/kernel.h" -o "$W/test" "$HERE/test.c"
"$W/test" "$HERE/fibre-port.txt"
