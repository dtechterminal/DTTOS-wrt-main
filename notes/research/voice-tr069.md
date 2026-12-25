# Voice configuration and TR-069 SIP provisioning

Status: packaged (`g2425g-voice`, `g2425g-cwmp`, `easycwmp`), in the test
image, **off by default**. Tested on the box against a local ACS simulator
(results in section 8). No ISP ACS has been tried.

Many fibre ISPs never tell the customer the SIP password: the stock ONT gets
it from their ACS over TR-069 (CWMP). This lets the OpenWrt port do the same,
while keeping the ACS away from everything else on the box, and lets the
whole thing be switched off.

## 1. Pieces

| Package | Installs | Size (apk / on flash) |
|---|---|---|
| `g2425g-voice` | `/etc/config/g2425g-voice`, `/etc/init.d/g2425g-voice`, generator `/usr/libexec/g2425g-voice/generate`, model `/usr/share/ucode/g2425g/voice.uc`, rpcd object `cortex.voice` + ACL `cortex-voice` | 17 KB / 48 KB |
| `easycwmp` | `/usr/sbin/easycwmpd` only (EasyCwmp 1.8.6 core + microxml, 6 patches) | 39 KB / 75 KB |
| `g2425g-cwmp` | `/etc/config/g2425g-cwmp`, `/etc/init.d/g2425g-cwmp`, the data model `/usr/sbin/easycwmp` (ucode), the policy/model module `/usr/share/ucode/g2425g/cwmp.uc`, renderer `/usr/libexec/g2425g-cwmp/render`, DHCP hook `/etc/udhcpc.user.d/50-g2425g-cwmp` | 19 KB / 58 KB |

All three are `=y` in `configs/g2425g-test.diffconfig` (about 180 KB of
flash together, everything else they need — libcurl, json-c, ucode modules,
curl, jsonfilter — was already in the image). Asterisk stays `=m`: install it
with `fxs/tools/install-asterisk.sh` (`notes/research/fxs.md` §9.6; sizes in §10).

```
          ACS ──HTTP(S)──► easycwmpd ──JSON lines──► /usr/sbin/easycwmp (ucode)
                 ▲  :7547 CR                          │  guard (mode policy)
                 │                                    │  TR-104 ⇄ UCI mapping
   web UI ──ubus cortex.voice──► UCI g2425g-voice ◄───┘  commit + reload
                                       │
                         /etc/init.d/g2425g-voice → generator
                                       │
                 /var/etc/g2425g-voice/asterisk/*.conf (0600, asterisk)
                                       │
     procd instance: wait for healthy boot → load FXS stack → Asterisk -C …/asterisk.conf
                                       │
                        EN75XX/0 (handset)  +  PJSIP (accounts, LAN softphone)
```

## 2. TR-069 client choice

| | easycwmp 1.8.6 (chosen) | icwmp (iopsys) |
|---|---|---|
| Upstream | pivasoftware, GPL-2.0+, last commit 2019-12 (pinned `6094b867`) | dev.iopsys.eu/bbf/icwmp, active |
| Size | 75 KB daemon (122 KB without MIPS16), links libs already in the image | daemon + `bbfdmd` + data-model micro-services + libopenssl/libmxml/libuuid: several MB |
| Data model | external script over a JSON line protocol: any root, our own mapping | bbfdm plugins, `Device.` root hard-wired (no `InternetGatewayDevice.`) |
| TR-104 | write our own (we need a G-2425G-specific mapping anyway) | ships TR-104v2 for its own voice stack, not Asterisk/UCI |

easycwmp's age is the price; it is small enough to read entirely, and the
parts we rely on are the session engine and the HTTP client (libcurl). Our
patches (`packages/easycwmp/patches/`):

1. build fix for `-fno-common` (GCC ≥ 10);
2. never log parameter values, transfer URLs or debug dumps (the stock
   debug level prints whole SOAP bodies, including `AuthPassword`);
3. read the UCI package from `$EASYCWMP_UCI_CONFDIR`, so its config (with
   the ACS and CR passwords) lives in `/var/run/g2425g-cwmp/uci`, 0600;
4. harden the connection-request listener: refuse to run without
   credentials, 5 s timeouts per client, GET only, bounded header count;
5. **guard hook**: before running any ACS RPC the core asks the data model
   `{"command":"guard","method":…,"parameters":[…],"file_type":…,"delay":…}`
   and runs it only on `{"status":"allow"}`; anything else (deny, no answer,
   crash) becomes a CWMP fault (default 9001, per-parameter 9008 for SPV).
   The core therefore fails closed;
6. write the outcome of each session (`stage`, `result`, time) to
   `$EASYCWMP_STATE_FILE` for the UI;
7. no Inform without an EventCode after each configuration reload (upstream
   armed the Inform timer unconditionally in the software-version check).

icwmp remains the better choice for a full TR-181 device managed by an
ISP; if that is ever wanted, replace `easycwmp` + our script with icwmp +
bbfdm and keep `g2425g-voice` (the UCI model) unchanged.

## 3. Voice model: `/etc/config/g2425g-voice` (0600)

```
config voice 'main'
	option enabled '0'              # 1: generate the Asterisk config
	option config_source 'generated'  # or 'raw': Asterisk uses /etc/asterisk as is
	option region 'us'              # tone set (indications.conf), e.g. uk de fr in
	option sip_port '5060'
	option rtp_start '10000'
	option rtp_end '10200'
	option call_log '1'             # call history (section 7.1); 0: off, both copies deleted
	option call_log_keep '1'        # also keep a copy on flash (survives a reboot)

config line 'line0'                 # FXS port 0 = EN75XX/0
	option enabled '1'
	option callerid_name ''  option callerid_number ''
	option outgoing_account ''      # default: the first enabled account bound here
	option hardware_dtmf '0'  option hotline ''

config account 'sip0'
	option enabled '0'
	option instance '1'             # TR-104 instance number (VoiceProfile.1 / SIP.Client.1)
	option source 'tr069'           # who owns the fields: manual | tr069
	option registrar ''  option registrar_port ''
	option proxy ''  option proxy_port ''
	option outbound_proxy ''  option outbound_proxy_port ''
	option domain ''  option user ''  option auth_user ''
	option password ''  option display_name ''
	option transport 'udp'          # udp | tcp | tls
	option expiry '3600'
	list codec 'alaw'  list codec 'ulaw'   # ulaw alaw g722 g729 g726 gsm ilbc opus
	option dtmf_mode 'rfc4733'      # rfc4733 | inband | info | auto
	option line 'line0'             # line section the account rings / dials from
```

**Provisioning source.** `source` is the default owner of all fields of an
account; `src_<field>` (e.g. `src_password manual`) overrides it per field.
The ACS may only write fields whose owner is `tr069` (else fault 9008), and
may only delete accounts it owns. The web UI marks fields it edits as
`manual` unless told to keep the source. Typical cases:

