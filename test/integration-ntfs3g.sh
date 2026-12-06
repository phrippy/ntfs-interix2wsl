#!/usr/bin/env bash
# Discardable disk image only. Requires Linux, NTFS-3G, FUSE, and sudo.
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
image="$work/test.ntfs"
mp="$work/mnt"
mkdir -- "$mp"
cleanup() {
  if mountpoint -q -- "$mp"; then
    sudo umount -- "$mp" || { echo "Unmount failed; preserving $work" >&2; return 1; }
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT

truncate -s 64M -- "$image"
mkntfs -F -Q "$image" >/dev/null 2>&1
mount_mode() {
  sudo ntfs-3g -o "uid=$(id -u),gid=$(id -g),special_files=$1" "$image" "$mp"
  mountpoint -q -- "$mp"
  findmnt --mountpoint "$mp" --noheadings --output FSTYPE,OPTIONS
}

mount_mode interix
mkdir -- "$mp/prefix"
printf 'unchanged\n' > "$mp/prefix/regular"
ln -s -- /not/a/real/path "$mp/prefix/absolute"
ln -s -- ../missing "$mp/prefix/relative"
ln -s -- 'missing space/é' "$mp/prefix/unicode"
ln -s -- ../drive_c "$mp/prefix/c:"
"$repo/bin/ntfs-interix2wsl" "$mp/prefix" > "$work/interix-dry.jsonl"
test "$(grep -c '"status":"would_convert"' "$work/interix-dry.jsonl")" -eq 4
if "$repo/bin/ntfs-interix2wsl" --apply "$mp/prefix" >/dev/null; then
  echo 'Apply should fail on an Interix-creation mount' >&2
  exit 1
fi
test "$(readlink -- "$mp/prefix/relative")" = ../missing
sudo umount -- "$mp"

mount_mode wsl
ln -s -- /other "$mp/prefix/already-wsl"
"$repo/bin/ntfs-interix2wsl" --apply --journal "$work/apply.jsonl" "$mp/prefix"
test "$(grep -c '"status":"converted"' "$work/apply.jsonl")" -eq 4
test "$(readlink -- "$mp/prefix/absolute")" = /not/a/real/path
test "$(readlink -- "$mp/prefix/relative")" = ../missing
test "$(readlink -- "$mp/prefix/unicode")" = 'missing space/é'
test "$(readlink -- "$mp/prefix/already-wsl")" = /other
test "$(cat -- "$mp/prefix/regular")" = unchanged
test "$(readlink -- "$mp/prefix/c:")" = ../drive_c
for name in absolute relative unicode already-wsl c:; do
  getfattr --no-dereference --absolute-names -n system.ntfs_reparse_data -e hex -- "$mp/prefix/$name" |
    grep -q '^system.ntfs_reparse_data=0x1d0000a0'
done
"$repo/bin/ntfs-interix2wsl" --apply "$mp/prefix" > "$work/re-run.jsonl"
! grep -q '"status":"intent"' "$work/re-run.jsonl"
test -z "$(find "$mp/prefix" -name '.ntfs-interix2wsl-*' -print -quit)"
