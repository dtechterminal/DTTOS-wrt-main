#!/bin/sh
# omci-apply.uc against the real g2425g-cwmp planner, uci stubbed (the
# g2425g-cwmp test stub: committed state in $G2425G_CWMP_TEST_ROOT/uci.json).
#   test-apply.sh HOST_UCODE_DIR DATAPATH_JSON
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
U=$1 DP=$2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
passed=0 failed=0
mkdir -p "$tmp/mods/g2425g" "$tmp/state" "$tmp/root"
ln -s "$root/packages/g2425g-cwmp/files/cwmp.uc" "$tmp/mods/g2425g/cwmp.uc"
ln -s "$root/packages/g2425g-voice/files/voice.uc" "$tmp/mods/g2425g/voice.uc"
cp "$root/packages/g2425g-cwmp/tests/stubs/uci.uc" "$tmp/mods/uci.uc"
cp "$DP" "$tmp/state/datapath.json"

run() { # initial uci.json
	printf '%s' "$1" > "$tmp/root/uci.json"
	G2425G_CWMP_TEST_ROOT="$tmp/root" G2425G_OMCI_STATE="$tmp/state" G2425G_OMCI_TEST=1 \
		LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$tmp/mods" \
		"$here/../files/omci-apply.uc" 2>"$tmp/err"
}
q() { # python expression over d (uci.json) and a (apply.json)
	python3 -I -c 'import json, sys
d = json.load(open(sys.argv[1])); a = json.load(open(sys.argv[2]))
sys.exit(0 if eval(sys.argv[3]) else 1)' "$tmp/root/uci.json" "$tmp/state/apply.json" "$1"
}
ok() {
	if q "$1"; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $2" >&2; sed 's/^/  /' "$tmp/err" >&2; fi
}

FW='"firewall":{"wan":{".type":"zone",".index":1,"name":"wan","network":["wan","wan6"]}},"igmpproxy":{"x":{".type":"phyint",".index":2,"direction":"downstream","network":"lan","zone":"lan"}}'
# a Tata Play box: the OLT pushed its pre-configuration file (image 2), so
# the built-in second WAN (VLAN 4052, the voice VLAN) is set up
TATA='"g2425g-omci":{"img2":{".type":"image",".index":3,"instance":"2","version":"PRETSKY001","valid":"1"}}'

# fibre WAN chosen with PPPoE credentials typed in locally
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0","proto":"pppoe","username":"u","password":"p"}},'"$FW"','"$TATA"'}'
ok 'd["network"]["wan"]["device"] == "pon0.4051" and d["network"]["wan"]["proto"] == "pppoe"' "WAN moved to pon0.4051, PPPoE"
ok 'd["network"]["wan"]["username"] == "u" and d["network"]["wan"]["password"] == "p"' "local PPPoE credentials kept"
ok 'd["network"]["wan"]["g2425g_isp_device"] == "pon0.4051"' "the VLAN the OLT set is recorded as its own"
ok 'd["network"]["voip"]["device"] == "pon0.4052" and d["network"]["voip"]["proto"] == "dhcp" and "iptv" not in d["network"]' "voice VLAN on pon0.4052 (network.voip)"
ok 'd["network"]["voip"]["ip4table"] == "5052" and d["network"]["voip"]["peerdns"] == "0" and "defaultroute" not in d["network"]["voip"]' "voice VLAN: own routing table, no DNS, never the default route"
ok '"voip" in d["firewall"]["wan"]["network"]' "voip joined the wan zone"
ok 'any(s.get("direction") == "upstream" and s.get("network") == "wan" for s in d["igmpproxy"].values())' "IGMP proxy upstream = wan (multicast on VLAN 4051)"
ok 'd["firewall"]["isp_iptv_mcast"]["dest_ip"] == "224.0.0.0/4"' "multicast firewall rule"
cp "$tmp/root/uci.json" "$tmp/first.json"
# second run on the result: nothing changes
G2425G_CWMP_TEST_ROOT="$tmp/root" G2425G_OMCI_STATE="$tmp/state" G2425G_OMCI_TEST=1 \
	LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$tmp/mods" "$here/../files/omci-apply.uc" 2>"$tmp/err"
ok 'not any(a["changed"].values())' "idempotent: second run changes nothing"