* ISP-provisioned line: leave `sip0` at `source tr069`, the ACS fills it.
* ISP gives you the registrar but the ACS sends a bad codec list: set
  `src_codec manual` and pick codecs yourself.
* Own SIP provider: `source manual` (or a new account), the ACS cannot touch it.

Also in the file (defaults shown): `main.bind 'lan'` (or `any`), `main.lan_interface 'lan'`, `main.wan_interface 'wan'`, `main.test_extensions '1'` (600 echo, 601 tone), and the LAN softphone:

```
config softphone 'lan_softphone'
	option enabled '0'
	option username 'softphone'
	option password ''              # generated by the service on first enable, never logged
	option extension '100'          # the handset dials this to ring the softphone
	option line_extension '200'     # the softphone dials this to ring the handset
	option line 'line0'
```

**Generator** (`/usr/libexec/g2425g-voice/generate`). The service runs it at boot, on every `g2425g-voice` change (procd reload trigger) and when the LAN/WAN interface comes up. The CWMP data model also runs it after a provisioning session. It validates everything: host names, ports, user parts, no control characters, no `;` injection. It writes to **`/var/etc/g2425g-voice/asterisk/`** (tmpfs, directory 0750 and files 0600, owned by the `asterisk` user):
- `pjsip.conf`, `extensions.conf`, `en75xx.conf`, `rtp.conf`, `modules.conf`, `indications.conf`;
- an `asterisk.conf` that is the stock one with `astetcdir` pointing there. The stock `[directories](!)` is a *template* and Asterisk ignores it, so the generator turns it into a real `[directories]` section; without that, `-C` silently kept using `/etc/asterisk`.

Every other file in `/etc/asterisk` is symlinked. Invalid accounts are skipped with a warning that names the field (never its value). Output is a JSON summary without secrets. Each generated file also `#tryinclude`s `/etc/g2425g-voice/custom/<file>` for local additions.

**Service** (`/etc/init.d/g2425g-voice`, procd, START=95). The service owns the FXS line and Asterisk; details and owner steps are in notes/research/fxs.md §9.6–9.7. When `main.enabled=1`, the firmware is present and Asterisk + chan_en75xx are installed, it starts one instance, `/usr/libexec/g2425g-voice/run`. That instance:
1. waits until bootcount has marked the boot healthy (never during a post-upgrade trial);
2. loads the FXS stack (`g2425g-fxs load voice`) and waits for `/dev/en75xx-fxs0`;
3. execs `asterisk -f -U asterisk -C <generated>/asterisk.conf`.

A flash marker guards against crash loops: when a load does not survive 60 s, the next start refuses to load and reports `fxs-crash-suspected`. On start it takes over from the stock `asterisk` service: it stops and disables it and commits `asterisk.general.enabled=0`. `/etc/asterisk` is **never written**. `config_source=raw` runs the same instance on `/etc/asterisk` instead.

On a config change it re-renders and runs `core reload`. If `en75xx.conf` or `modules.conf` changed, it also reloads `chan_en75xx`, but only while the line is idle. A new LAN/WAN address restarts Asterisk "when convenient", because pjsip cannot rebind. Disabling stops Asterisk and unloads the FXS stack.

**Network exposure.** With `bind lan` (default), SIP (UDP 5060) and RTP bind to the LAN address only. With no SIP account, an ACL permits only the LAN subnet and the outbound registration module is not loaded.

SIP accounts get their own transport bound to the WAN address:
- They register outbound (`qualify_frequency=30` keeps the conntrack/NAT entry open).
- Calls in arrive on that registered flow, and RTP is symmetric in 10000–10200 with `strictrtp=yes`.
- **No firewall rule is added** and no SIP ALG/helper is needed for a public WAN address. Inbound packets to the box's WAN address are answered only through conntrack (established/related).

Limit: a provider that sends media from a different address before the call is answered (early media from a separate media server) may give one-way audio until we send RTP. Behind a NAT upstream of the box this needs the provider's support (rport/symmetric RTP) or an explicit `input_wan` rule for 5060 + the RTP range, which we do not open. With no WAN address, accounts register from the LAN address (warning in the summary).

Dialplan:
- Calls from account *X* ring `EN75XX/<line>` (context `from-<account>`).
- The handset (`line<N>-out`) has 600 echo and 601 tone (unless `test_extensions 0`) and the softphone extension. Every other number dials out through the line's outgoing account (`Dial(PJSIP/${FILTER(0-9*#+,${EXTEN})}@<account>)`) with the account's caller ID. A hotline sends `s` to a fixed number (`immediate=yes`).
- The softphone context has `line_extension` (rings EN75XX/0) and 600/601.

## 4. CWMP: `/etc/config/g2425g-cwmp` (0600)

| Option | Default | Meaning |
|---|---|---|
| `main.mode` | `off` | `off` / `voice-only` / `full` (section 5) |
| `main.allow_firmware_download` | `0` | full mode only: accept `1 Firmware Upgrade Image` |
| `main.voice_only_mgmt` | `0` | voice-only: also allow PeriodicInform* and the CR username/password |
| `main.datamodel` | `igd` | `igd` (InternetGatewayDevice + TR-104 v1) or `device` (Device: + TR-104 v2) |
| `main.interface` | `wan` | logical interface of the ACS link (CR URL, DHCP discovery, restart on ifup) |
| `acs.discovery` | `manual` | `manual` or `dhcp` (option 43, falls back to `acs.url`) |
| `acs.url`, `acs.username`, `acs.password` | empty | ACS endpoint and credentials |
| `acs.periodic_enable`, `acs.periodic_interval`, `acs.periodic_time` | `1`, `3600`, empty | periodic Inform |
| `acs.verify_tls`, `acs.ca_bundle` | `1`, `/etc/ssl/certs/ca-certificates.crt` | HTTPS certificate check |
| `acs.provisioning_code`, `acs.parameter_key` | | kept for `DeviceInfo.ProvisioningCode` / `ManagementServer.ParameterKey` |
| `connreq.port` | `7547` | connection-request listener |
| `connreq.username`, `connreq.password` | generated on first start | the ACS learns them from Inform/GPV only where it may read them; set them here if the ISP dictates them |
| `connreq.lan_source`, `connreq.wan_source` | empty | extra LAN source allowed to reach the port (testing); restrict the WAN side to one source |
| `identity.source` | `ri` | Inform identity: `ri` (vendor ID, model and GPON serial read from the `ri` partition at runtime), `manual`, or `openwrt` (OpenWrt / G-2425G / LAN MAC) |
| `identity.manufacturer`, `oui`, `product_class`, `serial_number`, `model_name` | empty | each one overrides the `ri`/`openwrt` value |

