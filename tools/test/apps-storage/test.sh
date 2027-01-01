#!/bin/sh
# Host test for configs/files/usr/sbin/g2425g-apps (room for apps on stock's
# "data" partition) and sysupgrade's hook. mount, ubiattach, apk, uci and
# logger are stand-ins on a made-up root; nothing here touches a router.
#
#   tools/test/apps-storage/test.sh
#
# With BUSYBOX=/path/to/busybox the script runs in its ash with its applets.
. "$(dirname "$0")/../apart.sh"
set -u
export LC_ALL=C	# the order of sort, as on the router
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
SCRIPT=$TOP/configs/files/usr/sbin/g2425g-apps
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-apps.XXXXXX")
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }
yes() { w=$1; shift; if "$@"; then ok "$w"; else bad "$w"; fi; }
no()  { w=$1; shift; if "$@"; then bad "$w"; else ok "$w"; fi; }

mkdir -p "$T/bin"
if [ -n "${BUSYBOX:-}" ]; then
	SH="$BUSYBOX sh"
	for a in $("$BUSYBOX" --list); do ln -s "$BUSYBOX" "$T/bin/$a"; done
	rm -f "$T/bin/mount" "$T/bin/umount" "$T/bin/logger" "$T/bin/sleep"
else
	SH=sh
fi
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod 755 "$T/bin/$1"; }
stub logger 'shift 2; echo "$*" >> "$R/logger"'
stub sleep 'echo "$1" >> "$R/sleeps"; [ ! -e "$R/online-later" ] || { rm "$R/online-later"; rm -f "$R/offline"; }'
stub uci '[ -e "$R/uci-off" ] && echo 0; exit 0'
stub ubiattach 'mkdir -p "$R/sys/ubi/ubi1" "$R/sys/ubi/ubi1_0"; echo "$2" > "$R/sys/ubi/ubi1/mtd_num"; echo 1 > "$R/sys/ubi/ubi1/volumes_count"; echo datas > "$R/sys/ubi/ubi1_0/name"'
# the volume lives in $R/vol; an overlay is only written down
stub mount 'for x; do :; done
case "$2" in
ubifs) [ -e "$R/nomount" ] && exit 1; rmdir "$x" && ln -s "$R/vol" "$x" ;;
overlay) [ "$x" = "$R/$(cat "$R/nooverlay" 2>/dev/null)" ] && exit 1; echo "g2425g-apps $x overlay $4" >> "$R/mounts" ;;
esac'
stub umount 'if [ -L "$1" ]; then rm "$1"; mkdir "$1"; else grep -v " $1 " "$R/mounts" > "$R/m2"; mv "$R/m2" "$R/mounts"; fi'
# apk: $R/feed names what the feeds have, $R/etc/apk/world what is asked for
stub apk 'echo "$*" | sed "s/ --wait 600//" >> "$R/apk"
c=$1; shift; [ "$1" = --wait ] && shift 2
case "$c" in
update) [ ! -e "$R/offline" ] ;;
fix) [ ! -e "$R/offline" ] ;;
search) grep -x "$2" "$R/feed" || grep -x "$2" "$R/broken" 2>/dev/null || exit 1 ;;
add) [ ! -e "$R/offline" ] || exit 1; for p; do grep -qx "$p" "$R/feed" || exit 1; done; for p; do grep -qx "$p" "$R/etc/apk/world" || echo "$p" >> "$R/etc/apk/world"; done ;;
del) shift; for p; do grep -vx "$p" "$R/etc/apk/world" > "$R/w2"; mv "$R/w2" "$R/etc/apk/world"; done ;;
esac'