# an existing "voip" on pon0.4052 (e.g. from the ISP's pre-configuration) gets the routing table
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"},"voip":{".type":"interface",".index":1,"device":"pon0.4052","proto":"dhcp","defaultroute":"1"}},'"$FW"','"$TATA"'}'
ok 'd["network"]["voip"]["ip4table"] == "5052" and "defaultroute" not in d["network"]["voip"] and "iptv" not in d["network"]' "existing voip interface updated, nothing stacked"

# an old "iptv" on pon0.4052 (before the VOIP default, not migrated): no voip stacked on it
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"},"iptv":{".type":"interface",".index":1,"device":"pon0.4052","proto":"dhcp"}},'"$FW"','"$TATA"'}'
ok '"voip" not in d["network"] and d["network"]["iptv"]["device"] == "pon0.4052"' "no voip stacked on an old iptv interface"

# another interface the owner put on pon0.4052: no voip on top
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"},"mine":{".type":"interface",".index":1,"device":"pon0.4052","proto":"static"}},'"$FW"','"$TATA"'}'
ok '"voip" not in d["network"] and d["network"]["mine"]["proto"] == "static"' "no second interface on the owner's VLAN interface"
ok 'any("already used" in n for n in a["notes"])' "the reason is noted"

# no PPPoE user name yet: WAN left alone
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0","proto":"pppoe"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0"' "no PPPoE user name: network.wan unchanged"
ok 'any("user name" in n for n in a["notes"])' "the reason is noted"

# WAN on Ethernet: nothing applied
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "eth1" and "iptv" not in d["network"]' "WAN not on pon0: nothing written"

# bridge mode (g2425g.voice wan_bridge): LAN 4 and pon0.4051 in br-wan,
# network.wan proto none: the WAN is left alone, the voice VLAN set up
BRW='"wan":{".type":"interface",".index":0,"device":"br-wan","proto":"none","username":"u","password":"p"}'
run '{"network":{'"$BRW"',"brw":{".type":"device",".index":1,"type":"bridge","name":"br-wan","ports":["lan4","pon0.4051"]}},'"$FW"','"$TATA"'}'
ok 'd["network"]["wan"] == {".type":"interface",".index":0,"device":"br-wan","proto":"none","username":"u","password":"p"} and "isp_vlan_4051" not in d["network"]' "bridge mode: network.wan unchanged"
ok 'd["network"]["voip"]["device"] == "pon0.4052" and d["network"]["voip"]["ip4table"] == "5052"' "bridge mode: the voice VLAN still set up"
ok 'not any(s.get("direction") == "upstream" for s in d["igmpproxy"].values()) and "isp_iptv_mcast" not in d["firewall"]' "bridge mode: no IGMP proxy for the bridged VLAN"
ok 'any("bridge mode" in n for n in a["notes"]) and any("passes the bridge" in n for n in a["notes"])' "bridge mode: the reasons are noted"
# only the Internet VLAN of a LAN port bridged: the same
run '{"network":{'"$BRW"',"brv":{".type":"device",".index":1,"type":"8021q","ifname":"lan1","vid":"4051","name":"lan1.4051"},"brw":{".type":"device",".index":2,"type":"bridge","name":"br-wan","ports":["lan1.4051","pon0.4051"]}},'"$FW"','"$TATA"'}'
ok 'd["network"]["wan"]["proto"] == "none" and d["network"]["wan"]["device"] == "br-wan" and "isp_vlan_4051" not in d["network"] and d["network"]["voip"]["device"] == "pon0.4052"' "bridge mode on a VLAN of the LAN port: WAN unchanged, voice VLAN set up"
run '{"network":{'"$BRW"',"brw":{".type":"device",".index":1,"type":"bridge","name":"br-wan","ports":["lan4","eth1"]}},'"$FW"','"$TATA"'}'
ok '"voip" not in d["network"] and any("without a port on the fibre" in n for n in a["notes"])' "bridge mode without the fibre: nothing written"

# passthrough (g2425g.voice wan_passthrough): this router dials with the
# owner's login on pon0.4051: the WAN left alone, the voice VLAN set up
PTW='"wan":{".type":"interface",".index":0,"proto":"pppoept","device":"DEV","downstream":"lan1.4051","username":"u","password":"p"}'
PT4=$(printf '%s' "$PTW" | sed 's/DEV/pon0.4051/')
run '{"network":{'"$PT4"'},'"$FW"','"$TATA"'}'
ok 'd["network"]["wan"] == {".type":"interface",".index":0,"proto":"pppoept","device":"pon0.4051","downstream":"lan1.4051","username":"u","password":"p"} and "isp_vlan_4051" not in d["network"]' "passthrough: network.wan unchanged"
ok 'd["network"]["voip"]["device"] == "pon0.4052"' "passthrough: the voice VLAN still set up"
ok 'any("passthrough mode (lan1.4051)" in n for n in a["notes"]) and not any("bridge" in n for n in a["notes"])' "passthrough: the notes name the mode"
run '{"network":{'"$(printf '%s' "$PTW" | sed 's/DEV/eth1.4051/')"'},'"$FW"','"$TATA"'}'
ok '"voip" not in d["network"] and any("passthrough mode" in n and "without a port on the fibre" in n for n in a["notes"])' "passthrough on another port: nothing written"