The ISP's ACS usually recognises the box by OUI + ProductClass +
SerialNumber as the stock firmware reported them. `ri` gives the stock
manufacturer (`ALCL`), product class and serial; the stock OUI is not in
`ri` — copy it into `identity.oui` from the stock Inform/TR-069 page if your
ISP checks it.

**ACS discovery by DHCP** (TR-069 Annex F): with `acs.discovery dhcp`, the
udhcpc hook takes sub-option 1 of option 43 on `main.interface` into
`/var/run/g2425g-cwmp/dhcp_acs_url` and reloads the client. The WAN
interface must ask for it:
`uci set network.wan.vendorid=dslforum.org; uci add_list network.wan.reqopts=43`.
There is no WAN yet (GPON is research), so today the URL is set by hand.

**What runs.** `/etc/init.d/g2425g-cwmp` renders easycwmpd's own config
into `/var/run/g2425g-cwmp/uci/easycwmp` (0600) and, only in `voice-only`
or `full` with an ACS URL, starts `easycwmpd` under procd and installs two
fw4 includes:

* `/usr/share/nftables.d/chain-pre/input_wan/30-g2425g-cwmp.nft`:
  `tcp dport 7547 accept` (optionally `ip saddr <wan_source>`);
* `/usr/share/nftables.d/chain-pre/input_lan/30-g2425g-cwmp.nft`:
  accept from `lan_source` if set, then drop the port for the rest of the LAN.

Mode `off`, a missing URL, `stop` or package removal delete both files and
reload fw4. easycwmpd keeps its own small state (last ACS URL, so that a
new URL triggers `0 BOOTSTRAP`; pending TransferComplete) in
`/etc/easycwmp/.backup.xml` (directory 0700); package removal deletes it. `/etc/init.d/g2425g-cwmp show` prints mode, process, firewall
state, listeners and the last session (no secrets).

## 5. Modes and RPC policy

The policy lives in `g2425g.cwmp`'s `guard()` (host tested), is enforced
through the core's guard hook, and is checked again inside the data model's
download/upload/reboot/factory-reset actions.

| RPC | off | voice-only | full |
|---|---|---|---|
| (anything) | client not running | | |
| GetRPCMethods, GetParameterValues/Names/Attributes, Inform | — | allowed (whole tree, secrets read as empty) | allowed |
| SetParameterValues | — | only `…Services.VoiceService.` (+ soft ManagementServer params with `voice_only_mgmt`); one name outside → whole SPV refused, 9001 with per-name 9008 | allowed where writable |
| SetParameterAttributes, AddObject, DeleteObject | — | voice service only, else 9001 | allowed |
| Download | — | 9001 | `3 Vendor Configuration File` (sysupgrade -r backup); `1 Firmware Upgrade Image` only with `allow_firmware_download=1` (9001 otherwise); other types 9003 |
| Upload | — | 9001 | config backup / log |
| Reboot, FactoryReset | — | 9001 | allowed |
| ScheduleInform | — | DelaySeconds ≥ 300, else 9001 (0 → 9003) | DelaySeconds ≥ 1 |
| vendor / unknown RPCs | — | 9001 | passed to easycwmpd (it faults 9000) |

Every refusal is logged to syslog (`g2425g-cwmp: rejected Reboot from the
ACS (fault 9001: …)`, parameter names only), counted in
`/var/run/g2425g-cwmp/rejected` and described in `rejected.json`.

Firmware from an ISP ACS is the ISP's stock image: it would not boot from
slot B, and the boot-count fallback would return to slot A (stock). That is
why firmware Download stays refused even in full mode unless explicitly
allowed; when allowed it goes through `sysupgrade -T` and then `sysupgrade`
(the normal slot-B trial upgrade).

### 5.1 Provision mode (`main.mode provision`)

What the web UI's TR-069 switch (Settings › Management) turns on. The
router takes only what it needs from the ISP and records the rest. The
rule (owner, 2026-12-07): settings the router needs (VoIP, WAN/VLAN
credentials, IPTV) and non-intrusive operations (the ACS's own access,
diagnostics, monitoring reads such as fibre health) are honoured;
intrusive ones (Reboot, FactoryReset, firmware Download, the web UI and
user passwords) are answered as successful and not carried out.

| Category | Parameters taken (IGD, `datamodel igd`) | Device root |
|---|---|---|
| VoIP | `…Services.VoiceService.` (§6) | `Device.Services.VoiceService.` |
| WAN | `WANDevice.{i}.WANConnectionDevice.{j}.WANPPPConnection.{k}.` `Enable`, `ConnectionType`, `Username`, `Password`, `MaxMRUSize`, `NATEnabled`; `…WANIPConnection.{k}.` `Enable`, `ConnectionType`, `AddressingType`, `ExternalIPAddress`, `SubnetMask`, `DefaultGateway`, `DNSServers`, `MaxMTUSize`; on either, vendor `X_*_VlanMuxID` / `X_*_VLANID` (VLAN), `X_*_VlanMux8021p` / `X_*_8021p` (802.1p), `X_*_ServiceList` (role); `WANConnectionDevice.{j}.*LinkConfig.` `X_*_VLANIDMark` / `X_*_802-1pMark` (VLAN/priority of all its connections) | `PPP.Interface.{i}.Enable/Username/Password`, `IP.Interface.{i}.IPv4Address.{j}.AddressingType/IPAddress/SubnetMask`, `Ethernet.VLANTermination.{i}.VLANID` (taken as the VLAN of interface i; LowerLayers is not followed) |
| Management | `ManagementServer.*` (URL, Username/Password, PeriodicInform*, ConnectionRequest*): applied, so the ACS keeps reaching the router; the client reloads its config at the end of the session | same |
| Diagnostics | `IPPingDiagnostics.*`, `TraceRouteDiagnostics.*`: run for real (§5.2) | `IP.Diagnostics.IPPing.*`, `IP.Diagnostics.TraceRoute.*` |
| IPTV | `X_*_MulticastVlan`, `X_*_IGMPEnabled` on a WAN connection; `X_*_IGMPCfg.IgmpMcVlan` / `IgmpMulticastSwitch`; `Services.X_*_IPTV.ProxyEnable` / `SnoopingEnable`; `LANDevice.{i}.X_*_IgmpSnoopingConfig.Enable`; `Layer2Bridging.` (recorded only: a bridged IPTV VLAN needs a LAN port) | `Device.X_*_IGMPCfg.` |

Classification (`g2425g.cwmp` `classify()`, first match wins): voice, Wi-Fi,
IPTV (any IGMP/MLD/multicast/IPTV name, `Layer2Bridging`), firewall and
remote access (`PortMapping`, `WanAccessCfg`, … even under the WAN tree),
DDNS, WAN, management server, passwords/accounts, LAN, routing, QoS, time,
diagnostics, device, other.

