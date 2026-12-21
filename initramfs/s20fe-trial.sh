# Sourced by /init once the disk is there, before userdata is mounted.
# A kernel that the s20fe-kernel package installs starts on trial. On the boot partition:
#   s20fe-trial                             boots left before going back
#   EFI/BOOT/BOOTAA64.EFI.bak, r8q.dtb.bak  the previous kernel and device tree
# Each boot takes one off. s20fe-kernel-check removes the file when the system has been up
# with a network for 10 minutes. With none left, the previous kernel is put back here.
# By hand: echo 0 > /boot/efi/s20fe-trial, then reboot.

s20fe_reboot() { sync; reboot -f; sleep 10; echo b > /proc/sysrq-trigger; }

s20fe_trial() {
    S20FE_TRIAL=""; E=/mnt/esp; K=$E/EFI/BOOT/BOOTAA64.EFI; D=$E/r8q.dtb; found=""
    for part in /dev/sd?*; do
        [ -b "$part" ] || continue
        mount -t vfat "$part" $E 2>/dev/null || continue
        if [ -f "$K" ]; then found=1; break; fi
        umount $E 2>/dev/null
    done
    [ -n "$found" ] || return 0
    [ -f "$E/s20fe-trial" ] || { umount $E; return 0; }

    left=$(cat "$E/s20fe-trial"); case "$left" in ''|*[!0-9]*) left=0;; esac
    mkdir -p "$E/logs"
    if [ "$left" -gt 0 ]; then
        S20FE_TRIAL=1; left=$((left-1)); echo $left > "$E/s20fe-trial"
        msg="trial boot of $(uname -r), $left more before going back"
    elif [ -s "$K.bak" ] && [ -s "$D.bak" ] &&
         cp "$K.bak" "$K.new" && cp "$D.bak" "$D.new" && sync &&
         cmp "$K.bak" "$K.new" && cmp "$D.bak" "$D.new"; then
        mv -f "$K" "$K.failed"; mv -f "$K.new" "$K"
        mv -f "$D" "$D.failed"; mv -f "$D.new" "$D"
        rm -f "$E/s20fe-trial"
        msg="$(uname -r) did not work out: the previous kernel is back"
        echo "$msg" >> "$E/logs/kernel-trial.txt"; echo "!! s20fe: $msg, restarting"
        umount $E; s20fe_reboot
    else
        rm -f "$K.new" "$D.new" "$E/s20fe-trial"
        msg="no usable previous kernel: staying with $(uname -r)"
    fi
    echo "$msg" >> "$E/logs/kernel-trial.txt"; echo "## s20fe: $msg"
    sync; umount $E
}
s20fe_trial
