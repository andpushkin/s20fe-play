# Sourced by /init once userdata is mounted read-write on /newroot, before systemd.
# Installs a rootfs that `make update` staged in /.s20fe-update/root on the running
# system. Every step is a rename inside one filesystem, so it takes seconds,
# and marker files make it resume after a power cut instead of leaving half a root.
#   /.s20fe-update/READY   staging finished, install on this boot
#   /.s20fe-old            the replaced system (removed by the next `make update`)

s20fe_special() { case "$1" in lost+found|.s20fe-update|.s20fe-old) return 0;; esac; return 1; }

s20fe_rollback() {
    echo "!! s20fe update failed ($1): restoring the previous system"
    if [ -f "$ST/PHASE1" ]; then
        for e in $(ls -A "$N"); do s20fe_special "$e" || mv "$N/$e" "$ST/root/"; done
    fi
    for e in $(ls -A "$OLD"); do [ -e "$N/$e" ] || mv "$OLD/$e" "$N/"; done
    rm -f "$ST/READY" "$ST/STARTED" "$ST/PHASE1"; sync
    echo "update FAILED uptime $($BB cut -d' ' -f1 /proc/uptime)s: $1 (old system restored)" | esp_log update.txt
}

# Keep the old system's accounts: users and groups with id 1000-59999 that the new
# build lacks, group memberships, and every password hash.
s20fe_merge_accounts() {
    E=$N/etc; O=$OLD/etc
    for f in passwd group shadow gshadow; do [ -f "$O/$f" ] && [ -f "$E/$f" ] || return 0; done
    awk -F: -v OFS=: 'NR==FNR { if ($3>=1000 && $3<60000) old[$1]=$0; next }
        { seen[$1]=1; print }
        END { for (u in old) if (!(u in seen)) print old[u] }' "$O/passwd" "$E/passwd" > "$E/passwd.s20fe"
    awk -F: -v OFS=: 'NR==FNR { mem[$1]=$4; if ($3>=1000 && $3<60000) old[$1]=$0; next }
        { seen[$1]=1
          if (($1 in mem) && mem[$1] != "") {
              n=split($4 "," mem[$1], m, ","); out=""
              for (k in have) delete have[k]
              for (i=1;i<=n;i++) if (m[i]!="" && !(m[i] in have)) { have[m[i]]=1; out = out (out==""?"":",") m[i] }
              $4=out }
          print }
        END { for (g in old) if (!(g in seen)) print old[g] }' "$O/group" "$E/group" > "$E/group.s20fe"
    awk -F: -v OFS=: 'FILENAME==ARGV[1] { line[$1]=$0; h[$1]=$2; d[$1]=$3; next }
        FILENAME==ARGV[2] { if ($3>=1000 && $3<60000) want[$1]=1; next }
        { seen[$1]=1; if ($1 in h) { $2=h[$1]; $3=d[$1] } print }
        END { for (u in want) if (!(u in seen) && (u in line)) print line[u] }' \
        "$O/shadow" "$O/passwd" "$E/shadow" > "$E/shadow.s20fe"
    awk -F: -v OFS=: 'FILENAME==ARGV[1] { line[$1]=$0; next }
        FILENAME==ARGV[2] { if ($3>=1000 && $3<60000) want[$1]=1; next }
        { seen[$1]=1; print }
        END { for (g in want) if (!(g in seen) && (g in line)) print line[g] }' \
        "$O/gshadow" "$O/group" "$E/gshadow" > "$E/gshadow.s20fe"
    for f in passwd group shadow gshadow; do
        [ -s "$E/$f.s20fe" ] && cat "$E/$f.s20fe" > "$E/$f"   # cat keeps owner and mode
        rm -f "$E/$f.s20fe"
    done
}

s20fe_update() {
    N=/newroot; ST=$N/.s20fe-update; OLD=$N/.s20fe-old
    [ -f "$ST/READY" ] || return 0
    echo "## s20fe: installing the staged rootfs update"
    if [ ! -f "$ST/PHASE1" ]; then
        if [ ! -f "$ST/STARTED" ]; then
            [ -x "$ST/root/usr/lib/systemd/systemd" ] || {
                echo "!! staged rootfs has no systemd: update discarded"; rm -f "$ST/READY"; return 0; }
            rm -rf "$OLD"; mkdir -p "$OLD"; touch "$ST/STARTED"; sync
        fi
        for e in $(ls -A "$N"); do
            s20fe_special "$e" && continue
            mv "$N/$e" "$OLD/" || { s20fe_rollback "moving out $e"; return 0; }
        done
        touch "$ST/PHASE1"; sync
    fi
    if [ ! -f "$ST/PHASE2" ]; then
        for e in $(ls -A "$ST/root"); do
            mv "$ST/root/$e" "$N/" || { s20fe_rollback "moving in $e"; return 0; }
        done
        touch "$ST/PHASE2"; sync
    fi
    # Carry over what the preserve lists name: the old system's (it may have been
    # edited), the new one's (paths added by this update) and the stager's extras
    # (a generic CI build keeps this phone's own settings).
    LISTS=""
    for f in "$OLD/etc/s20fe/preserve" "$N/etc/s20fe/preserve" "$ST/preserve-extra"; do
        [ -f "$f" ] && LISTS="$LISTS $f"
    done
    if [ -n "$LISTS" ]; then
        set -f
        for p in $(cat $LISTS | sed 's/#.*//'); do
            set +f
            p=${p#/}
            case "$p" in ""|"*"|*..*|.s20fe*) set -f; continue;; esac
            set -- $OLD/$p
            if [ -e "$1" ] || [ -L "$1" ]; then
                rm -rf $N/$p
                for src; do dst=$N/${src#$OLD/}; mkdir -p "${dst%/*}"; mv "$src" "$dst"; done
            fi
            set -f
        done
        set +f
    fi
    s20fe_merge_accounts
    rm -rf "$ST"; sync
    echo "## s20fe: update installed (previous system kept in /.s20fe-old)"
    echo "update OK uptime $($BB cut -d' ' -f1 /proc/uptime)s" | esp_log update.txt
}
s20fe_update
