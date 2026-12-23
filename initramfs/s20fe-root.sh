# Sourced by /init before userdata is mounted: root may be ext4 or btrfs (ROOT_FS in
# config.env, chosen when the phone is flashed). Every build has to start on both.

S20FE_BTRFS_OPTS=noatime,compress=zstd:1

# The RAM system: a small Ubuntu with ssh in s20fe-ram/ on the boot partition, unpacked into
# RAM, so the disk is free (`s20fe-ram boot`; also when the disk cannot be mounted).
s20fe_ram_root() {
    D=/mnt/esp/s20fe-ram
    [ -s $D/ram.tar.gz ] || return 1
    echo "## s20fe: starting the RAM system ($1)" > /dev/console
    mount -t tmpfs -o size=60%,mode=755 tmpfs /newroot || return 1
    if tar -xzf $D/ram.tar.gz -C /newroot && [ -x /newroot/usr/lib/systemd/systemd ]; then
        # this phone's settings and the modules of this kernel
        for f in local.tar.gz modules-$(uname -r).tar.gz; do
            [ ! -s $D/$f ] || tar -xzf $D/$f -C /newroot || echo "!! s20fe: $f is damaged" > /dev/console
        done
        N=/newroot/etc
        if [ -s $N/s20fe-ram.shadow ]; then
            awk -F: -v OFS=: 'NR==FNR { h[$1]=$2; next } $1 in h { $2=h[$1] } { print }' \
                $N/s20fe-ram.shadow $N/shadow > $N/shadow.new && [ -s $N/shadow.new ] && cat $N/shadow.new > $N/shadow
            rm -f $N/shadow.new $N/s20fe-ram.shadow
        fi
        return 0
    fi
    umount /newroot; return 1
}

# Mount $ROOT on /newroot; on failure print why (init shows it on the screen).
s20fe_mount_root() {
    esp=""; P=$(findpart cache) && mount -t vfat "$P" /mnt/esp 2>/dev/null && esp=1
    if [ -n "$esp" ] && [ -f /mnt/esp/s20fe-ram/boot ]; then
        rm -f /mnt/esp/s20fe-ram/boot; sync          # once: the next start is a normal one
        s20fe_ram_root "asked for" && { umount /mnt/esp; return 0; }
    fi
    ext4=$(mount -t ext4 "$ROOT" /newroot 2>&1) || btrfs=$(mount -t btrfs -o $S20FE_BTRFS_OPTS "$ROOT" /newroot 2>&1) ||
        { [ -n "$esp" ] && s20fe_ram_root "cannot mount $ROOT"; }
    ok=$?
    [ -z "$esp" ] || umount /mnt/esp
    [ $ok = 0 ] || echo "as ext4: $ext4; as btrfs: $btrfs"
    return $ok
}

# Updates bring the build's own /etc/fstab, written for ext4. systemd remounts / with the
# options in it, and one filesystem refuses the other's, so make the line for / match.
s20fe_fix_fstab() {
    F=/newroot/etc/fstab
    [ -f "$F" ] || return 0
    fs=$(awk '$2 == "/newroot" { t = $3 } END { print t }' /proc/mounts)
    case "$fs" in
        btrfs) opts=defaults,$S20FE_BTRFS_OPTS,x-systemd.growfs; pass=0;;
        ext4)  opts=defaults,noatime,errors=remount-ro,x-systemd.growfs; pass=1;;
        *) return 0;;
    esac
    # a line that already names this filesystem stays as it is, with any options of your own
    awk -v fs="$fs" '$1 !~ /^#/ && $2 == "/" && $3 != fs { bad = 1 } END { exit !bad }' "$F" || return 0
    awk -v fs="$fs" -v opts="$opts" -v pass="$pass" \
        '$1 !~ /^#/ && $2 == "/" && $3 != fs { print $1, "/", fs, opts, 0, pass; next } { print }' \
        "$F" > "$F.s20fe" && [ -s "$F.s20fe" ] && sync && mv -f "$F.s20fe" "$F"
    sync
    echo "## s20fe: / is $fs, /etc/fstab adjusted"
}
