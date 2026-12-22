#!/usr/bin/env bash
# Move the phone's kernel to the newest release of its stable series (make kernel-update).
#
# linux-snapdragon865/ is a submodule: a fork of the stable kernel whose branch s20fe-7.3 is Linux 7.3.x
# plus the phone's patches, one commit each. This merges the newest v7.3.N into that
# branch and commits the new submodule version here. It pushes nothing.
#
#   update-kernel.sh            merge the newest 7.3.N
#   update-kernel.sh 7.3.12     merge that release
#   update-kernel.sh --check    only say what is available
#
# If a patch conflicts with the new release, the merge stops: fix the files in linux-snapdragon865/,
# `git add` and `git commit` them there, and run this again to finish.
set -euo pipefail
cd "$(dirname "$0")/.."
STABLE=${STABLE:-https://github.com/gregkh/linux.git}   # mirror of kernel.org's stable tree

log() { printf '\033[1;32m[*]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
k()   { git -C linux-snapdragon865 "$@"; }
version() { sed -nE 's/^(VERSION|PATCHLEVEL|SUBLEVEL) = //p' linux-snapdragon865/Makefile | paste -sd.; }

[ -e linux-snapdragon865/Makefile ] || git submodule update --init linux-snapdragon865
! k rev-parse -q --verify MERGE_HEAD >/dev/null || die "a merge is unfinished in linux-snapdragon865/: fix the conflicts, git add, git commit, then run this again"
cur=$(version)
series=${cur%.*}
branch=s20fe-$series

latest=$(git ls-remote --tags --refs "$STABLE" "v$series.*" | sed 's|.*refs/tags/v||' | sort -V | tail -1)
[ -n "$latest" ] || die "no v$series.* release found at $STABLE"
if [ "${1:-}" = --check ]; then
  if [ "$cur" = "$latest" ]; then log "linux-snapdragon865/ is at $cur, the newest $series release"
  else log "linux-snapdragon865/ is at $cur, $latest is available: make kernel-update"; fi
  exit 0
fi
want=${1:-$latest}
[[ $want =~ ^${series//./\\.}\.[0-9]+$ ]] || die "not a $series release: $want"
[ "$(printf '%s\n' "$cur" "$want" | sort -V | tail -1)" = "$want" ] || die "linux-snapdragon865/ is already newer: $cur"

[ -z "$(k status --porcelain)" ] || die "linux-snapdragon865/ has uncommitted changes: commit them there first"

# The clone is shallow; a merge needs the history back to the start of the series.
log "fetching the $series history"
k fetch -q --shallow-exclude="v$series" origin "+refs/heads/$branch:refs/remotes/origin/$branch"
k fetch -q --shallow-exclude="v$series" "$STABLE" "+refs/tags/v$want:refs/tags/v$want"

# Continue from whichever is newest: the fork's branch, the local branch, or the commit
# checked out here. None of them may have commits the newest lacks.
tip=
for c in "origin/$branch" "refs/heads/$branch" HEAD; do
  k rev-parse -q --verify "$c^{commit}" >/dev/null || continue
  if [ -z "$tip" ] || k merge-base --is-ancestor "$tip" "$c"; then tip=$c
  elif ! k merge-base --is-ancestor "$c" "$tip"; then die "in linux-snapdragon865/, $c and $tip have diverged: merge them first"; fi
done
k checkout -q -B "$branch" "$(k rev-parse "$tip")"
k branch -q --set-upstream-to="origin/$branch"

if ! k merge-base --is-ancestor "v$want^{commit}" HEAD; then
  log "merging v$want into $branch"
  k merge -q -m "Merge v$want into $branch" "v$want" ||
    die "v$want conflicts with the phone's patches: fix the files in linux-snapdragon865/, git add, git commit, then run this again"
fi

now=$(version)
git add linux-snapdragon865
if git diff --cached --quiet -- linux-snapdragon865; then
  log "linux-snapdragon865/ is at $now, nothing to update"
  exit 0
fi
git commit -q -m "Kernel: Linux $now" -- linux-snapdragon865
log "linux-snapdragon865/ is at $now, committed here as $(git rev-parse --short HEAD)"
cat <<TXT
    try it first:  make debs install-debs, then reboot the phone
    publish it:    git -C linux-snapdragon865 push && git push
                   (the kernel first; CI then builds the package for apt)
TXT
