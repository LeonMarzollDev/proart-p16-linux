#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# ASUS ProArt P16 H7607BA - health check after installing/rebooting. Read-only, runs as your user.
# Prints one line per component: OK, WARN or FAIL.
# Run with: bash tools/check.sh
ok=0; warn=0; fail=0
OK()   { printf '  \e[32mOK  \e[0m %s\n' "$*"; ok=$((ok + 1)); }
WARN() { printf '  \e[33mWARN\e[0m %s\n' "$*"; warn=$((warn + 1)); }
FAIL() { printf '  \e[31mFAIL\e[0m %s\n' "$*"; fail=$((fail + 1)); }
check() { if eval "$2" >/dev/null 2>&1; then OK "$1"; else ${3:-FAIL} "$1"; fi; }
kmsg() { journalctl -k -b --no-pager -o cat 2>/dev/null; }

echo "== Boot"
echo "  kernel $(uname -r), $(uptime -p)"
check "kernel parameter acpi_osi=\"!Windows 2022\"" 'grep -q "acpi_osi=!Windows 2022" /proc/cmdline'
failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
[ -z "$failed" ] && OK "no failed system units" || FAIL "failed units: $failed"
# systemd switches /sys/power/mem_sleep to s2idle only when it suspends
check "suspend mode s2idle" 'grep -q "\[s2idle\]" /sys/power/mem_sleep || systemd-analyze cat-config systemd/sleep.conf | grep -q "^MemorySleepMode=s2idle"'

echo "== Battery, EC, power modes"
check "proart_battery loaded ($(dkms status proart-battery 2>/dev/null | grep -o "proart-battery/[0-9.]*" | head -1))" 'test -d /sys/module/proart_battery'
# an initramfs built before the last DKMS install loads an older copy at boot
for m in proart_battery proart_audio hid_asus; do
	[ -r /sys/module/$m/srcversion ] || continue
	[ "$(cat /sys/module/$m/srcversion)" = "$(modinfo -F srcversion $m 2>/dev/null)" ] &&
		OK "$m: running version = installed version" ||
		FAIL "$m: an older copy is running (initramfs not updated? sudo update-initramfs -u)"
done
# a DKMS build of the same version number from older sources would pass the check above
REPO=$(cd "$(dirname "$0")/.." && pwd)
for d in proart-battery proart-audio hid-asus-proart; do
	ver=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$REPO/drivers/$d/dkms.conf" 2>/dev/null)
	[ -n "$ver" ] || continue
	if [ ! -d "/usr/src/$d-$ver" ]; then
		FAIL "$d $ver from this repo is not installed (installed: $(ls -d /usr/src/$d-* 2>/dev/null | xargs -r -n1 basename | tr '\n' ' '))"
	elif diff -q <(cat "$REPO/drivers/$d"/*.c) <(cat "/usr/src/$d-$ver"/*.c) >/dev/null; then
		OK "$d $ver: installed source = repo"
	else
		FAIL "$d $ver: installed source differs from the repo (run its install script again)"
	fi
done
check "EC standby notifications off (they cut the audio codecs' power)" '[ "$(cat /sys/module/proart_battery/parameters/standby_notify)" = N ]'
B=/sys/class/power_supply/BAT1
[ -r $B/capacity ] && OK "battery $(cat $B/capacity) %, $(cat $B/status), $(( $(cat $B/power_now 2>/dev/null || echo 0) / 1000000 )) W, charge limit $(cat $B/charge_control_end_threshold 2>/dev/null || echo -) %" || FAIL "battery BAT1 missing"
check "AC adapter ADP1 ($(cat /sys/class/power_supply/ADP1/online 2>/dev/null | sed 's/1/online/;s/0/offline/'))" 'test -r /sys/class/power_supply/ADP1/online'
pp=$(cat /sys/firmware/acpi/platform_profile 2>/dev/null)
[ -n "$pp" ] && OK "power mode $pp ($(cat /sys/firmware/acpi/platform_profile_choices))" || FAIL "no platform profile (GNOME power modes do nothing)"
check "GNOME sees the power modes (platform_profile driver)" 'powerprofilesctl list | grep -q "PlatformDriver:\s*platform_profile"'
H=$(grep -l proart_ec /sys/class/hwmon/*/name 2>/dev/null | head -1 | xargs -r dirname)
if [ -n "$H" ]; then
	OK "sensors: fan $(cat $H/fan1_input) rpm, EC $(( $(cat $H/temp1_input) / 1000 )) C, system $(( $(cat $H/power1_input) / 1000000 )) W, SoC $(( $(cat $H/power2_input) / 1000000 )) W"
