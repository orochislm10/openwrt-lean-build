# sysupgrade keeps settings but not which services are switched off.
# Put a script in the backup that switches them off again on the new system.
keep_disabled_services() {
	local s out=/etc/uci-defaults/zz-keep-disabled-services
	# Not in the backup: its presence means this is still the old system.
	touch /etc/services-not-upgraded
	{
		echo '[ -e /etc/services-not-upgraded ] && exit 0'
		for s in /etc/init.d/*; do
			grep -q '^START=' "$s" || continue
			"$s" enabled || echo "[ -x $s ] && { $s disable; $s stop; } >/dev/null 2>&1"
		done
		echo 'exit 0'
	} > "$out"
	echo "$out" >> "$1"
}
sysupgrade_init_conffiles="$sysupgrade_init_conffiles keep_disabled_services"
