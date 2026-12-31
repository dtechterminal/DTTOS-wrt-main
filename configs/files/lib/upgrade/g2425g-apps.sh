# Sourced by sysupgrade: a backup of the settings also names the apps, so
# /usr/sbin/g2425g-apps can put them back on the new firmware.
add_g2425g_apps() {
	/usr/sbin/g2425g-apps list > /etc/g2425g-apps.list 2>/dev/null
	if [ -s /etc/g2425g-apps.list ]; then
		echo /etc/g2425g-apps.list >> "$1"
	else
		rm -f /etc/g2425g-apps.list
	fi
}

sysupgrade_init_conffiles="$sysupgrade_init_conffiles add_g2425g_apps"