else
	FAIL "hwmon proart_ec missing"
fi
bogus=$(for t in /sys/class/thermal/thermal_zone*/temp; do v=$(cat $t 2>/dev/null); [ "${v:-0}" -gt 150000 ] && echo $t; done)
[ -z "$bogus" ] && OK "no impossible temperatures" || WARN "thermal zones above 150 C: $bogus"
# BIOS 300 reads its own request as the lid state ("open"); proart_battery then registers its own switch
check "lid switch ($(kmsg | grep -o "proart_battery: lid switch registered\|proart_battery: ACPI lid works\|proart_battery: lid switch off" | tail -1 | sed 's/proart_battery: //'))" 'grep -q "ASUS ProArt P16 Lid Switch" /proc/bus/input/devices || kmsg | grep -q "proart_battery: ACPI lid works"'
check "power off through UEFI (battery stays connected)" 'journalctl -k -b --no-pager | grep -q "powering off through UEFI ResetSystem"'
check "UPower offers the charge limit" 'busctl get-property org.freedesktop.UPower /org/freedesktop/UPower/devices/battery_BAT1 org.freedesktop.UPower.Device ChargeThresholdSupported | grep -q true'

echo "== Audio"
check "proart_audio loaded" 'test -d /sys/module/proart_audio'
check "speaker tuning loaded (cs35l56 firmware UID 10431484)" 'kmsg | grep -q "proart_audio: firmware UID 10431484"'
check "speaker DSP firmware running" 'kmsg | grep -q "cs35l56.*DSP1: Firmware:"'
# 51-proart-names.conf hides the woofer port; only the repo's UCM profile switches the woofer amps then
check "UCM profile installed = repo (else: sudo bash install/03-audio.sh)" 'diff -rq "$REPO/config/ucm2/MediaTek/mt8901-soundwir" /usr/share/alsa/ucm2/MediaTek/mt8901-soundwir'
# the crossover's limiters; without them PipeWire does not start
check "lsp-plugins-lv2 installed (else: sudo bash install/03-audio.sh)" '[ "$(dpkg-query -W -f="\${Status}" lsp-plugins-lv2)" = "install ok installed" ]'
check "WirePlumber names installed = repo (else: user/install-user.sh)" 'diff -q "$REPO/config/wireplumber/51-proart-names.conf" ~/.config/wireplumber/wireplumber.conf.d/51-proart-names.conf' WARN
check "speaker sink proart_speakers" 'pw-cli ls Node | grep -q "node.name = \"proart_speakers\""'
check "PipeWire never below 1024 samples (else the speakers xrun; user/install-user.sh)" 'pw-metadata -n settings 0 | grep -q "clock.min-quantum. value:.1024."'
check "tweeter service" 'systemctl --user is-active proart-tweeter'
# optional/phone-handsfree.sh
[ -f ~/.config/systemd/user/proart-phone-bridge.service ] &&
	check "phone call bridge (GNOME Calls)" 'systemctl --user is-active proart-phone-bridge' &&
	check "GNOME Calls running in the background (incoming calls ring)" 'systemctl --user is-active calls-daemon'
# user/install-user.sh puts a fixed copy of WirePlumber's state-stream.lua in the user's data dir
WPS=~/.local/share/wireplumber/scripts/node/state-stream.lua
if [ ! -f $WPS ]; then
	WARN "speaker mute is not kept across reboots (run user/install-user.sh)"
elif diff -q <(sed -e 's/if props\.volume ~= stored_values\.volume then/if props.volume ~= nil and props.volume ~= stored_values.volume then/' \
	-e 's/if props\.mute ~= stored_values\.mute then/if props.mute ~= nil and props.mute ~= stored_values.mute then/' \
	/usr/share/wireplumber/scripts/node/state-stream.lua) $WPS >/dev/null; then
	OK "speaker mute is kept across reboots (WirePlumber fix)"
else
	WARN "WirePlumber was updated: run user/install-user.sh again (mute fix is outdated)"
fi