**SetParameterValues** never faults in this mode. Each parameter gets a
verdict: `applied` (voice at once; WAN/IPTV stored in `isp_conn` /
`isp_cdev` / `isp_iptv` sections of g2425g-cwmp and turned into network
config at the end of the session), `recorded` (not a wanted category),
`ignored` (wanted but no OpenWrt equivalent), `kept` (a voice field the user
set by hand) or `invalid`. The ACS gets
`SetParameterValuesResponse Status 1` and the new ParameterKey is stored.
Recorded values are kept in `/var/run/g2425g-cwmp/shadow.json` (secrets as
empty strings) and read back by GetParameterValues, so read-after-write
checks pass. SetParameterAttributes on such names is accepted and recorded.
AddObject outside the voice tables returns the next free instance number
(recorded), DeleteObject is answered with Status 1 (WAN connections are
dropped from the stored ISP settings, the rest recorded).

`main.apply_all 1` ("Apply all ISP-pushed settings", default off) also
applies DeviceInfo.ProvisioningCode, Wi-Fi
(`WLANConfiguration.{i}.SSID/Enable/KeyPassphrase/PreSharedKey.1.*`, i = the
i-th wifi-iface) and `Time.NTPServer1..5`. Everything else stays recorded.

End of session (`apply service`): `plan_isp()` maps the stored ISP settings:
the INTERNET connection (or the only one without a ServiceList) → `wan` on
the current WAN port (`pppoe` / `dhcp` / `static`, device `<port>.<vlan>`,
an 8021q `config device` with `egress_qos_mapping 0:<prio>`); a routed IPTV
connection or the multicast VLAN → `iptv` (DHCP on its VLAN, in the wan
zone, firewall rules ISP-IPTV-IGMP / ISP-IPTV-Multicast, igmpproxy upstream);
a VOIP-only connection on its own VLAN → `voip`; TR069-only connections are
left alone. Only differing options are written, unknown options stay. PPPoE
without a user name and static without address leave the WAN untouched. If
the WAN was up and its settings changed, `easycwmp --wan-watch` restores the
previous settings when the WAN is not up again within 3 minutes.

**Firmware Download** (`1 Firmware Upgrade Image`, and any other file type
except a configuration file), whatever `apply_all` says: answered as
installed, never fetched. The guard allows the RPC (`DownloadResponse
Status 1`); when easycwmpd runs the transfer the data model fetches nothing
and reports success, then `apply download` reports the image applied and
restarts the client as after a flash (easycwmpd exits on that path, the
restart runs it with `--boot`). The next session carries `1 BOOT`,
`7 TRANSFER COMPLETE`, `M Download` and `TransferComplete` with FaultCode 0.
SoftwareVersion does not change, so a version-driven upgrade policy may
push again after that boot: a repeat within 6 hours of the last faked one
(`/var/run/g2425g-cwmp/firmware-faked`) gets the earlier answer instead,
fault 9001 "Request denied", a definitive refusal that counts against the
campaign's retry limit, so it cannot loop. (Before 2026-12-07 every push
got 9001.)
The record keeps the file type, size and server host only (never the URL
path or credentials). Note: easycwmpd keeps a pending Download (URL and
credentials) in `/etc/easycwmp/.backup.xml` until its DelaySeconds expire;
that is upstream behaviour. `main.capture_firmware 1` (an owner-only
recovery switch, off) still fetches, never flashes, as described in §4.

**Vendor configuration file** (`3 Vendor Configuration File`): fetched into
`/tmp/g2425g-cwmp-dl` (1 MB limit), read if it is TR-069
ParameterValueStruct XML or `Path = Value` lines, filtered exactly like a
SetParameterValues, then deleted. Other formats are recorded and nothing is
applied. The success reply makes easycwmpd exit (it expects a reboot); procd
restarts it and the TransferComplete (FaultCode 0) goes out then.

**Reboot** is emulated: the client restarts with `1 BOOT` + `M Reboot`, the
router keeps running. **FactoryReset** is emulated the same way, and the
client's state (`/etc/easycwmp/.backup.xml`) is dropped first so it reports
`0 BOOTSTRAP` + `1 BOOT` as after a real reset; no setting changes.
**Upload** is refused (9001): nothing of this router goes to the ACS.

### 5.2 ACS name lookup through the WAN's DNS

An ISP's ACS host name often exists only on the ISP's own DNS servers,
while this router may resolve through DoH, adblock lists or other servers
(`dhcp.@dnsmasq[0].noresolv=1`). With `acs.resolve_via_wan 1` (default) the
init script looks the ACS name up through the DNS servers of
`main.interface` on every start and WAN-up reload, and writes the answer
to `/tmp/hosts/g2425g-cwmp-acs` (dnsmasq `hostsdir`, RAM). dnsmasq reads a
new or rewritten file there at once (inotify); no SIGHUP, which would
reload every list (adblock-fast: 200k+ entries, seconds without DNS on the
LAN). dnsmasq keeps a deleted file's entries until it restarts, so on stop
the file goes but the address may linger for that one name. If those
servers do not answer, the last answer stays; with none the router's own
resolver is used. An ACS given as an address is not looked up.

Tata Play Fiber (tested 2026-12-07, stock settings): TR-069 shares the
PPPoE connection (VLAN 4051, ServiceList `INTERNET,TR069`); the ACS is a
plain-HTTP host name that only the first of the two PPPoE DNS servers
resolves. With the stock URL and username the Inform reaches the ACS and
gets HTTP 401: it needs the ACS password, which the stock configuration
stores encrypted (`ManagementServer.Password`, 25 bytes, not plain base64;
the connection-request password the same way). Nothing was pushed.

### 5.3 Diagnostics and fibre health

IPPing and TraceRoute (TR-098 `InternetGatewayDevice.IPPingDiagnostics.` /
`TraceRouteDiagnostics.`, the stock firmware's names, plus its
`X_ASB_COM_*ResponseTimeDetailed`; TR-181 `Device.IP.Diagnostics.IPPing.` /
`TraceRoute.`) run in provision and full mode. Setting `DiagnosticsState`
to `Requested` stores the request in `/var/run/g2425g-cwmp/diag-<kind>.json`;
after the SetParameterValues `/usr/libexec/g2425g-cwmp/diag <ping|trace>`
runs busybox `ping -q -c N -W s -w s -s size` or `traceroute -n -q tries -w s
-m hops [-t tos]` in the background (repetitions capped at 100, hops at 64,
the host only `[A-Za-z0-9.:_-]`), stores the results and asks easycwmpd for
an Inform with `8 DIAGNOSTICS COMPLETE`. Changing an input in a later
SetParameterValues cancels a result (state `None`), as TR-098 requires; a
run whose request changed meanwhile drops its result. busybox ping has no
DSCP option, so ping DSCP is stored only; traceroute puts it in the TOS byte.