fresh() {
	R=$T/$1; export R APPS_ROOT=$R APPS_MOUNTS=$R/mounts STOCK_PROC_MTD=$R/mtd STOCK_SYS=$R/sys
	mkdir -p "$R/tmp" "$R/vol/lxc" "$R/overlay/upper/usr" "$R/rom/usr" "$R/rom/www" "$R/rom/etc/apk" "$R/rom/lib/apk/db" "$R/lib/apk/db" "$R/etc/apk" "$R/usr" "$R/www" "$R/lib/g2425g" "$R/sys/mtd/mtd14" "$R/sys/ubi/ubi0"
	cp "$TOP/configs/files/lib/g2425g/stock-volume.sh" "$TOP/configs/files/lib/g2425g/bootflag.sh" "$R/lib/g2425g/"
	G2425G_SYS_MTD=$R/sys/mtd; export G2425G_SYS_MTD
	printf 'dev:    size   erasesize  name\nmtd14: 06e00000 00020000 "data"\n' > "$R/mtd"
	echo 0x400 > "$R/sys/mtd/mtd14/flags"; echo 4 > "$R/sys/ubi/ubi0/mtd_num"
	printf 'busybox\nluci\nlibc=1.2.6-r1\nkernel=6.18.71~0abc-r1\n' > "$R/rom/etc/apk/world"; cp "$R/rom/etc/apk/world" "$R/etc/apk/world"
	printf 'P:busybox\nV:1\n\nP:luci\nV:1\n' > "$R/rom/lib/apk/db/installed"; cp "$R/rom/lib/apk/db/installed" "$R/lib/apk/db/installed"
	printf 'nano\nhtop\ntcpdump\n' > "$R/feed"
	: > "$R/mounts"; : > "$R/apk"; : > "$R/tmp/g2425g-boot-healthy"
}
g() { PATH="$T/bin:$PATH" $SH "$SCRIPT" "$@"; }
# a restart: the mounts and /tmp go
again() { rm -rf "$R/tmp" "$R/sys/ubi/ubi1" "$R/sys/ubi/ubi1_0"; mkdir -p "$R/tmp"; : > "$R/mounts"; : > "$R/apk"; : > "$R/tmp/g2425g-boot-healthy"; }
boot() { g mount; }
state() { g status | cut -f1; }

# ---- the first start
fresh first; boot
eq "on" "$(state)" on
eq "over /usr, /www and /opt" "$(cut -d' ' -f2 "$R/mounts" | sed "s#$R##" | tr '\n' ' ')" '/usr /www /opt '
yes "/usr: the root's own changes, then the image's" grep -q "lowerdir=$R/overlay/upper/usr:$R/rom/usr,upperdir=$R/tmp/g2425g-apps/openwrt/usr/upper,workdir=$R/tmp/g2425g-apps/openwrt/usr/work" "$R/mounts"
yes "/www: the image's" grep -q "lowerdir=$R/rom/www,upper" "$R/mounts"
yes "stock's folder stays" [ -d "$R/vol/lxc" ]
eq "both sides have the id" "$(cat "$R/overlay/.g2425g-apps-id")" "$(cat "$R/vol/openwrt/id")"
eq "a start is counted" "$(cat "$R/overlay/.g2425g-apps-tries")" 1
g settle
no "and no longer once healthy" [ -e "$R/overlay/.g2425g-apps-tries" ]
eq "nothing to put back: apk isn't asked" "$(cat "$R/apk")" ''
boot; eq "mounted once only" "$(wc -l < "$R/mounts" | tr -d ' ')" 3

# ---- the next start keeps the apps
echo x > "$R/vol/openwrt/usr/upper/nano"; printf 'nano\nhtop>1.0\n' >> "$R/etc/apk/world"
again; boot; g settle
yes "the next start: the files are still there" [ -e "$R/vol/openwrt/usr/upper/nano" ]
eq "and apk isn't asked" "$(cat "$R/apk")" ''
eq "list: what was added" "$(g list | tr '\n' ' ')" 'nano htop '
echo asterisk >> "$R/etc/apk/world"; echo asterisk > "$R/lib/g2425g/voice-addon-packages"
eq "list: not the voice add-on" "$(g list | tr '\n' ' ')" 'nano htop '
mkdir -p "$R/lib/cortex"; echo cortex-new >> "$R/etc/apk/world"; echo cortex-new > "$R/lib/cortex/packages"
eq "list: not what a Cortex update brought" "$(g list | tr '\n' ' ')" 'nano htop '

# ---- sysupgrade: the root is new, the settings come with the list
init() { mkdir -p "$R/etc/init.d"; printf '#!/bin/sh\necho "%s $1" >> "$R/services"\n[ "$1" != enabled ] || [ -e "$R/on-%s" ]\n' "$1" "$1" > "$R/etc/init.d/$1"; chmod 755 "$R/etc/init.d/$1"; }
init vpnd; init shared; : > "$R/on-shared"
g backup > "$R/etc/g2425g-apps.saved"
eq "a backup: this system's id, the apps, the services switched off" "$(sed "s/$(cat "$R/overlay/.g2425g-apps-id")/ID/" "$R/etc/g2425g-apps.saved" | tr '\n' ' ')" '#ID !vpnd htop nano '
eq "on this system it means nothing" "$(g status | cut -f4)" 0
rm "$R/overlay/.g2425g-apps-id"; cp "$R/rom/etc/apk/world" "$R/etc/apk/world"
again; boot
no "an update: the old files are out of the way" [ -e "$R/vol/openwrt/usr/upper/nano" ]
yes "and not lost sight of" sh -c 'ls -d "$R"/vol/.old-*/usr/upper/nano >/dev/null'
eq "status: two to put back" "$(g status | cut -f4)" 2
g settle
eq "the apps are put back" "$(g list | tr '\n' ' ')" 'htop nano '
no "the old files are deleted" sh -c 'ls -d "$R"/vol/.old-* 2>/dev/null'
no "the list is done" [ -e "$R/etc/g2425g-apps.list" ]
no "and the backup's" [ -e "$R/etc/g2425g-apps.saved" ]
eq "a service that was off is off again, no other" "$(grep -vE ' enabled$' "$R/services" | tr '\n' ' ')" 'vpnd disable vpnd stop '

