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
# <base backup of the live directory>: it ended well
completed() {
  [ -n "$(aws s3 cp "s3://$BUCKET/$PREFIX$SERVER/base/$1/backup.info" - | sed -n '/^status=DONE$/p')" ]
}
# <prefix>: how many objects it holds and their size
size() {
  out=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" --query 'Contents[].[Size]' --output text) || exit 1
  printf '%s\n' "$out" | awk '/^[0-9]+$/ {n++; s += $1} END {printf "%d objects, %.2f GiB\n", n, s / 1024 ^ 3}'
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

# A base backup's directory is its start in UTC, YYYYMMDDTHHMMSS, which
# compares as a string.
backups=$(list "$PREFIX$SERVER/base/")
fresh=$(date -u -d "$MAX_AGE_HOURS hours ago" +%Y%m%dT%H%M%S)
newest=
for id in $(printf '%s\n' "$backups" | sort -r); do
  [ "$id" '>' "$fresh" ] || break
  if completed "$id"; then
    newest=$id
    break
  fi
done
[ -n "$newest" ] || {
  say "$SERVER, the live directory, holds no completed base backup of the last $MAX_AGE_HOURS hours. Nothing was removed."
  fail "read why: kubectl -n platform get backups.postgresql.cnpg.io"
}
say "the newest completed base backup of $SERVER, the live directory, started at $newest"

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

for oldest in $backups; do
  ! completed "$oldest" || break
done
if [ "$oldest" '>' "$(date -u -d "$days days ago" +%Y%m%dT%H%M%S)" ]; then
  start="${oldest:0:4}-${oldest:4:2}-${oldest:6:2} ${oldest:9:2}:${oldest:11:2}:${oldest:13:2}"
  until=$(date -u -d "$start $days days" '+%Y-%m-%d %H:%M UTC')
  for dir in $older; do
    say "$dir stays until $until. Until then $SERVER does not reach back $days days, and only $dir can restore an earlier time. Do not delete it by hand: this job removes it after that time."
  done
  exit 0
fi

say "$SERVER reaches back more than $days days by itself, to its base backup of $oldest"
for dir in $older; do
  path=$PREFIX$dir/
  before=$(size "$path")
  say "removing $dir: $before"
  aws s3 rm --recursive --only-show-errors "s3://$BUCKET/$path"
  after=$(size "$path")
  say "removed $dir: $after left"
  case $after in "0 objects,"*) ;; *) fail "$dir is not empty after its removal. The next run tries again." ;; esac
done