echo "== Keyboard, touchpad"
check "patched hid-asus with Fn-lock attribute" 'ls /sys/bus/hid/devices/*0B05:4B42*/fn_lock'
check "Fn-lock indicator running" 'pgrep -f proart-fnlock'
check "haptic click service" 'systemctl is-active proart-haptic'
check "libinput touchpad quirk" 'test -f /etc/libinput/local-overrides.quirks'

echo "== Desktop"
# with energy-aware scheduling GNOME Shell otherwise runs on the efficiency cores at ~340 MHz
um=$(uclampset -p "$(pgrep -x gnome-shell)" 2>/dev/null | sed -n 's/.*min.: \([0-9]*\).*/\1/p')
[ "${um:-0}" -ge 768 ] && OK "GNOME Shell on the fast cores (uclamp min $um)" ||
	WARN "GNOME Shell may run on the slow cores (uclamp min ${um:-?}; user/install-user.sh, then log in again)"

echo "== GPU, video"
check "NVIDIA driver ($(nvidia-smi --query-gpu=driver_version,pstate --format=csv,noheader 2>/dev/null))" 'nvidia-smi -L'
# the firmware reports "battery" on AC too (ACPI _PSR); without this key the GPU stays at its battery cap
check "GPU battery cap off (RMSkipACPIBattCap, install/02-nvidia.sh)" 'grep -q "RMSkipACPIBattCap=1" /proc/driver/nvidia/params'
check "snap EGL shim" 'test -f /usr/share/glvnd/egl_vendor.d/09_nvidia_snap.json -a -f /usr/lib/aarch64-linux-gnu/libnvidia-snap-egl.so'
check "VA-API environment" 'test -f ~/.config/environment.d/90-nvidia-vaapi.conf' WARN
# the driver's Vulkan H.264 decoder returns blocky frames; Firefox must decode H.264 in software
check "Firefox H.264 Vulkan layer (install/07-video-firefox.sh)" 'test -f /usr/share/vulkan/implicit_layer.d/VkLayer_PROART_hide_h264_decode.json -a -f /usr/lib/aarch64-linux-gnu/libVkLayer_PROART_hide_h264_decode.so' WARN

echo "== Power saving"
# powersupersave (L1.2) made sleeps of more than a few minutes hang on resume
check "PCIe ASPM policy not powersupersave (long sleeps would hang)" '! grep -q "\[powersupersave\]" /sys/module/pcie_aspm/parameters/policy'

echo "== Updates"
# install/11-protect.sh
check "UCM profile protected against alsa-ucm-conf updates (install/11-protect.sh)" 'dpkg-divert --list "*mt8901-soundwir*" | grep -q mt8901' WARN
check "apt hook keeps the setup across package updates (install/11-protect.sh)" 'test -x /usr/local/sbin/proart-after-apt -a -f /etc/apt/apt.conf.d/80-proart-p16' WARN
ls /usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/*.distrib >/dev/null 2>&1 &&
	WARN "alsa-ucm-conf now ships its own mt8901-soundwir profile (*.distrib next to the ProArt copy): compare them"
nomod=$(for k in $(ls /lib/modules); do [ -d /lib/modules/$k/build ] || continue
	dkms status proart-battery -k "$k" 2>/dev/null | grep -q installed || echo "$k"; done | tr '\n' ' ')
[ -z "$nomod" ] && OK "ProArt modules built for every installed kernel" || WARN "no ProArt modules for kernel(s) $nomod (install/11-protect.sh builds them)"

echo "== Network"
check "Wi-Fi connected" 'nmcli -t -f TYPE,STATE dev | grep -q "^wifi:connected"' WARN
check "Bluetooth controller" 'test -n "$(ls /sys/class/bluetooth 2>/dev/null)"' WARN

echo "== Kernel log"
# messages every boot of this firmware/kernel prints; they do not indicate a problem
known='of_root node is NULL|Illegal GSI2 translation|mtk_pwrap .*Not find device config data|No MSC devices found|device returned incorrect report|NVM\._STA|region initialization: \[PCI_Config\]|driver name too long|no backend DAIs enabled for DL2_FE|^$'
n=$(journalctl -k -b -p 3 --no-pager -o cat 2>/dev/null | grep -cvE "$known")
[ "$n" -lt 5 ] && OK "$n unexpected kernel errors since boot" || WARN "$n unexpected kernel errors since boot (journalctl -k -b -p 3)"

echo
echo "Result: $ok OK, $warn WARN, $fail FAIL"
[ $fail -eq 0 ]
