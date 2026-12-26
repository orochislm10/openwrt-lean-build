#!/bin/bash
# Boots the firmware like a PVE VM (VirtIO SCSI disk, VirtIO NIC), checks it,
# upgrades it in place keeping settings, and checks it again.
# "password" below is lean's public default, not a secret.
set -uo pipefail
FW=$1; FAIL=0
mkdir -p out
for k in combined combined-efi; do
  # OpenWrt images carry metadata after the gzip stream: gzip warns (exit 2).
  gzip -dc "$FW/openwrt-x86-64-generic-squashfs-$k.img.gz" > "$k.img"; rc=$?
  [ $rc -eq 0 ] || [ $rc -eq 2 ] || exit 1
  qemu-img convert -c -O qcow2 "$k.img" "out/openwrt-$k.qcow2" || exit 1
  qemu-img check "out/openwrt-$k.qcow2" || exit 1
done
(cd out && sha256sum ./*.qcow2 > sha256sums)

r() { sshpass -p password ssh -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1 "$@"; }
up() { for _ in $(seq 1 60); do r true 2>/dev/null && return 0; sleep 3; done; echo "::error::$1: no SSH"; FAIL=1; return 1; }
start() { # name, firmware options
  local n=$1; shift
  qemu-img create -q -f qcow2 -b "$PWD/out/openwrt-$n.qcow2" -F qcow2 "$n.test.qcow2"
  qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m 2048 -display none "$@" \
    -device virtio-scsi-pci -drive "file=$n.test.qcow2,if=none,id=d" -device scsi-hd,drive=d \
    -netdev user,id=n,net=192.168.1.0/24,host=192.168.1.1,dhcpstart=192.168.1.100,hostfwd=tcp:127.0.0.1:2222-192.168.1.250:22,hostfwd=tcp:127.0.0.1:8080-192.168.1.250:80 \
    -device virtio-serial-pci -chardev "socket,path=$PWD/qga.sock,server=on,wait=off,id=ga" -device virtserialport,chardev=ga,name=org.qemu.guest_agent.0 \
    -device virtio-net-pci,netdev=n -serial "file:$n.serial.log" & Q=$!
}
stop() { kill "$Q" 2>/dev/null; wait "$Q" 2>/dev/null; }
ok() { if [ "$2" = "$3" ]; then echo "PASS $1: $2"; else echo "::error::$1: got '$2', want '$3'"; FAIL=1; fi; }

ulist() { curl -s -m 20 -H 'Content-Type: application/json' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list\",\"params\":[$1]}" http://127.0.0.1:8080/ubus | wc -c | tr -d ' '; }
enabled() { r 'for i in /etc/init.d/*; do grep -q "^START=" $i && $i enabled && basename $i; done'; }

check() {
  echo "=== $1"
  r 'cat /etc/openwrt_release; uname -r; uptime; free -m; df -h / /overlay; ip -br a'
  ok "LAN address" "$(r uci get network.lan.ipaddr)" 192.168.1.250
  ok "DHCP off" "$(r uci get dhcp.lan.ignore)" 1
  ok "DHCP server not listening" "$(r 'netstat -lnu | grep -c ":67 "')" 0
  ok "uhttpd fixed" "$(r 'apk list -I 2>/dev/null | grep -c "^uhttpd-2026.11.05"')" 1
  ok "web page" "$(curl -s -o /dev/null -m 20 -L -w '%{http_code}' http://127.0.0.1:8080/ )" 200
  ok "login page shown" "$(curl -s -m 20 -L http://127.0.0.1:8080/cgi-bin/luci/ | grep -c -m1 luci_password)" 1
  # GHSA-788h-w5m4-j5xv: the fixed version answers a repeated path only once.
  one=$(ulist '"*"'); two=$(ulist '"*","*"'); echo "ubus list bytes: once $one, repeated $two"
  ok "ubus list fix works" "$([ "$one" -gt 100 ] && [ "$one" = "$two" ] && echo yes)" yes
  ok "firewall loaded" "$(r 'nft list tables | grep -c "inet fw4"')" 1
  ok "OpenClash core runs" "$(r '/etc/openclash/core/clash_meta -v | grep -c -m1 -i mihomo')" 1
  for c in 'tailscale version' 'xray version' 'sing-box version' 'dockerd --version'; do
    ok "$c" "$(r "$c >/dev/null 2>&1; echo \$?")" 0
  done
  ok "guest agent running" "$(r 'pgrep qemu-ga >/dev/null; echo $?')" 0
  ok "BBR available" "$(r 'modprobe tcp_bbr 2>/dev/null; sysctl -n net.ipv4.tcp_available_congestion_control | grep -c bbr')" 1
  echo "services that start at boot:"; r 'for i in /etc/init.d/*; do $i enabled && basename $i; done | tr "\n" " "'; echo
  echo "listening:"; r 'netstat -lntup'
  echo "log problems:"; r 'logread | grep -i -E "crash|segfault|panic|oops|fail|error" | tail -25; dmesg | grep -i -E "segfault|panic|oops|call trace" | tail'
}

start combined
if up "BIOS boot"; then
  sleep 25; check "BIOS, first boot"
  r 'uci set system.@system[0].hostname=keepme; uci commit system; echo hello > /etc/config/keeptest; /etc/init.d/openclash enable'
  r '[ -e /lib/upgrade/keep-disabled-services.sh ] || cat > /lib/upgrade/keep-disabled-services.sh' < files/lib/upgrade/keep-disabled-services.sh
  r 'uci set dockerd.globals.log_level=warn 2>/dev/null; uci commit; echo state > /etc/tailscale/keeptest; /etc/init.d/ttyd disable'
  # A plain backup must not change anything at the next start.
  r 'sysupgrade -b /tmp/b.tgz && sh /etc/uci-defaults/zz-keep-disabled-services; /etc/init.d/openclash enabled'; ok "backup alone changes nothing" $? 0
  enabled > before.txt
  echo "=== upgrade in place"
  r 'cat > /tmp/fw.img.gz' < "$FW/openwrt-x86-64-generic-squashfs-combined.img.gz"
  r 'sysupgrade -T /tmp/fw.img.gz'; ok "image accepted" $? 0
  r 'sysupgrade /tmp/fw.img.gz' ; sleep 45
  if up "after upgrade"; then
    sleep 25; check "after upgrade"
    enabled > after.txt; diff before.txt after.txt; ok "same services on and off" $? 0
    ok "Tailscale folder kept" "$(r cat /etc/tailscale/keeptest)" state
    ok "hostname kept" "$(r uci get system.@system[0].hostname)" keepme
    ok "own config kept" "$(r cat /etc/config/keeptest)" hello
    ok "switched-on service stays on" "$(r '/etc/init.d/openclash enabled; echo $?')" 0
  fi
fi
stop
cp /usr/share/OVMF/OVMF_VARS_4M.fd vars.fd
start combined-efi -machine q35 -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd -drive if=pflash,format=raw,file=vars.fd
if up "EFI boot"; then sleep 15; ok "EFI LAN address" "$(r uci get network.lan.ipaddr)" 192.168.1.250; fi
stop
ls -l out; echo "FAIL=$FAIL"; exit $FAIL
