#!/bin/bash
# Tests for install_os_settings.sh with INSTALL_ROOT and RT_MOUNTS pointed at a scratch
# dir and fake sudo/systemctl/dpkg-query/apt-mark first on PATH.
#   bash tests/test_install_os_settings.sh

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="$HERE/../install_os_settings.sh"
PASS=0; FAIL=0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
[ "$1" = "-n" ] && shift
echo "sudo $*" >> "$W/calls"
[ -f "$W/sudo_denied" ] && { echo "sudo: a password is required" >&2; exit 1; }
exec "$@"
EOF
# Fake dpkg-query: $W/pkgs holds "<status>\t<package>" lines; packages listed in
# $W/held show as "hold ok installed".
cat > "$T/bin/dpkg-query" <<'EOF'
#!/bin/bash
echo "dpkg-query $*" >> "$W/calls"
while IFS=$'\t' read -r st p; do
    if grep -qx -- "$p" "$W/held" 2>/dev/null; then st="hold ok installed"; fi
    printf '%s\t%s\n' "$st" "$p"
done < "$W/pkgs"
EOF
cat > "$T/bin/apt-mark" <<'EOF'
#!/bin/bash
echo "apt-mark $*" >> "$W/calls"
[ "$1" = hold ] || exit 0
shift; for p in "$@"; do echo "$p" >> "$W/held"; done
EOF
# Fake systemctl: a unit's is-enabled state lives in $W/state.<unit> (none = not found);
# restarting rangetrack-sdcard "remounts" / with commit=60 in $W/mounts.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$W/calls"
case "$1" in
  is-enabled) cat "$W/state.$2" 2>/dev/null ;;
  mask) for u in "$@"; do case "$u" in *.timer) echo masked > "$W/state.$u" ;; esac; done ;;
  restart) [ -f "$W/remount_fails" ] && exit 1
           sed -i.bak 's#^\(/dev/mmcblk0p2 / ext4 rw,noatime\)#\1,commit=60#' "$W/mounts" ;;
esac
exit 0
EOF
chmod +x "$T/bin/"*

new_pi() {
    W="$T/r$RANDOM$RANDOM"; export W INSTALL_ROOT="$W/root" RT_MOUNTS="$W/mounts"
    mkdir -p "$INSTALL_ROOT/etc/systemd/system"; : > "$W/calls"
    printf '%s\n' "/dev/mmcblk0p1 /boot/firmware vfat rw,noatime,commit=60 0 0" \
                  "/dev/mmcblk0p2 / ext4 rw,noatime 0 0" "tmpfs /tmp tmpfs rw 0 0" > "$W/mounts"
    printf '%b\n' \
      'install ok installed\tlinux-image-6.18.65+rpt-rpi-v8' 'install ok installed\tlinux-image-rpi-v8' \
      'install ok installed\traspi-firmware' 'install ok installed\tfirmware-brcm80211' \
      'install ok installed\tchromium' 'install ok installed\tchromium-common' \
      'install ok installed\trpi-chromium-mods' 'install ok installed\tlabwc' \
      'install ok installed\tmesa-libgallium:arm64' 'install ok installed\traspberrypi-sys-mods' \
      'install ok installed\ttailscale' 'install ok installed\topenssh-server' 'install ok installed\tpython3' \
      'install ok installed\tlinux-image-tools' 'install ok installed\tchromium-sandbox-extra' \
      'deinstall ok config-files\tlinux-image-6.12.25+rpt-rpi-v8' > "$W/pkgs"
    echo enabled > "$W/state.apt-daily.timer"; echo enabled > "$W/state.apt-daily-upgrade.timer"
}
run() { PATH="$T/bin:$PATH" bash "$INSTALLER" > "$W/out" 2>&1; echo $? > "$W/rc"; }
calls() { grep -c -- "^$1" "$W/calls"; }
held() { sort "$W/held" 2>/dev/null | tr '\n' ' '; }
check() {
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok    $1"
    else FAIL=$((FAIL+1)); echo "  FAIL  $1"; echo "        expected: [$3]"; echo "        actual:   [$2]"; fi
}
UNIT="etc/systemd/system/rangetrack-sdcard.service"
WANT_HELD="chromium chromium-common firmware-brcm80211 labwc linux-image-6.18.65+rpt-rpi-v8 linux-image-rpi-v8 mesa-libgallium:arm64 raspberrypi-sys-mods raspi-firmware rpi-chromium-mods "