Fibre health, read-only, from `cortex.gpon status` (nothing is modelled
without the GPON stack), under the stock firmware's own names (its
`/usr/etc/datamodel.xml`):
- `InternetGatewayDevice.X_ALU_OntOpticalParam.` (Nokia; strings):
  `Status`, `RXPower`, `TXPower` (dBm), `TransceiverTemperature` (°C),
  `SupplyVottage` (V, stock spelling), `BiasCurrent` (mA), thresholds.
  The stock format of these strings is not verified; two decimals here.
- `InternetGatewayDevice.WANDevice.1.X_CT-COM_GponInterfaceConfig.`
  (integers, China Telecom / SFF-8472 units: power 0.1 µW, temperature
  1/256 °C, supply 100 µV, bias 2 µA; `Status` Up / Initializing /
  NoSignal / Disabled).
- TR-181 `Device.Optical.Interface.1.` (`OpticalSignalLevel`,
  `TransmitOpticalLevel` in 0.001 dBm).

Record: `/var/run/g2425g-cwmp/pushed.log` (tmpfs, last 500 entries, values
only for non-secret names, at most 64 characters) and
`/etc/g2425g-cwmp/pushed-summary.json` (0600: counts per category and
result, the last 30 names, the last 5 firmware pushes; no values). syslog
gets counts and names only. `cortex.voice status` returns both as
`cwmp.pushed`; Settings › Management shows them.

## 6. Parameter mapping

Instances follow the account's `instance` option. Writable unless noted;
passwords always read back as an empty string.

### InternetGatewayDevice (TR-098 + TR-104 v1), `datamodel igd`

Prefix `InternetGatewayDevice.Services.VoiceService.1.VoiceProfile.{i}.`

| Parameter | UCI |
|---|---|
| `Enable` (Enabled/Quiescent/Disabled) | `account.enabled` |
| `Region` (ISO 3166 alpha-2) | `main.region` (shared) |
| `DTMFMethod` (InBand/RFC2833/SIPInfo) | `dtmf_mode` |
| `X_G2425G_Codecs` (e.g. `G.711ALaw,G.711MuLaw`) | `codec` list |
| `SIP.ProxyServer`, `…Port`, `…Transport` | `proxy`, `proxy_port`, `transport` |
| `SIP.RegistrarServer`, `…Port`, `…Transport` | `registrar`, `registrar_port`, `transport` |
| `SIP.UserAgentDomain` | `domain` |
| `SIP.OutboundProxy`, `…Port` | `outbound_proxy`, `outbound_proxy_port` |
| `SIP.RegisterExpires` | `expiry` |
| `Line.1.Enable` | `enabled` |
| `Line.1.DirectoryNumber`, `Line.1.SIP.URI` | `user` (a `sip:user@domain` URI also sets `domain`) |
| `Line.1.SIP.AuthUserName` / `AuthPassword` | `auth_user` / `password` |
| `Line.1.CallingFeatures.CallerIDName` | `display_name` |
| `Line.1.Status` (read-only) | Asterisk registration: Up/Registering/Error/Disabled |
| `Line.1.PhyReferenceList` (read-only) | the bound FXS line |

`VoiceProfile.` is a table: AddObject creates account `sipN` (source
`tr069`, disabled, bound to `line0`), DeleteObject removes an ACS-owned one.
`Capabilities.*`, `DeviceInfo.*`, `DeviceSummary` and `ManagementServer.*`
(URL, credentials, PeriodicInform*, ParameterKey, ConnectionRequest*) are
also present.

### Device (TR-181 + TR-104 v2), `datamodel device`

Prefix `Device.Services.VoiceService.1.`

| Parameter | UCI |
|---|---|
| `SIP.Network.{i}.ProxyServer/Port/Transport`, `RegistrarServer/Port/Transport`, `UserAgentDomain`, `OutboundProxy/Port`, `RegisterExpires`, `X_G2425G_Codecs` | as above (one Network per account) |
| `SIP.Client.{i}.Enable` | `enabled` |
| `SIP.Client.{i}.AuthUserName` / `AuthPassword` | `auth_user` / `password` |
| `SIP.Client.{i}.RegisterURI` (`sip:user@domain`) | `user` + `domain` |
| `SIP.Client.{i}.X_G2425G_DisplayName`, `X_G2425G_Line` | `display_name`, `line` |
| `SIP.Client.{i}.Status` (read-only) | registration |
| `VoIPProfile.{i}.DTMFMethod` | `dtmf_mode` |
| `CallControl.Line.{i}.Enable/DirectoryNumber/Provider/Status` | line binding |
| `POTS.Region`, `POTS.FXS.1.Name` | `main.region` |

`SIP.Client.` is the table for Add/DeleteObject. One root is active at a
time (`main.datamodel`); names under the other root fault 9005.

Values are validated exactly like web-UI input (`voice.uc`): bad values
fault 9007, read-only 9008, unknown 9005, and any fault rolls back the whole
SetParameterValues (TR-069 atomicity). Accepted sets are committed at the
end of the RPC; at the end of the session `/etc/init.d/g2425g-voice reload`
regenerates the Asterisk config and reloads Asterisk if it runs.
`/var/run/g2425g-cwmp/provisioning.json` records the last change (names and
account ids, no values).

## 7. Web UI API: ubus `cortex.voice` (ACL group `cortex-voice`)

Reads need `cortex.voice status`; writes need the write group (which also
grants `uci apply/confirm/rollback` and write — not read — access to the
`g2425g-voice` and `g2425g-cwmp` packages, so passwords cannot be read back
through `uci get`).

`status {}` →

```
{ voice: { installed, enabled, config_source, region, sip_port, rtp_start, rtp_end, generated,
           asterisk: { installed, enabled, running, uses_generated } },
  service: { installed, enabled, running, state, detail, since, firmware_missing[],
             line_device, lan_ip, wan_ip, warnings[] },
  softphone: { configured, enabled, username, password_set, extension, line_extension,
               server, port, transport },
  accounts: [ { id, enabled, instance, registrar, registrar_port, proxy, proxy_port,
                outbound_proxy, outbound_proxy_port, domain, user, auth_user, display_name,
                transport, expiry, codec[], dtmf_mode, line, source,
                password_set, sources{field: manual|tr069}, errors[],
                registration: { state, server, expires } | null } ],
  call_log: { enabled, keep, available, seen, missed, total },
  lines: [ { id, device: "EN75XX/0", enabled, callerid_name, callerid_number,
             outgoing_account, hardware_dtmf, hotline,
             hook: "on-hook"|"off-hook"|null, state: <chan_en75xx state>|null } ],
  cwmp: { installed, mode, allow_firmware_download, voice_only_mgmt, datamodel, interface,
          acs: { discovery, host, scheme, username_set, password_set, periodic_enable,
                 periodic_interval, verify_tls, ca_bundle, dhcp_host },
          connreq: { port, username_set, password_set, lan_source },
          identity: { source }, running, firewall,
          last_inform: { time, stage, result, retry_count } | null,
          last_provisioning: { time, event, parameters[], count, accounts[] } | null,
          rejected: <count>, last_rejected: { time, method, fault, reason, parameters[], count } | null } }
```