# a backup made here, an app removed later: it stays removed
g backup > "$R/etc/g2425g-apps.saved"; grep -v htop "$R/etc/apk/world" > "$R/w"; mv "$R/w" "$R/etc/apk/world"
again; boot; g settle; eq "a backup doesn't bring a removed app back" "$(g list | tr '\n' ' ')$(cat "$R/apk")" 'nano '
no "it is tidied up" [ -e "$R/etc/g2425g-apps.saved" ]
# apps still waiting are in the next backup too
printf 'tcpdump\n!vpnd\n' > "$R/etc/g2425g-apps.list"; eq "a backup names waiting apps" "$(g backup | grep -v '^#' | tr '\n' ' ')" '!vpnd nano tcpdump '
rm "$R/etc/g2425g-apps.list"
again; boot; g settle; eq "once" "$(cat "$R/apk")" ''

# ---- offline first; an app that is gone doesn't keep the others away
fresh off1; printf 'nano\ngone\nhtop\n' > "$R/etc/g2425g-apps.list"; : > "$R/offline"; : > "$R/online-later"
boot; g settle
eq "offline: tried again later" "$(cat "$R/sleeps")" 60
eq "the others are put back" "$(g list | tr '\n' ' ')" 'nano htop '
yes "the missing one is named" grep -q 'no longer available: gone' "$R/logger"
# in the lists, but the download fails: kept, and tried again
fresh flaky; : > "$R/broken"; printf 'nano\nslow\n' > "$R/etc/g2425g-apps.list"; echo slow > "$R/broken"; boot; g settle
eq "a failed download: 48 rounds, up to an hour apart" "$(wc -l < "$R/sleeps" | tr -d ' ') $(tail -n 1 "$R/sleeps")" '47 3600'
yes "and kept for the next start" grep -qx slow "$R/etc/g2425g-apps.list"
fresh bad1; printf 'nano\n; reboot\n$(x)\n-rf\n' > "$R/etc/g2425g-apps.list"; boot; g settle
eq "only names are passed on" "$(grep '^add' "$R/apk")" 'add nano'

# every call waits for the lock: the voice add-on may be installing
eq "each apk call waits for the lock" "$(grep -cE '(^|[^/$a-z])apk (update|fix|add|del) ' "$SCRIPT")" "$(grep -cE 'apk (update|fix|add|del) \$LOCK ' "$SCRIPT")"

# ---- a factory reset: no list, no apps
fresh reset; boot; g settle; echo x > "$R/vol/openwrt/usr/upper/nano"; rm "$R/overlay/.g2425g-apps-id"; again; boot; g settle
no "a reset: the apps are gone" [ -e "$R/vol/openwrt/usr/upper/nano" ]
eq "and stay away" "$(cat "$R/apk")" ''

# ---- the partition was emptied (stock formatted it): apk's database is put right first
fresh lost; boot; g settle; printf 'nano\nasterisk\n' >> "$R/etc/apk/world"; echo asterisk > "$R/lib/g2425g/voice-addon-packages"
printf 'P:busybox\nV:1\n\nP:luci\nV:2\n\nP:cortex-new\nV:3\n\nP:nano\nV:1\n' > "$R/lib/apk/db/installed"
mkdir -p "$R/lib/cortex"; echo cortex-new > "$R/lib/cortex/packages"
rm -rf "$R/vol/openwrt"; again; boot; g settle
eq "lost: out of the database" "$(grep '^del' "$R/apk")" 'del --no-network nano asterisk'
eq "lost: the app is put back" "$(g list | tr '\n' ' ')" 'nano '
yes "lost: a firmware package updated by hand too" grep -q '^fix --reinstall luci' "$R/apk"
no "lost: nothing of a Cortex update is touched" grep -q cortex-new "$R/apk"
again; boot; g settle; eq "lost: once" "$(cat "$R/apk")" ''

