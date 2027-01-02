#!/bin/bash
# The run of CronJob cnpg-backups (cnpg-backups.yaml says what it watches).
# $PREFIX$SERVER/ is the live server directory. Every check stands before the
# one call that writes, the removal at the end.
set -euf
export LC_ALL=C

say() { echo "cnpg-backups: $*"; }
fail() {
  say "$*"
  exit 1
}

# <server directory>: sets n to its number, false for a name of another shape
number() {
  n=${1#sf-cluster-v}
  [ "$1" = "sf-cluster-v$n" ] || return 1
  case $n in '' | 0* | *[!0-9]*) return 1 ;; esac
}
# <prefix>: the names of the directories under it
list() {
  out=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" --delimiter / \
    --query 'CommonPrefixes[].Prefix' --output text) || exit 1
  # a listing prints its prefixes per page, and None for an empty page
  printf '%s\n' "$out" | tr '\t' '\n' | sed "/^\$/d; /^None\$/d; s#^$1##; s#/\$##" | sort -u
}
# <base backup>: its start in seconds. The name is the start in UTC,
# YYYYMMDDTHHMMSS; false for any other name.
start() {
  [[ $1 =~ ^[0-9]{8}T[0-9]{6}$ ]] || return 1
  date -u -d "${1:0:8} ${1:9:2}:${1:11:2}:${1:13:2}" +%s 2>/dev/null
}
# <seconds>: for a reader
utc() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC'; }
# <base backup of the live directory>: it ended well. A failed read ends the
# job: it says nothing about the backup.
completed() {
  info=$(aws s3 cp "s3://$BUCKET/$base$1/backup.info" -) || fail "the read of $base$1/backup.info failed. Nothing was removed."
  [ -n "$(printf '%s\n' "$info" | sed -n '/^status=DONE$/p')" ]
}
# <prefix>: sets count and gib of the objects under it, and last, the time of
# the newest write
measure() {
  out=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" --query 'Contents[].[Size,LastModified]' --output text)
  out=$(printf '%s\n' "$out" | awk '/^[0-9]/ {n++; s += $1; if ($2 "" > t "") t = $2} END {printf "%d %.2f %s\n", n, s / 1024 ^ 3, t}')
  read -r count gib last <<<"$out"
}

[ -n "$BUCKET" ] || fail "BUCKET is empty. Nothing was read or removed."
case $PREFIX in
  /* | *//*) fail "PREFIX is '$PREFIX', and it must be a path in the bucket such as cnpg/sf-cluster/. Nothing was read or removed." ;;
  ?*/) ;;
  *) fail "PREFIX is '$PREFIX', and it must end in a slash. Nothing was read or removed." ;;
esac
number "$SERVER" || fail "SERVER is '$SERVER', and it must be the serverName of the archiving plugin in k8s/platform/cnpg/cluster.yaml, such as sf-cluster-v<number>. Nothing was read or removed."
live=$n
days=${RETENTION%d}
case $days in '' | 0* | *[!0-9]*) fail "RETENTION is '$RETENTION', and it must be a number of days such as 30d. Nothing was read or removed." ;; esac
case $MAX_AGE_HOURS in '' | 0* | *[!0-9]* | ????*) fail "MAX_AGE_HOURS is '$MAX_AGE_HOURS', and it must be a number of hours from 1 to 999. Nothing was read or removed." ;; esac

now=$(date +%s)
base=$PREFIX$SERVER/base/
backups=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$base" \
  --query "Contents[?ends_with(Key, '/backup.info')].[Key]" --output text)
backups=$(printf '%s\n' "$backups" | sed "/^None\$/d; s#^$base##; s#/backup\.info\$##" | sort -u)
newest=
for id in $(printf '%s\n' "$backups" | sort -r); do
  at=$(start "$id") || continue
  [ "$at" -gt $((now - MAX_AGE_HOURS * 3600)) ] || break
  if completed "$id"; then
    newest=$at
    break
  fi
done
[ -n "$newest" ] || {
  say "$SERVER, the live directory, holds no completed base backup of the last $MAX_AGE_HOURS hours. Nothing was removed."
  fail "read why: kubectl -n platform get backups.postgresql.cnpg.io"
}
say "the newest completed base backup of $SERVER, the live directory, started at $(utc "$newest")"
for id in $backups; do
  start "$id" >/dev/null || fail "$base holds $id, which is no base backup: the name of one is its start, such as 20270102T020000. Nothing was removed. Find out what wrote it, and move it out of $base."
done

dirs=$(list "$PREFIX")
older=
for dir in $dirs; do
  number "$dir" || fail "$PREFIX holds $dir, which is no server directory of the cluster. Nothing was removed. Find out what wrote it, and move it out of $PREFIX."
  [ "$n" -le "$live" ] || fail "$PREFIX holds $dir, which is newer than the live directory $SERVER. Nothing was removed. Find out which cluster wrote it: kubectl -n platform get cluster sf-cluster -o yaml names the directory that this one writes."
  [ "$n" -eq "$live" ] || older="$older $dir"
done
[ -n "$older" ] || {
  say "$SERVER is the only server directory"
  exit 0
}

for id in $backups; do
  ! completed "$id" || break
done
oldest=$(start "$id")
if [ "$oldest" -gt $((now - days * 86400)) ]; then
  say "these older directories stay until $(utc $((oldest + days * 86400))):$older. Until then $SERVER does not reach back $days days, and only they can restore an earlier time. Do not delete them by hand: this job removes each one after that time, once its last write is $days days old too."
  exit 0
fi

say "$SERVER reaches back more than $days days by itself, to its base backup of $(utc "$oldest")"
for dir in $older; do
  path=$PREFIX$dir/
  measure "$path"
  written=$(date -u -d "$last" +%s)
  if [ "$written" -gt $((now - days * 86400)) ]; then
    say "$dir stays until $(utc $((written + days * 86400))): its last write was at $(utc "$written"), less than $days days ago. Do not delete it by hand: this job removes it after that time."
    continue
  fi
  say "removing $dir: $count objects, $gib GiB, last write at $(utc "$written")"
  aws s3 rm --recursive --only-show-errors "s3://$BUCKET/$path"
  measure "$path"
  say "removed $dir: $count objects, $gib GiB left"
  [ "$count" = 0 ] || fail "$dir is not empty after its removal. The next run tries again."
done
