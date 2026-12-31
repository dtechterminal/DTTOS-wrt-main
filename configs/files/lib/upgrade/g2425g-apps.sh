# Sourced by sysupgrade: a backup of the settings also names the apps, so
# /usr/sbin/g2425g-apps can put them back on the new firmware. It is also made
# when nothing is upgraded; on the system it was made on the file means nothing.
add_g2425g_apps() {
	/usr/sbin/g2425g-apps backup > /etc/g2425g-apps.saved 2>/dev/null
	if [ "$(grep -c "^[^#]" /etc/g2425g-apps.saved)" != 0 ]; then
		echo /etc/g2425g-apps.saved >> "$1"
	else
		rm -f /etc/g2425g-apps.saved
	fi
}

sysupgrade_init_conffiles="$sysupgrade_init_conffiles add_g2425g_apps"
