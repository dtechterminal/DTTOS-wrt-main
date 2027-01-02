#!/bin/sh
# Speed and load of each AES mode, processor against engine. All from
# /tmp/eip93, nothing stays loaded. Nothing else should be busy meanwhile.
#   modes.sh [all]	all: also sizes and modes of less interest
# load: how busy all four CPUs are together, 400 is the most.
cd /tmp/eip93 || exit 1
insmod ./xts.ko 2>/dev/null
stat() { awk '/^cpu / { print $2+$3+$4+$6+$7+$8+$9, $5 }' /proc/stat; }
run() {	# kind alg soft jobs size klen
	a=$(stat)
	mark="eip93speed $$ $(cut -d' ' -f1 /proc/uptime) $*"
	echo "$mark" > /dev/kmsg
	insmod ./eip93speed.ko kind="$1" alg="$2" soft="$3" jobs="$4" size="$5" klen="$6" ms=700 2>/dev/null
	b=$(stat)
	load=$(echo "$a $b" | awk '{ w = $3-$1; i = $4-$2; printf "%d", w+i ? 400*w/(w+i) : 0 }')
	dmesg | awk -v m="$mark" 'index($0, m) { p = 1; next } p && /RESULT/ { sub(/.*RESULT /, ""); print; exit }' |
		sed "s/\$/, load $load/"
}
idle() { a=$(stat); sleep 2; echo "$a $(stat)" | awk '{ w = $3-$1; i = $4-$2; printf "idle: load %d\n", 400*w/(w+i) }'; }
idle
# the network share: signed (cmac), encrypted (gcm)
for s in 65536 1048576; do
	run hash "cmac(aes)" 1 1 $s 16
	run hash "cmac(aes-eip93)" 0 1 $s 16
	run aead "gcm(aes)" 1 1 $s 16
	run aead "gcm_base(ctr(aes-eip93),ghash-generic)" 0 1 $s 16
	run aead "gcm(aes-eip93)" 0 1 $s 16
done
# IPsec: a packet, eight at once
for k in 16 32; do
	run aead "gcm(aes)" 1 1 1424 $k
	run aead "gcm_base(ctr(aes-eip93),ghash-generic)" 0 8 1424 $k
	run aead "gcm(aes-eip93)" 0 8 1424 $k
	run aead "authenc(hmac(sha256),cbc(aes))" 1 1 1424 $k
	run aead "authenc(hmac(sha256-eip93),cbc(aes-eip93))" 0 8 1424 $k
done
# an encrypted drive: 4 KiB sectors, eight at once, AES-128 and AES-256
for k in 32 64; do
	run skcipher "xts(aes)" 1 1 4096 $k
	run skcipher "xts(ecb(aes-eip93))" 0 8 4096 $k
done
# what the parts cost
run hash "ghash" 1 1 16384 16
run skcipher "ctr(aes)" 1 1 16384 16
run skcipher "ctr(aes-eip93)" 0 8 16384 16
if [ "${1:-}" = all ]; then
	for s in 1040 2048 4096 16384; do
		run hash "cmac(aes)" 1 1 $s 16
		run hash "cmac(aes-eip93)" 0 1 $s 16
		run aead "gcm(aes)" 1 1 $s 16
		run aead "gcm(aes-eip93)" 0 1 $s 16
		run aead "gcm(aes-eip93)" 0 8 $s 16
	done
	run aead "ccm(aes)" 1 1 1424 16
	run aead "ccm_base(ctr(aes-eip93),cbcmac(aes-generic))" 0 8 1424 16
fi
idle
rmmod xts 2>/dev/null
