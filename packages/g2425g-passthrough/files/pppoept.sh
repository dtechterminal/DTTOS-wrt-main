#!/bin/sh
# netifd protocol of the WAN in passthrough (g2425g.voice
# WAN_PASSTHROUGH_PROTO): netifd's own PPPoE, which only tells netifd the
# address instead of setting it as the interface's (pppoept-up), and whose
# IPv6 prefix and routes stay out of this router's own networks.
# /usr/sbin/g2425g-passthrough does the rest from the hotplug event, as root:
# pppd and its scripts run jailed as the user ppp.

[ -x /usr/sbin/pppd ] || exit 0

[ -n "$INCLUDE_ONLY" ] || {
	NOT_INCLUDED=1
	INCLUDE_ONLY=1

	. /lib/functions.sh
	. /lib/functions/network.sh
	. ../netifd-proto.sh
	. ./ppp.sh
	init_proto "$@"
}

proto_pppoept_init_config() {
	proto_pppoe_init_config
	proto_config_add_string downstream
}

proto_pppoept_setup() {
	local pppd_options table

	table=$(ucode -e 'import { TABLE } from "g2425g.passthrough"; print(TABLE);') || {
		proto_notify_error "$1" NO_PASSTHROUGH
		proto_block_restart "$1"
		return 1
	}
	json_get_var pppd_options pppd_options
	# pppd takes the last ip-up-script; the DHCPv6 interface gets the rest
	json_add_string pppd_options "$pppd_options ip-up-script /lib/netifd/pppoept-up"
	json_add_string ip6table "$table"
	json_add_boolean delegate 0
	json_add_boolean peerdns 0
	json_add_boolean sourcefilter 0

	proto_pppoe_setup "$@"
}

proto_pppoept_teardown() {
	proto_pppoe_teardown "$@"
}

[ -z "$NOT_INCLUDED" ] || add_protocol pppoept
