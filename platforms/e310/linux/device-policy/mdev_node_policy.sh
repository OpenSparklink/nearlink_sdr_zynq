#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Runtime-only exact mdev rule. Caller must hold the shared inherited FD9 lock.
# This does not modify a firmware image or any persistent boot configuration.
set -eu
test "$(id -u)" = 0
test "$#" = 2
action=$1
R=$2
case "$R" in /tmp/phy-poll-*) ;; *)
	echo INVALID_RUNTIME
	exit 2
	;;
esac
test -d "$R"
test "$(readlink /proc/$$/fd/9)" = /run/sle-pl-device.lock
flock -n 9
test ! -d /sys/module/sle_pl_io_rx
test ! -e /dev/sle-pl_io-rx-record
test "$(cat /proc/sys/kernel/hotplug)" = /sbin/mdev
test -f /etc/mdev.conf
test ! -L /etc/mdev.conf
test ! -L /etc
# This bounded deployment supports only the observed RAM-root, root:root/0644
# configuration. Reject overlays/bind mounts over /etc rather than guessing.
awk '$2 == "/" {if ($3 != "rootfs" && $3 != "tmpfs" && $3 != "ramfs") exit 1; root=1} $2 == "/etc" || index($2,"/etc/") == 1 {exit 1} END {if (!root) exit 1}' /proc/mounts
LC_ALL=C ls -ln /etc/mdev.conf | awk 'NR == 1 {if ($1 != "-rw-r--r--" || $3 != 0 || $4 != 0) exit 1; seen=1} END {if (!seen) exit 1}'
case "$action" in
install)
	test ! -e "$R/mdev-original.conf"
	test ! -e "$R/mdev-installed.conf"
	cp /etc/mdev.conf "$R/mdev-original.conf"
	{
		printf '%s\n' 'sle-pl_io-rx-record root:root 600'
		cat "$R/mdev-original.conf"
	} >"$R/mdev-installed.conf"
	cmp /etc/mdev.conf "$R/mdev-original.conf"
	source=$R/mdev-installed.conf
	;;
restore)
	test -f "$R/mdev-original.conf"
	test -f "$R/mdev-installed.conf"
	# Refuse to overwrite any intervening edit, including another operator's.
	cmp /etc/mdev.conf "$R/mdev-installed.conf"
	source=$R/mdev-original.conf
	;;
*)
	echo INVALID_ACTION
	exit 2
	;;
esac
# Atomic replacement: mdev reads either complete policy, never a partial file.
tmp=$(mktemp /etc/.sle-mdev-XXXXXX)
cp "$source" "$tmp"
chown 0:0 "$tmp"
chmod 0644 "$tmp"
mv "$tmp" /etc/mdev.conf
cmp /etc/mdev.conf "$source"
LC_ALL=C ls -ln /etc/mdev.conf | awk 'NR == 1 {if ($1 != "-rw-r--r--" || $3 != 0 || $4 != 0) exit 1; seen=1} END {if (!seen) exit 1}'
sha256sum "$R/mdev-original.conf" "$R/mdev-installed.conf" /etc/mdev.conf
echo "MDEV_POLICY_$action"
