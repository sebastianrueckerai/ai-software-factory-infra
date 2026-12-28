#!/bin/sh
# Empties OpenBao's volume while it is stopped and keeps the live store in a
# directory of that volume. guard.sh runs it in a Job of namespace platform
# with the move's id. A run that died is taken up by the next: .whole names the
# move whose store lies there complete, and then the rest is a restored store
# that did not open.
set -eu
id=${1:?the id of the move}
cd "${DATA:-/openbao/data}"
whole=$(cat ./part-guard-old/.whole 2>/dev/null) || whole=""
# the store that an earlier move left
if [ -n "$whole" ] && [ "$whole" != "$id" ]; then rm -rf ./part-guard-old; fi
mkdir -p ./part-guard-old
for f in ./* ./.[!.]*; do
  [ -e "$f" ] || continue
  case $f in ./part-guard-old | ./lost+found) continue ;; esac
  if [ "$whole" = "$id" ]; then rm -rf "$f"; else mv "$f" ./part-guard-old/; fi
done
if [ "$whole" != "$id" ]; then
  [ -e ./part-guard-old/raft ] || {
    echo "the volume holds no raft store" | tee "${MESSAGE:-/dev/termination-log}"
    exit 1
  }
  sync
  printf '%s' "$id" >./part-guard-old/.new
  mv ./part-guard-old/.new ./part-guard-old/.whole
fi
echo "the live store lies in part-guard-old, and the volume is empty beside it"
