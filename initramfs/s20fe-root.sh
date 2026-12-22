# Sourced by /init before userdata is mounted: root may be ext4 or btrfs (ROOT_FS in
# config.env, chosen when the phone is flashed). Every build has to start on both.

S20FE_BTRFS_OPTS=noatime,compress=zstd:1

# Mount $ROOT on /newroot; on failure print why (init shows it on the screen).
s20fe_mount_root() {
    ext4=$(mount -t ext4 "$ROOT" /newroot 2>&1) && return 0
    btrfs=$(mount -t btrfs -o $S20FE_BTRFS_OPTS "$ROOT" /newroot 2>&1) && return 0
    echo "as ext4: $ext4; as btrfs: $btrfs"
    return 1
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