# TR-069 provisions the WAN: TR-069 wins
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0","proto":"pppoe","username":"u"}},"g2425g-cwmp":{"main":{".type":"cwmp",".index":5,"mode":"provision"},"c1":{".type":"isp_conn",".index":6,"services":"INTERNET"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0" and any("TR-069" in n for n in a["notes"])' "ACS-provisioned WAN: OMCI defers"

# omcid's PON restart request: taken and cleared
: > "$tmp/state/pon-restart"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},'"$FW"'}'
ok 'any("PON restart" in n for n in a["notes"])' "PON restart request handled"
[ -e "$tmp/state/pon-restart" ] && { failed=$((failed + 1)); echo "FAIL: PON restart request not cleared" >&2; } || passed=$((passed + 1))

# a configuration image the OLT committed: its version remembered in uci
printf '%s' '{"policy":"emulate","images":[{"instance":0,"version":"FW0","committed":1,"active":1,"valid":1},{"instance":2,"version":"PRETEST001","committed":1,"active":1,"valid":1},{"instance":3,"version":"OLDTEST001","committed":0,"active":0,"valid":1},{"instance":4,"version":"VOICE00001","committed":0,"active":1,"valid":1}]}' > "$tmp/state/software.json"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},"g2425g-omci":{"i2":{".type":"image",".index":1,"instance":"2","version":"","valid":"0"},"i3":{".type":"image",".index":2,"instance":"3","version":"OLDTEST001","valid":"1","active":"1","committed":"1"}},'"$FW"'}'
ok 'd["g2425g-omci"]["i2"]["version"] == "PRETEST001" and d["g2425g-omci"]["i2"]["committed"] == "1" and d["g2425g-omci"]["i2"]["active"] == "1"' "committed configuration image remembered"
ok 'd["g2425g-omci"]["i3"]["active"] == "0" and d["g2425g-omci"]["i3"]["committed"] == "0" and d["g2425g-omci"]["i3"]["version"] == "OLDTEST001"' "its pair partner inactive, version kept"
ok '"image4" not in d["g2425g-omci"] and not any(s.get("instance") == "4" for s in d["g2425g-omci"].values())' "an image not yet committed is not remembered"
ok 'any("remembered" in n for n in a["notes"])' "noted"
G2425G_CWMP_TEST_ROOT="$tmp/root" G2425G_OMCI_STATE="$tmp/state" G2425G_OMCI_TEST=1 \
	LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$tmp/mods" "$here/../files/omci-apply.uc" 2>"$tmp/err"
ok 'not any("remembered" in n for n in a["notes"])' "remembered once"
rm -f "$tmp/state/software.json"

# a configuration image omcid kept: handed over once, again when it changes
mkdir -p "$tmp/state/config-images"
echo one > "$tmp/state/config-images/image4"
echo partial > "$tmp/state/config-images/image4.new"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},'"$FW"'}'
ok 'any("configuration image" in n for n in a["notes"])' "configuration image handed to the TR-069 client (even before a service)"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},'"$FW"'}'
ok 'not any("configuration image" in n for n in a["notes"])' "the same image: not handed over again"
echo second-version > "$tmp/state/config-images/image4"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"eth1","proto":"dhcp"}},'"$FW"'}'
ok 'any("configuration image" in n for n in a["notes"])' "a changed image: handed over again"
rm -rf "$tmp/state/config-images" "$tmp/state/config-images.seen"