echo "1. fresh Pi"
new_pi; run
check "exit 0" "$(cat "$W/rc")" "0"
check "holds kernel, firmware, browser, compositor, graphics (with :arch), nothing else" "$(held)" "$WANT_HELD"
check "one apt-mark call" "$(calls 'apt-mark hold')" "1"
check "both apt timers masked and stopped" "$(cat "$W/state.apt-daily.timer")/$(cat "$W/state.apt-daily-upgrade.timer")/$(calls 'systemctl mask --now')" "masked/masked/2"
check "boot unit remounts / with commit=60" "$(grep '^ExecStart=' "$INSTALL_ROOT/$UNIT")" "ExecStart=/bin/mount -o remount,commit=60 /"
check "unit enabled once, daemon-reload once" "$(calls 'systemctl enable rangetrack-sdcard.service')/$(calls 'systemctl daemon-reload')" "1/1"
check "applied now (remounted)" "$(grep -c ' / ext4 rw,noatime,commit=60 ' "$W/mounts")" "1"
check "says what it did (5 lines)" "$(wc -l < "$W/out" | tr -d ' ')" "5"
check "names the held packages" "$(grep -c '^OS freeze: held 10 package(s): ' "$W/out")" "1"

echo "2. second run changes nothing and prints nothing"
: > "$W/calls"; run
check "exit 0, silent" "$(cat "$W/rc")/$(wc -c < "$W/out" | tr -d ' ')" "0/0"
check "no apt-mark, mask, restart or daemon-reload" "$(calls 'apt-mark')/$(calls 'systemctl mask')/$(calls 'systemctl restart')/$(calls 'systemctl daemon-reload')" "0/0/0/0"

echo "3. a new kernel installed later is held on the next run, alone"
printf '%b\n' 'install ok installed\tlinux-image-6.18.70+rpt-rpi-v8' >> "$W/pkgs"; : > "$W/calls"; run
check "only the new kernel held" "$(grep '^apt-mark hold' "$W/calls")" "apt-mark hold linux-image-6.18.70+rpt-rpi-v8"
check "one line of output" "$(cat "$W/out")" "OS freeze: held 1 package(s): linux-image-6.18.70+rpt-rpi-v8"

echo "4. timers missing or already masked: left alone"
new_pi; rm -f "$W/state.apt-daily.timer"; echo masked > "$W/state.apt-daily-upgrade.timer"; run
check "no mask call" "$(calls 'systemctl mask')" "0"

echo "5. sudo refused: says so, still exits 0"
new_pi; touch "$W/sudo_denied"; run
check "exit 0" "$(cat "$W/rc")" "0"
check "nothing held, timers untouched" "$(held)|$(cat "$W/state.apt-daily.timer")" "|enabled"
check "reports each failure" "$(grep -c 'could not' "$W/out")" "5"

echo "6. which mount options count"
new_pi; sed -i.bak 's#^/dev/mmcblk0p2 / ext4 rw,noatime#&,commit=600#' "$W/mounts"; run
check "commit=600 is not 60: remounts" "$(calls 'systemctl restart rangetrack-sdcard.service')" "1"
new_pi; sed -i.bak 's#^/dev/mmcblk0p2 / ext4 rw,noatime#/dev/mmcblk0p2 / ext4 rw,commit=60,noatime#' "$W/mounts"; run
check "commit=60 in the middle of the options: no remount" "$(calls 'systemctl restart')" "0"
new_pi; touch "$W/remount_fails"; run
check "remount failure reported" "$(grep -c 'could not apply the 60 s journal setting' "$W/out")" "1"

echo "7. an older unit file is replaced"
new_pi; echo "[Service]" > "$INSTALL_ROOT/$UNIT"; run
check "rewritten and reloaded" "$(grep -c 'commit=60' "$INSTALL_ROOT/$UNIT")/$(calls 'systemctl daemon-reload')" "1/1"

echo "8. the real file parses in the Mac's bash 3.2 and in bash 5"
check "bash -n" "$(bash -n "$INSTALLER" 2>&1; /bin/bash -n "$INSTALLER" 2>&1)" ""

echo
echo "install_os_settings: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
