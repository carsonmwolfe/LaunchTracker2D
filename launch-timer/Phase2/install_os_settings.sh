#!/bin/bash
# Keeps the Pi's operating system the way it was tested, and writes the SD card less.
# Called by setup.sh and by update.sh every hour. Idempotent and quiet: it changes
# something only when it isn't already so, and prints only what it changed or failed.
#
# 1. OS updates frozen. The kernel, firmware, WiFi firmware, browser, screen compositor
#    and graphics drivers are put on hold, so no apt command upgrades them by surprise.
#    A new kernel and WiFi firmware is what brought the "connected but nothing gets
#    through" WiFi bug (kernel 6.18). Updating them becomes a deliberate step:
#    apt-mark unhold, test on one unit, then roll out.
# 2. No automatic package-list downloads. Nothing here installs updates on its own, but
#    apt-daily still downloaded ~150 MB of package lists to the SD card twice a day.
#    setup.sh runs apt-get update itself when it installs something.
# 3. The SD card's journal is written every 60 s instead of every 5 s: fewer, larger
#    writes. A power cut can lose at most the last minute of changes.
#
# Test overrides: INSTALL_ROOT (scratch dir for unit files), RT_MOUNTS (mount table).

ROOT="${INSTALL_ROOT:-}"
MOUNTS="${RT_MOUNTS:-/proc/mounts}"
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo -n"

# ── 1. Hold the packages that decide how the screen, browser and WiFi behave ──────
HOLD_RE='^(linux-image-rpi-.*|linux-image-[0-9].*|raspberrypi-kernel|raspberrypi-bootloader|raspi-firmware|firmware-brcm80211|chromium|chromium-common|chromium-browser|chromium-codecs-ffmpeg-extra|rpi-chromium-mods|labwc|wayfire|mesa-libgallium|libgl1-mesa-dri|libegl-mesa0|libgbm1|mesa-vulkan-drivers|raspberrypi-sys-mods)$'
if command -v dpkg-query >/dev/null 2>&1; then
    # "<want> <ok> <state>\t<package[:arch]>": hold the installed ones not already held.
    TO_HOLD=$(dpkg-query -W -f='${Status}\t${binary:Package}\n' 2>/dev/null | awk -F'\t' -v re="$HOLD_RE" '
        { split($1, s, " "); n = $2; sub(/:.*/, "", n)
          if (s[3] == "installed" && s[1] != "hold" && n ~ re) print $2 }')
    if [ -n "$TO_HOLD" ]; then
        # shellcheck disable=SC2086   # one package name per word
        if $SUDO apt-mark hold $TO_HOLD >/dev/null 2>&1; then
            echo "OS freeze: held $(echo $TO_HOLD | wc -w | tr -d ' ') package(s): $(echo $TO_HOLD)"
        else
            echo "OS freeze: could not hold packages (needs passwordless sudo)"
        fi
    fi
fi

# ── 2. Turn off the daily package-list downloads ──────────────────────────────────
for T in apt-daily.timer apt-daily-upgrade.timer; do
    case "$(systemctl is-enabled "$T" 2>/dev/null)" in
        enabled|static|disabled|indirect|linked|enabled-runtime)
            if $SUDO systemctl mask --now "$T" >/dev/null 2>&1; then
                echo "OS freeze: turned off $T (automatic package downloads)"
            else
                echo "OS freeze: could not turn off $T"
            fi ;;
    esac
done

# ── 3. SD card journal every 60 s, at every boot ──────────────────────────────────
# A remount at boot rather than an fstab edit: if it ever fails, the Pi still boots
# exactly as before.
UNIT="$ROOT/etc/systemd/system/rangetrack-sdcard.service"
unit_text() {   # a function, not a heredoc inside $( ): the Mac's bash 3.2 can't parse that
    cat <<'EOF'
[Unit]
Description=RangeTrack: write the SD card's journal every 60 s instead of every 5 s
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/mount -o remount,commit=60 /

[Install]
WantedBy=multi-user.target
EOF
}
NEW=$(unit_text)
if [ "$NEW" != "$(cat "$UNIT" 2>/dev/null)" ]; then
    TMP=$(mktemp)
    printf '%s\n' "$NEW" > "$TMP"
    if $SUDO install -m 644 "$TMP" "$UNIT"; then
        $SUDO systemctl daemon-reload
        $SUDO systemctl enable rangetrack-sdcard.service >/dev/null 2>&1
        echo "SD card: installed the 60 s journal setting"
    else
        echo "SD card: could not write $UNIT (needs passwordless sudo)"
    fi
    rm -f "$TMP"
fi
if [ -r "$MOUNTS" ] && ! awk '$2 == "/" && $4 ~ /(^|,)commit=60(,|$)/ { f = 1 } END { exit !f }' "$MOUNTS"; then
    if $SUDO systemctl restart rangetrack-sdcard.service >/dev/null 2>&1; then
        echo "SD card: journal now written every 60 s"
    else
        echo "SD card: could not apply the 60 s journal setting"
    fi
fi
exit 0
