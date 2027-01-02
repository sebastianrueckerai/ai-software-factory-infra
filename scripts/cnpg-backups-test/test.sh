#!/usr/bin/env bash
# Offline test of k8s/platform/cronjobs/cnpg-backups.sh, and of its values in
# the rendered CronJob, against a stub aws.
#   bash scripts/cnpg-backups-test/test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$PWD/scripts/cnpg-backups-test/bin:$PATH" STORE=$tmp/store CALLS=$tmp/calls
bad=0
case_=
now=$(date +%s)

wrong() {
  echo "FAIL $case_: $*"
  sed 's/^/  /' "$tmp/out"
  bad=1
}
# <name>: an empty store
new() {
  case_=$1
  rm -rf "$STORE"
  mkdir -p "$STORE/b"
}
# <server directory> <age in hours> <status>: a base backup, and a file of the log
backup() {
  local id
  id=$(date -u -d "@$((now - $2 * 3600))" +%Y%m%dT%H%M%S)
  mkdir -p "$STORE/b/p/c/$1/base/$id" "$STORE/b/p/c/$1/wals"
  printf 'backup_label=None\nstatus=%s\n' "$3" >"$STORE/b/p/c/$1/base/$id/backup.info"
  echo wal >"$STORE/b/p/c/$1/wals/1.gz"
}
# <exit> <directories left> <text of the log> [VARIABLE=value]...
run() {
  local want=$1 left=$2 text=$3 status=0 dirs
  shift 3
  : >"$CALLS"
  env BUCKET=b PREFIX=p/c/ SERVER=sf-cluster-v17 RETENTION=30d MAX_AGE_HOURS=48 "$@" \
    bash k8s/platform/cronjobs/cnpg-backups.sh >"$tmp/out" 2>&1 || status=$?
  [ "$status" = "$want" ] || wrong "exit $status, want $want"
  dirs=$(find "$STORE/b/p/c" -type f | sed "s#$STORE/b/p/c/##; s#/.*##" | sort -u | paste -sd' ')
  [ "$dirs" = "$left" ] || wrong "the store holds '$dirs', want '$left'"
  grep -qF -- "$text" "$tmp/out" || wrong "the log lacks '$text'"
}
unread() { [ ! -s "$CALLS" ] || wrong "it called aws: $(head -1 "$CALLS")"; }

new "a young live directory: the older one stays"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v17 719 DONE
backup sf-cluster-v17 1 DONE
run 0 "sf-cluster-v16 sf-cluster-v17" "sf-cluster-v16 stays until $(date -u -d "@$((now + 3600))" '+%Y-%m-%d %H:%M UTC')"

new "an old backup that failed covers nothing"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v17 744 FAILED
backup sf-cluster-v17 1 DONE
run 0 "sf-cluster-v16 sf-cluster-v17" "sf-cluster-v16 stays until"

new "an old live directory: each older one goes, and nothing else"
backup sf-cluster-v1 2160 DONE
backup sf-cluster-v9 1440 DONE
backup sf-cluster-v17 721 DONE
backup sf-cluster-v17 1 DONE
mkdir -p "$STORE/b/p/c-other/sf-cluster-v1"
echo x >"$STORE/b/p/c-other/sf-cluster-v1/x"
run 0 "sf-cluster-v17" "removing sf-cluster-v9: 2 objects, 0.00 GiB"
grep -qF "removed sf-cluster-v9: 0 objects, 0.00 GiB left" "$tmp/out" || wrong "no size after"
[ -f "$STORE/b/p/c-other/sf-cluster-v1/x" ] || wrong "a directory outside PREFIX is gone"
[ "$(find "$STORE/b/p/c" -type f | wc -l)" = 3 ] || wrong "the live directory lost a file"

new "the live directory alone"
backup sf-cluster-v17 744 DONE
backup sf-cluster-v17 1 DONE
run 0 "sf-cluster-v17" "sf-cluster-v17 is the only server directory"

new "no completed backup"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v17 744 STARTED
backup sf-cluster-v17 1 FAILED
run 1 "sf-cluster-v16 sf-cluster-v17" "no completed base backup of the last 48 hours"

new "a stale newest backup"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v16 1 DONE
backup sf-cluster-v17 744 DONE
backup sf-cluster-v17 49 DONE
run 1 "sf-cluster-v16 sf-cluster-v17" "no completed base backup of the last 48 hours"

new "a higher number"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v17 744 DONE
backup sf-cluster-v17 1 DONE
backup sf-cluster-v18 1 DONE
run 1 "sf-cluster-v16 sf-cluster-v17 sf-cluster-v18" "holds sf-cluster-v18, which is newer"

for name in other sf-cluster-v sf-cluster-v016 sf-cluster-v16-old; do
  new "the directory $name"
  backup sf-cluster-v16 960 DONE
  backup sf-cluster-v17 744 DONE
  backup sf-cluster-v17 1 DONE
  backup "$name" 960 DONE
  run 1 "$(printf '%s\n' sf-cluster-v16 sf-cluster-v17 "$name" | sort | paste -sd' ')" "holds $name, which is no server directory"
done

# one store for the wrong values: with the right ones sf-cluster-v16 goes
new "wrong values"
backup sf-cluster-v16 960 DONE
backup sf-cluster-v17 744 DONE
backup sf-cluster-v17 1 DONE
all="sf-cluster-v16 sf-cluster-v17"
for value in SERVER= SERVER=sf-cluster-v SERVER=/ SERVER=sf-cluster-v17/ PREFIX= PREFIX=/ PREFIX=p/c PREFIX=/p/c/ PREFIX=p//c/ \
  BUCKET= RETENTION= RETENTION=d RETENTION=0d RETENTION=4w; do
  case_="wrong value $value"
  run 1 "$all" "Nothing was read or removed" "$value"
  unread
done
case_="SERVER names an older directory"
run 1 "$all" "no completed base backup" SERVER=sf-cluster-v16
for call in "--prefix p/c/sf-cluster-v17/base/ " "--prefix p/c/ " "--prefix p/c/sf-cluster-v16/ " "s3 cp"; do
  case_="a failed call: $call"
  run 1 "$all" InternalError FAIL="$call"
done
case_="a removal that leaves objects"
run 1 "$all" "sf-cluster-v16 is not empty after its removal" KEEP=yes
case_="the right values"
run 0 "sf-cluster-v17" "removing sf-cluster-v16"

case_="the rendered CronJob"
kubectl kustomize k8s/platform | awk -v RS='---\n' '/kind: CronJob\n/ && /\n  name: cnpg-backups\n/' >"$tmp/job.yaml"
value() { sed -n "/^            - name: $1\$/{n;s/^ *value: //p}" "$tmp/job.yaml"; }
: >"$tmp/out"
archive=$(sed -n '/^  plugins:/,/^  managed:/s/^ *serverName: //p' k8s/platform/cnpg/cluster.yaml)
[ -n "$archive" ] && [ "$(value SERVER)" = "$archive" ] || wrong "SERVER is '$(value SERVER)', and cluster.yaml archives to '$archive'"
[ "$(value RETENTION)" = "$(sed -n 's/^  retentionPolicy: //p' k8s/platform/cnpg/objectstore.yaml)" ] || wrong "RETENTION is '$(value RETENTION)'"
grep -qxF "    destinationPath: s3://$(value BUCKET)/$(value PREFIX | sed 's#/$##')" k8s/platform/cnpg/objectstore.yaml ||
  wrong "BUCKET and PREFIX are not the destinationPath of cnpg/objectstore.yaml"

[ "$bad" = 0 ] && echo "cnpg-backups-test: ok"