Only the ACS **host** is returned, never the URL path, user names or
passwords.

`service` is the procd service `/etc/init.d/g2425g-voice`:
* `enabled` = `g2425g-voice.main.enabled`.
* `running` = the procd instance is up. It is also true while the instance waits for a healthy boot; `state` tells which.
* `firmware_missing` = the names of the missing files in `/lib/firmware/airoha-voice/` (`DXS_FW.bin`, `DXS_BBD_IBB12.bin`). Empty means both are present.
* `line_device` = `/dev/en75xx-fxs0` exists.
* `lan_ip`/`wan_ip`/`warnings` come from the last render.
* `state` (with a human `detail`):

| state | meaning |
|---|---|
| `disabled` | `main.enabled=0` |
| `waiting-for-healthy-boot` | the instance waits for bootcount before loading the FXS stack |
| `starting` | loading the FXS stack |
| `running` | Asterisk started on the line |
| `firmware-missing` | `detail` lists the files; not started (logged once per boot) |
| `no-asterisk` | Asterisk or asterisk-chan-en75xx not installed |
| `fxs-dt-disabled` | image without the FXS device-tree nodes |
| `fxs-failed` | loading the stack failed or the device did not appear |
| `fxs-crash-suspected` | the last load did not survive (reset); `/etc/init.d/g2425g-voice retry`, or disable and enable again |
| `stopped` | stopped by hand (`/etc/init.d/g2425g-voice stop`) |
| `failed` | the generator failed |
| `unknown` | enabled, but no state file yet |

`voice.asterisk.enabled` is the stock `asterisk` service, which g2425g-voice
turns off when it starts. `uses_generated` = our instance runs on the
generated config.

Writers (all take `commit` (bool, default false)). Without `commit` the
change is staged in the caller's rpcd session exactly like LuCI form changes,
to be applied with `uci apply` (rollback-protected) or `uci commit`; with
`commit: true` they commit at once. Reply: `{ ok: true, staged, session }` or
`{ ok: false, error, fields: { name: message } }`. Note: LuCI's "unsaved
changes" counter only counts the configs it knows; call `uci changes` for
these two.

| Method | Arguments |
|---|---|
| `set_mode` | `mode` (off/voice-only/provision/full), `allow_firmware_download` bool, `voice_only_mgmt` bool, `apply_all` bool |
| `set_acs` | `url`, `username`, `password` (empty = keep), `periodic_enable`, `periodic_interval` (60–604800), `verify_tls`, `ca_bundle`, `discovery`, `provisioning_code`, `cr_port`, `cr_username`, `cr_password`, `lan_source`, `datamodel`, `interface`, `identity { source, manufacturer, oui, product_class, serial_number, model_name }` |
| `set_acs_preset` | `preset` (`jio`: `serial`, `password` of the old box; `hathway`: `username`, `password`), `interface`. Address and rules: voice.uc `cwmp_preset()`. `hathway` without a login takes the one `CWMP_STOCK_DIR/hathway` prints, on a router whose own stock firmware has it. The login is one per box model, so it is in no repository. Checked against a stand-in ACS, not Hathway's |
| `set_account` | `id` (new id creates the account with the next instance, `source manual`, `line0`), `enabled`, `registrar`, `registrar_port`, `proxy`, `proxy_port`, `outbound_proxy`, `outbound_proxy_port`, `domain`, `user`, `auth_user`, `password` (empty = keep), `clear_password`, `display_name`, `transport`, `expiry`, `codec[]`, `dtmf_mode`, `line`, `source`, `sources{}`, `keep_source` (edited fields become `src_<f> manual` unless `keep_source` or listed in `sources`) |
| `del_account` | `id` |
| `set_voice` | `enabled`, `config_source`, `region`, `sip_port`, `rtp_start`, `rtp_end`, `bind` (lan/any), `test_extensions` bool, `lan_interface`, `wan_interface`, `call_log` bool, `call_log_keep` bool |
| `set_service` | `enabled` (bool, required): `g2425g-voice.main.enabled`. Committed, procd starts the service (FXS stack + Asterisk) or stops it and unloads the stack |
| `set_softphone` | `enabled`, `username`, `extension` (dialled from the handset), `line_extension` (dialled from the softphone to ring the handset), `regenerate_password` bool. The password is generated by the service on first enable; it is never returned (read it on the box: `uci get g2425g-voice.lan_softphone.password`) |
| `set_line` | `id`, `enabled`, `callerid_name`, `callerid_number`, `outgoing_account`, `hardware_dtmf`, `hotline` |
| `inform` | — (asks the running client for a session now) |

Committing through rpcd fires procd's reload triggers, so `g2425g-voice`
regenerates and `g2425g-cwmp` restarts/stops on its own.

### 7.1 Call log

Asterisk's CDRs, one CSV line each, go to `/var/log/g2425g-voice/calls.csv`
(tmpfs). The generator renders `cdr.conf` (`unanswered=yes`) and
`cdr_custom.conf`; the module is `cdr_custom` from the add-on's
`asterisk-cdr` package. The line format is `1,` followed by
`voice.CALL_LOG_FIELDS`: start, answer and end as epoch seconds, then billsec,
disposition, clid, src, dst, dcontext, channel, dstchannel, lastapp, uniqueid,
linkedid and sequence.

A call leaves one CDR per pair of channels. An incoming call that rings the
phone port and two Web Phone tabs leaves three, all with the call's
`linkedid`. `voice.call_list()` rebuilds the calls from those groups:
* The first channel (`uniqueid == linkedid`) decides the direction. An
  account's endpoint means incoming; the line, `webphone` or `softphone`
  means outgoing. It is `internal` when only local phones or the echo/tone
  tests took part.
* The ANSWERED record's `dstchannel` says which phone took the call.
* An incoming call nobody answered is `missed`.
* Lifting the handset and putting it down without dialling (dst `s`, no
  peer) is not a call.

`/usr/libexec/g2425g-voice/calllog`:
* At service start: brings the flash copy (`/etc/g2425g-voice/calls.csv`,
  0600) back, or with `call_log=0` deletes both copies.
* At stop, and hourly as the procd instance `calllog`: trims the log to
  1000 lines and copies it to flash only when it changed.