# ---- a router that doesn't get healthy with the apps starts without them
fresh sick; boot; g settle; echo nano >> "$R/etc/apk/world"; echo x > "$R/vol/openwrt/usr/upper/nano"
for i in 1 2 3 4; do again; boot; done
eq "four bad starts are tried" "$(state)" on
again; boot
eq "the fifth is without the apps" "$(state)" skipped
eq "nothing is mounted" "$(cat "$R/mounts")" ''
g settle; again; boot; g settle
eq "healthy: the next one is with them again" "$(state)" on
yes "with the old files" [ -e "$R/vol/openwrt/usr/upper/nano" ]
no "and healthy: no doubt left" [ -e "$R/overlay/.g2425g-apps-doubt" ]
for n in 1 2; do for i in 1 2 3 4 5; do again; boot; done; g settle; done
again; boot; g settle
eq "twice bad: with new ones" "$(state)" on
eq "and the app is back" "$(g list | tr '\n' ' ')" 'nano '
no "without the old file" [ -e "$R/vol/openwrt/usr/upper/nano" ]

# ---- a full partition: room is made for the next start
fresh full; boot; g settle; echo x > "$R/vol/openwrt/usr/upper/nano"; rm "$R/overlay/.g2425g-apps-id"; : > "$R/etc/g2425g-apps.list"
again; stub mkdir 'for x; do :; done; case "$x" in */openwrt) exit 1 ;; esac; exec /bin/mkdir "$@"'; boot
eq "full: without the apps" "$(state)" none
eq "full: nothing over /usr" "$(cat "$R/mounts")" ''
g settle; no "full: the old files are deleted" sh -c 'ls -d "$R"/vol/.old-* 2>/dev/null'
yes "full: stock's folder stays" [ -d "$R/vol/lxc" ]
if [ -n "${BUSYBOX:-}" ]; then ln -sf "$BUSYBOX" "$T/bin/mkdir"; else rm "$T/bin/mkdir"; fi
again; boot; eq "full: the next start is fine" "$(state)" on

# ---- not healthy: nothing is changed
fresh gave; rm "$R/tmp/g2425g-boot-healthy"; : > "$R/tmp/g2425g-bootcount-gave-up"; printf 'nano\n' > "$R/etc/g2425g-apps.list"
boot; g settle; eq "given up: apk isn't asked" "$(cat "$R/apk")" ''; yes "given up: still counted" [ -e "$R/overlay/.g2425g-apps-tries" ]

# ---- cases where the apps stay in the small storage
none() { boot; eq "$1: $2" "$(state)" "$2"; eq "$1: nothing is mounted" "$(cat "$R/mounts")" ''; g settle; no "$1: not counted as a bad start" [ -e "$R/overlay/.g2425g-apps-tries" ]; }
fresh part; : > "$R/mtd"; none "no data partition" none
fresh ro; echo 0x0 > "$R/sys/mtd/mtd14/flags"; none "read-only" none
fresh nomnt; : > "$R/nomount"; none "can't be mounted" none
fresh nousr; echo www > "$R/nooverlay"; none "an overlay fails" none
no "an overlay fails: the volume is let go" [ -L "$R/tmp/g2425g-apps" ]
fresh ram; rm -rf "$R/overlay/upper"; none "no writable root" none
fresh uoff; : > "$R/uci-off"; none "turned off" off

# ---- sysupgrade's hook
H=$T/hook; mkdir -p "$H/etc" "$H/usr/sbin"
sed "s#/usr/sbin/g2425g-apps#$H/usr/sbin/g2425g-apps#; s#/etc/g2425g-apps.saved#$H/etc/g2425g-apps.saved#g" "$TOP/configs/files/lib/upgrade/g2425g-apps.sh" > "$H/hook"
hook() { printf '#!/bin/sh\nprintf "%s"\n' "$1" > "$H/usr/sbin/g2425g-apps"; chmod 755 "$H/usr/sbin/g2425g-apps"; : > "$H/files"; sh -c 'sysupgrade_init_conffiles=first; . "$1/hook"; echo "$sysupgrade_init_conffiles"; add_g2425g_apps "$1/files"' x "$H"; }
eq "the hook adds itself" "$(hook '#id\\nnano\\n')" 'first add_g2425g_apps'
eq "the list goes into the backup" "$(cat "$H/files")" "$H/etc/g2425g-apps.saved"
eq "with the apps" "$(tail -n 1 "$H/etc/g2425g-apps.saved")" nano
hook '#id\\n' >/dev/null; eq "without apps there is none" "$(cat "$H/files")$(ls "$H/etc")" ''

echo "apps-storage: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
