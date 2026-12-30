# G-2425G boot-slot flag record for shell scripts (sourced by the dead-man
# switch, g2425g-bootcount, g2425g-voice, g2425g-fxs-test and sysupgrade's
# image check, openwrt-patches/0007 g2425g_check_slot).
#
#   g2425g_bf_load          read the record (again on every call); non-zero
#                           if it cannot be read
#   g2425g_bf_get NAME      print one word of the last load (loads first if
#                           nothing was loaded yet); non-zero and no output
#                           if unknown. Call g2425g_bf_load first when
#                           reading several words: $(...) is a subshell, so a
#                           load done inside it is not kept.
#
# NAME: commit next_active image0_is_valid image1_is_valid boot_fail_num
# active records_match. Values come from "g2425g-bootflag state" (the "flag"
# copy, which the bootloader reads); records_match=0 means flagback differs.
# image0_is_valid/image1_is_valid read 1 for either "valid" encoding: 1, or
# G2425G_BF_VALID_BE (0x01000000) as G-2425G-A units of issue #67 store it
# (tools/flash/bootflag.c VALID_BE; ci/ssot.d/release.sh checks the copy).
# Callers decide what "unknown" means for them; keep each one failing safe:
#   deadman    unknown -> armed (only commit=1 disarms it)
#   bootcount  unknown -> never re-commits slot B
#   voice      unknown -> boot not healthy, FXS stack not loaded
#   sysupgrade unknown -> upgrade refused (bootflag trial-slot1 decides that;
#              what is read here only picks the message)
G2425G_BF=${G2425G_BF:-/usr/sbin/g2425g-bootflag}
G2425G_BF_VALID_BE=16777216

g2425g_bf_load() {
	local show

	G2425G_BF_LOADED=1
	if G2425G_BF_STATE=$("$G2425G_BF" state 2>/dev/null) &&
	   [ -n "$G2425G_BF_STATE" ]; then
		g2425g_bf_valid01
		return 0
	fi
	# a bootflag older than "state": the first (flag) record of "show"
	G2425G_BF_STATE=
	show=$("$G2425G_BF" show 2>/dev/null) || return 1
	G2425G_BF_STATE=$(echo "$show" |
		sed -n 's/^  w[0-5] \([a-z0-9_]*\) *= *\([0-9]*\) (.*/\1=\2/p' | head -n 6)
	if echo "$show" | grep -q '^records (0x00-0x7b): MATCH'; then
		G2425G_BF_STATE="$G2425G_BF_STATE
records_match=1"
	else
		G2425G_BF_STATE="$G2425G_BF_STATE
records_match=0"
	fi
	if [ "$(echo "$G2425G_BF_STATE" | wc -l)" -eq 7 ]; then
		g2425g_bf_valid01
		return 0
	fi
	G2425G_BF_STATE=
	return 1
}

# the issue #67 "valid" encoding of w2/w3 reads as 1
g2425g_bf_valid01() {
	G2425G_BF_STATE=$(echo "$G2425G_BF_STATE" |
		sed "s/^\(image[01]_is_valid\)=$G2425G_BF_VALID_BE\$/\1=1/")
}

g2425g_bf_get() {
	local v

	[ -n "${G2425G_BF_LOADED:-}" ] || g2425g_bf_load || return 1
	v=$(echo "${G2425G_BF_STATE:-}" | sed -n "s/^$1=\([0-9][0-9]*\)\$/\1/p")
	[ -n "$v" ] || return 1
	echo "$v"
}