| Method | ACL | Arguments / reply |
|---|---|---|
| `call_log` | read | `limit` (1–200) → `{ ok, enabled, keep, available, seen, missed, total, calls: [ { id, time, direction: in/out/internal, answered, status: answered/missed/busy/no-answer/failed/congestion, number, name, duration, account, device: line0/webphone/softphone/null } ] }`, newest first |
| `call_log_seen` | write | marks the missed calls up to the newest one as seen (`/var/run/g2425g-voice/calls.seen`); `missed` counts the ones after it |
| `clear_call_log` | write | deletes both copies |

`available` is false when the add-on has no `cdr_custom.so` (older than the
call log). Reinstall the add-on of the release to fix it.

## 8. Tests

Host (no box): `packages/g2425g-voice/tests/run.sh` (generator fixtures →
expected files, validation, escaping, no secret in output: 107 checks) and
`packages/g2425g-cwmp/tests/run.sh` (policy matrix and both data models
against an in-memory store: 233 checks). Both need only the OpenWrt
tree's host `ucode`. The CWMP runner also rejects regex repetition counts
above 255: musl (the target) refuses them at compile time, glibc (the
host) does not, which once made `set_acs` fail only on the box.

Policy matrix printed by the test:

```
RPC                          voice-only full       full+fw   
GetRPCMethods                allow      allow      allow     
GetParameterValues root      allow      allow      allow     
GetParameterNames            allow      allow      allow     
SPV voice                    allow      allow      allow     
SPV ManagementServer.URL     9001       allow      allow     
SPV mixed voice + LAN        9001       allow      allow     
SPV prefix trick             9001       allow      allow     
SPV Device root in igd       9001       allow      allow     
SPV PeriodicInformInterval   9001       allow      allow     
SPA voice                    allow      allow      allow     
SPA DeviceInfo               9001       allow      allow     
AddObject voice profile      allow      allow      allow     
AddObject WAN                9001       allow      allow     
DeleteObject voice           allow      allow      allow     
DeleteObject other           9001       allow      allow     
Download firmware            9001       9001       allow     
Download config              9001       allow      allow     
Download tone file           9001       9003       9003      
Upload config                9001       allow      allow     
Upload log                   9001       allow      allow     
Reboot                       9001       allow      allow     
FactoryReset                 9001       allow      allow     
ScheduleInform 0 s           9003       9003       9003      
ScheduleInform 5 s           9001       allow      allow     
ScheduleInform 600 s         allow      allow      allow     
ScheduleInform no delay      9003       9003       9003      
unknown vendor RPC           9001       allow      allow     
```

On the box: `packages/g2425g-cwmp/tests/acs_sim.py` is a small ACS (stdlib
Python) that answers Inform and plays a scenario of RPCs
(`tests/scenarios/*.json`, fake data only). Procedure used:

```
# PC (192.168.1.100 here)
./acs_sim.py --listen 127.0.0.1:7557 --scenario scenarios/e2e-igd.json --log acs.log
ssh -N -R 127.0.0.1:7557:127.0.0.1:7557 root@192.168.1.254 &
# box
uci set g2425g-cwmp.main.mode=voice-only
uci set g2425g-cwmp.main.interface=lan
uci set g2425g-cwmp.acs.url=http://127.0.0.1:7557/
uci set g2425g-cwmp.connreq.lan_source=192.168.1.100
uci commit g2425g-cwmp && /etc/init.d/g2425g-cwmp restart
# PC: connection request with the generated credentials
python3 -c 'import acs_sim; print(acs_sim.connection_request("http://192.168.1.254:7547/", USER, PASS))'
```

`e2e-igd.json` holds four sessions: the voice-only RPC set, one GPV for the
connection-request session, then a full-mode set (switch the mode before the
third Inform). `full-mgmt-igd.json` checks a ManagementServer write in full
mode. With an ACS on the LAN that the box can reach directly, use
`--listen <pc-ip>:7557` and that URL instead of the tunnel.

The PC's own firewall blocks inbound connections, so the box reached the
simulator through an SSH reverse tunnel (`ssh -R 127.0.0.1:7557:127.0.0.1:7557`,
ACS URL `http://127.0.0.1:7557/`); the connection request went from the PC
to the box's LAN address, through the `lan_source` rule. Results
(2026-12-01, test image r38665+11, fake data only):

| Check | Result |
|---|---|
| mode off after install | no `easycwmpd`, nothing on :7547, no `/usr/share/nftables.d/chain-pre` |
| voice-only start | easycwmpd up, :7547 listening, `input_lan` has accept-from-test-source + drop, `input_wan` accept; first Inform `0 BOOTSTRAP, 1 BOOT` with the `ri` identity |
| SPV of 9 voice params (registrar, port, domain, outbound proxy, auth user, password, URI, caller-ID name, Enable) | `Status 1`; UCI `sip0` updated, `/etc/config/g2425g-voice` still 0600; GPV reads the values back, `AuthPassword` empty |
| SPV `ManagementServer.URL` / voice + `LANDevice…SSID` / `DeviceInfo.ProvisioningCode` | Fault 9001 with per-parameter 9008; the voice half of the mixed SPV not applied |
| AddObject `VoiceProfile.` → instance 2, GPN lists it, DeleteObject `VoiceProfile.2.` | OK |
| AddObject WLAN, DeleteObject Layer3Forwarding, SPA on DeviceInfo | 9001 |
| Download firmware, Download config, Upload log, ScheduleInform 5 s, FactoryReset, Reboot | all 9001; uptime kept increasing (no reboot), counter `rejected` = 12 for the session, each logged once without values |
| GPV `AuthPassword`, `ManagementServer.Password`, `ConnectionRequestPassword` | empty strings |
| syslog after the session | 0 occurrences of the test password |
| connection request: wrong credentials / digest with the generated ones | 401 / 200, followed by an Inform `6 CONNECTION REQUEST` |
| generator with `main.enabled=1` staged (Asterisk untouched) | `/var/etc/g2425g-voice/asterisk/` 0750 root:asterisk, files 0600 asterisk; `pjsip.conf` registers `sip:1000@sip.example.invalid` via `sip:proxy.example.invalid:5060\;lr`; dialplan `from-sip0` → `EN75XX/0`, `line0-out` → `PJSIP/…@sip0`; after `uci revert` the directory is removed |
| service on the box (2026-12-01, image r38665+13, g2425g-voice r6, Asterisk 23.2.2 apks: overlay 7.5 MB used of 12.4) | `/etc/g2425g-commit-pending` present: the service reports `waiting-for-healthy-boot` and loads no module; marker removed: stack loaded and Asterisk up within 20 s |
| | `core show settings`: configuration directory `/var/etc/g2425g-voice/asterisk`; `en75xx show lines`: line 0 PEF32001 on-hook idle, context `line0-out`; only listener `udp 192.168.1.254:5060` |
| | fake account (`sip.example.invalid`, user 1000): `pjsip show registrations` shows `sip0/sip:sip.example.invalid:5060 sip0-auth Unregistered`; the fake password is in no log, status or file except the 0600 config and generated pjsip.conf |
| | LAN softphone (`tests/sip_probe.py`): REGISTER 401 → 200 (wrong password 401 → 401); INVITE 200 → 100, 180 (handset rings), CANCEL → 487; 600 → 200 (echo), BYE 200; 601 → 200 (PlayTones), BYE 200 |
| | `set_service {enabled:false, commit:true}` → Asterisk stopped, FXS stack unloaded; with the init script disabled and the service unregistered, `set_service {enabled:true, commit:true}` enables and starts it (line up in 2 s) |
| | `cortex.voice status`: `service {state: running, firmware_missing: [], line_device: true, lan_ip}`, `softphone {password_set: true, …}`, `lines[0] {hook: on-hook, state: idle}`, account `registration {state: unregistered}` |
| sysupgrade (2026-12-01 13:11 UTC, image r38665+16 with Asterisk built in via configs/local.diffconfig, config kept, `main.enabled=1`) | logread: 13:12:26 `g2425g-voice: waiting for the boot to be marked healthy` → 13:14:04 `bootcount: upgrade healthy, slot B committed again` → 13:14:11 `boot is healthy`, FXS stack loaded (stage voice passed) → 13:14:12 Asterisk started. w0 commit 1, w4 0; no Call Trace/Oops/BUG/soft lockup; softphone REGISTER 200, 200 → 180/487, 600 and 601 → 200; overlay 7.7 MB free of 8.3 (rootfs 11.8 MB) |
| full mode: Download firmware | 9001 (`allow_firmware_download=0`) |
| full mode: SPV `PeriodicInformInterval=7200` | accepted, client config re-rendered and reloaded, one session only (patch 007 removed a stray Inform without EventCode) |
| full mode: SPV on an unmodelled object | 9003 with 9005 |
| `cortex.voice set_acs`/`set_mode` with `commit:true` | procd trigger started the client; `status` shows host only, no secret fields |
| `cortex.voice set_account` without commit | staged only (`uci changes`), source of the edited field set to `manual`; invalid registrar → `{ok:false, fields:{registrar:…}}` |
| `set_mode off` | easycwmpd stopped, :7547 closed, `nft list ruleset` has no g2425g rule, include files removed |

