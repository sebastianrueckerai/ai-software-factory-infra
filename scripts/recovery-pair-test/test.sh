#!/usr/bin/env bash
# Offline test of scripts/recovery-pair on the pair of this tree's
# cluster.yaml, against the stub aws of cnpg-backups-test.
#   bash scripts/recovery-pair-test/test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$PWD/scripts/cnpg-backups-test/bin:$PATH" STORE=$tmp/store CALLS=$tmp/calls
export HETZNER_S3_ACCESS_KEY_ID=x HETZNER_S3_SECRET_ACCESS_KEY=x
store=$(sed -n 's#^ *destinationPath: s3://##p' k8s/platform/cnpg/objectstore.yaml)
{ read -r origin && read -r archive; } < <(sed -n 's/^ *serverName: sf-cluster-v//p' k8s/platform/cnpg/cluster.yaml)
bad=0
# <name> <exit> <text> [<number>:<status>]...: the store holds these directories
case_() {
  local name=$1 want=$2 text=$3 status=0 d
  shift 3
  rm -rf "$STORE"
  mkdir -p "$STORE/${store%%/*}"
  for d in "$@"; do
    mkdir -p "$STORE/$store/sf-cluster-v${d%:*}/base/20261215T003523"
    echo "status=${d#*:}" >"$STORE/$store/sf-cluster-v${d%:*}/base/20261215T003523/backup.info"
  done
  scripts/recovery-pair >"$tmp/out" 2>&1 || status=$?
  if [ "$status" != "$want" ] || ! grep -qF -- "$text" "$tmp/out"; then
    echo "FAIL $name: exit $status, want $want and '$text'"
    sed 's/^/  /' "$tmp/out"
    bad=1
  fi
}
asks() { echo "the store asks for: sf-cluster-v$1 sf-cluster-v$2"; }
case_ "the right pair" 0 "recovers from sf-cluster-v$origin and archives to sf-cluster-v$archive" $((origin - 1)):DONE "$origin:DONE"
case_ "the missed edit: the archive is in use" 1 "$(asks "$archive" $((archive + 1)))" "$origin:DONE" "$archive:DONE"
case_ "the edit is for a rebuild alone" 1 "Only before a rebuild, with Flux suspended (README.md, Rebuild): set serverName" "$origin:DONE" "$archive:DONE"
case_ "an archive without a completed backup" 1 "$(asks "$origin" $((archive + 1)))" "$origin:DONE" "$archive:FAILED"
case_ "an origin that is not in the store" 1 "$(asks $((origin - 1)) "$origin")" $((origin - 1)):DONE
case_ "numbers compare as numbers" 1 "$(asks 100 101)" "$origin:DONE" 100:DONE
case_ "no completed backup" 1 "no completed base backup" "$origin:STARTED"
case_ "an empty store" 1 "For a first seed, set bootstrap in k8s/platform/cnpg/cluster.yaml to initdb"
case_ "a directory of another shape" 1 "holds sf-cluster-v0$archive, which is no server directory" "$origin:DONE" "0$archive:DONE"
! grep -q "asks for" "$tmp/out" || {
  echo "FAIL a directory of another shape: it names a pair"
  bad=1
}
for call in "--prefix ${store#*/}/ " "sf-cluster-v$archive/base/ " "s3 cp"; do
  FAIL=$call case_ "a failed call: $call" 1 "could not be read, so the pair was not checked" "$origin:DONE" "$archive:DONE"
  ! grep -q "asks for" "$tmp/out" || {
    echo "FAIL a failed call: $call: it names a pair"
    bad=1
  }
done
[ "$bad" = 0 ] && echo "recovery-pair-test: ok"