# ---- issue #75: a WAN VLAN set by hand survives every boot -----------
dpx() { # python statements over d (the synthetic datapath) -> the state dir
	python3 -I -c 'import json, sys
d = json.load(open(sys.argv[1])); exec(sys.argv[3]); json.dump(d, open(sys.argv[2], "w"))' "$DP" "$tmp/state/datapath.json" "$1"
}
again() { # the next boot: omcid runs the apply script again on the result
	G2425G_CWMP_TEST_ROOT="$tmp/root" G2425G_OMCI_STATE="$tmp/state" G2425G_OMCI_TEST=1 \
		LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$tmp/mods" "$here/../files/omci-apply.uc" 2>"$tmp/err"
}
# an OLT that names no router VLAN (everything passes through, "any"):
# omcid learns no Internet VLAN, and the built-in second WAN passes too
dpx 'd["wan"][0].update(vid=None, device="pon0", omci=True, network_vid=None)
d["wan"][1]["omci"] = True
d["vlans"] = [{"router_vid": "any", "double_tagged": False, "action": "transparent", "network_vid": None, "pcp": "copy", "gem_by_pcp": [267] * 8}]
d["multicast_router_vid"] = None'
# PPPoE on VLAN 977, set by hand in Settings > Internet
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.977","proto":"pppoe","username":"u","password":"p"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0.977" and d["network"]["wan"]["proto"] == "pppoe"' "#75: a VLAN set by hand is kept when the OLT names none"
ok '"g2425g_isp_device" not in d["network"]["wan"]' "#75: the owner's VLAN is not recorded as the OLT's"
ok 'any("VLAN 977, set by hand" in n for n in a["notes"])' "#75: the reason is noted"
ok '"voip" not in d["network"] and "voip" not in d["firewall"]["wan"]["network"]' "#75: no voice VLAN 4052 on another provider's network"
ok 'any("built-in second WAN, not set up" in n for n in a["notes"])' "#75: the reason is noted (second WAN)"
again
again
ok 'd["network"]["wan"]["device"] == "pon0.977" and "voip" not in d["network"] and not a["changed"]["network"]' "#75: still VLAN 977 after two more boots"

# at runtime: the OLT re-provisions (MIB reset, re-registration) and
# omcid runs the apply script again, now with a VLAN learned
dpx 'd["multicast_router_vid"] = None'
again
ok 'd["network"]["wan"]["device"] == "pon0.977" and not a["changed"]["network"]' "#75: a re-apply at runtime keeps VLAN 977 and reloads nothing"

# a learned VLAN that differs from the owner's: the owner's stays
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.977","proto":"pppoe","username":"u"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0.977"' "#75: the owner's VLAN wins over a learned one"
# the owner changed the VLAN the OLT once set: the owner's stays
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.977","proto":"pppoe","username":"u","g2425g_isp_device":"pon0.4051"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0.977" and d["network"]["wan"]["g2425g_isp_device"] == "pon0.4051"' "#75: a VLAN changed by hand after provisioning is kept"
# a VLAN the OLT set itself follows the OLT
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4061","proto":"pppoe","username":"u","g2425g_isp_device":"pon0.4061"}},'"$FW"'}'
ok 'd["network"]["wan"]["device"] == "pon0.4051" and d["network"]["wan"]["g2425g_isp_device"] == "pon0.4051"' "#75: the OLT's own VLAN follows the OLT"

# the second WAN: an OLT rule that names VLAN 4052 sets it up
dpx 'd["vlans"].append({"router_vid": 4052, "double_tagged": False, "action": "transparent", "network_vid": 4052, "pcp": "copy", "gem_by_pcp": [267] * 8})
d["wan"][1]["omci"] = True'
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"}},'"$FW"'}'
ok 'd["network"]["voip"]["device"] == "pon0.4052"' "second WAN named by an OLT rule: set up"
# one the owner set in /etc/config/g2425g-omci: set up without a rule
dpx 'd["multicast_router_vid"] = None'
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"}},"g2425g-omci":{"wan":{".type":"wan",".index":3,"wan2_vlan":"4052"}},'"$FW"'}'
ok 'd["network"]["voip"]["device"] == "pon0.4052"' "second WAN set by the owner: set up"
# a Tata Play pre-configuration image omcid reports before its commit
printf '%s' '{"policy":"emulate","images":[{"instance":2,"version":"PRETSKY001","committed":0,"active":0,"valid":1}]}' > "$tmp/state/software.json"
run '{"network":{"wan":{".type":"interface",".index":0,"device":"pon0.4051","proto":"pppoe","username":"u"}},'"$FW"'}'
ok 'd["network"]["voip"]["device"] == "pon0.4052"' "second WAN on a Tata Play network (image not yet committed): set up"
rm -f "$tmp/state/software.json"
cp "$DP" "$tmp/state/datapath.json"

echo "apply: $passed passed, $failed failed"
[ "$failed" = 0 ]