The box was left with mode `off`, the shipped `g2425g-cwmp` and
`g2425g-voice` configs, no `/etc/easycwmp`, no firewall include, Asterisk
not running and hostname `G-2425G`.

Note: rpcd calls without a session (`ubus call` as root) stage into the
default `/tmp/.uci` delta, visible to `uci changes`; the web UI always
passes its session.

## 9. How the owner uses it

**ISP provisioning (the usual case).** Find the ACS URL (and ACS
credentials if any) the ISP uses — from the stock firmware's TR-069 page or
the ISP — and the identity the ISP's ACS expects (normally the stock one,
`identity.source ri`, plus `identity.oui`). Then:

```
uci set g2425g-cwmp.acs.url='https://acs.isp.example/…'
uci set g2425g-cwmp.acs.username='…'; uci set g2425g-cwmp.acs.password='…'
uci set g2425g-cwmp.main.mode='voice-only'
uci set g2425g-voice.main.enabled='1'
uci commit
/etc/init.d/g2425g-cwmp restart
```

(or the same through the web UI / `cortex.voice`). The ACS fills `sip0`;
`logread -e g2425g-cwmp` shows what it changed and what it was refused.
Asterisk must be installed and enabled (`asterisk.general.enabled=1`). Once
the account is in, you may switch the mode back to `off`: the SIP account
stays in UCI (the ISP may rotate passwords later, though).

**Manual.** Leave `g2425g-cwmp` off, set `source manual` on the account
and fill it (web UI or `uci`), `g2425g-voice.main.enabled=1`.

**Hand-written Asterisk config.** `g2425g-voice.main.config_source=raw`
(or `enabled=0`): Asterisk uses `/etc/asterisk` untouched.

**Turning it off completely.** `uci set g2425g-cwmp.main.mode=off; uci
commit g2425g-cwmp; /etc/init.d/g2425g-cwmp restart` (or
`cortex.voice set_mode {mode:"off", commit:true}`): easycwmpd stops, the CR
port closes, the nft includes are removed and fw4 reloads; nothing runs at
boot. Check with `/etc/init.d/g2425g-cwmp show` or `netstat -ltn | grep
7547`. To remove the code as well: `apk del g2425g-cwmp easycwmp`, or drop
the three `CONFIG_PACKAGE_` lines from the diffconfig.

## 10. Limits / to do

* No WAN exists yet; DHCP discovery and the WAN firewall rule are untested
  beyond host checks of the option-43 parser.
* Only the parameters above are modelled; no TR-098 LAN/WAN/WLAN objects
  (the ACS sees the box as voice-only even in full mode, which is intended).
* chan_en75xx has no caller-ID generation to the handset and no reload; the
  service reloads the module only when `en75xx.conf` changes and the line is idle.
* **Asterisk stays `=m` in every build (decision 2026-12-01).** The apks from the
  local build add up as follows:

  | Group | Packages | Size |
  |---|---|---|
  | Asterisk itself | asterisk 954 KB, asterisk-pjsip 537 KB, res-rtp-asterisk 72 KB, res-sorcery, res-http-websocket, res-pjproject, chan-en75xx 15 KB, codec-alaw/ulaw, bridge-simple, app-playtones 2.6 KB | about 1.6 MB |
  | libraries the image lacks | libpj* | about 730 KB |
  | | libopenssl3 | 1.74 MB |
  | | libsqlite3-0 | 559 KB |
  | | libxml2-16 | 399 KB |
  | | libncurses6, libedit, libcap, libuuid, terminfo, libatomic, libstdcpp6 | about 0.3 MB+ |

  That is **about 5.3 MB of apks**, and about 7 MB of overlay once installed.
  - Release: that would be about 40% of the 13 MB free-flash budget.
  - Dev/owner builds: `=y` there would make the dev package set differ from release (ci/build.sh checks that the `=y` set is the same) and would test a different image from the one users get.
  - The owner box has room in the overlay (3.3 MB free after install), and `fxs/tools/install-asterisk.sh` puts it back after a sysupgrade, which removes installed packages.

  Revisit this if Asterisk is ever built without OpenSSL/sqlite (e.g. `res_crypto` and astdb off).
* The LAN softphone and the handset only reach each other and 600/601; there is no
  voicemail, call waiting, or transfer.
* Value-change notifications (SetParameterAttributes) are supported for
  non-secret parameters, checked at each session.
* easycwmp upstream is unmaintained; the patches above are ours to carry.
