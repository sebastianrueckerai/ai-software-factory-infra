#!/bin/sh
# local-path's setup, run as root in a helper pod at every claim with the
# class's node path mounted, and, as `setup.sh sweep`, by the factory-cache
# DaemonSet's loop. A factory-cache claim also prunes, never failing the
# claim: caches unclaimed for 14 days go, and a cache above its cap loses
# its files unchanged for 3 days, then its Go
# build cache files unchanged longest, in steps down to 2 hours, until it
# is under the cap: cmd/go refreshes a cache file's mtime at most hourly
# as it uses it, so a build in flight reads younger ones. go install's
# binaries (go/bin, on every job's PATH) are never removed. A cache's cap
# is the size its claim requests (-s, in bytes; factoryd requests the
# project's cache_gib), which the claim writes into the cache's stamp; a
# cache whose stamp names none has FACTORY_CACHE_CAP_MB (10240). The sweep
# runs that prune on every cache directory each FACTORY_CACHE_SWEEP_SECONDS
# (600), so a directory that pods grew past the cap while they ran is held
# to it within one pass and the age of its files. The stamps
# sit outside every cache, where no pod can age or freshen them. The chmod
# repairs a claim directory that kubelet made 0755 after a sweep removed it.
set -eu
root=/var/lib/factory-cache
stamps=$root/.claimed
default=${FACTORY_CACHE_CAP_MB:-10240}
over() { [ "$(du -sm "$1" | cut -f1)" -gt "$2" ]; }
prune() {
  if over "$1" "$2"; then
    find "$1" -path "$1/go/bin" -prune -o -type f -mmin +4320 -exec rm -f {} +
    for h in 48 24 12 6 4 2; do
      over "$1" "$2" && [ -d "$1/go-build" ] || break
      find "$1/go-build" -type f -mmin +$((h * 60)) -exec rm -f {} +
    done
  fi
}
capof() {
  c=$(cat "$stamps/$(basename "$1")" 2>/dev/null)
  case $c in '' | *[!0-9]*) echo "$default" ;; *) echo "$c" ;; esac
}
if [ "${1:-}" = sweep ]; then
  set +e
  while :; do
    for d in "$root"/*/; do
      [ -d "$d" ] && prune "${d%/}" "$(capof "$d")"
    done
    sleep "${FACTORY_CACHE_SWEEP_SECONDS:-600}"
  done
fi
[ -d "$VOL_DIR" ] || { mkdir -p "$VOL_DIR" && chmod 0777 "$VOL_DIR"; }
[ "$(dirname "$VOL_DIR")" = "$root" ] || exit 0
chmod 0777 "$VOL_DIR"
set +e
size=
while [ $# -gt 0 ]; do
  [ "$1" = -s ] && size=${2:-}
  shift
done
case $size in '' | *[!0-9]* | 0) cap=$default ;; *) cap=$((size / 1048576)) ;; esac
mkdir -p "$stamps"
echo "$cap" >"$stamps/$(basename "$VOL_DIR")"
for d in "$root"/*/; do
  s=$stamps/$(basename "$d")
  [ -e "$s" ] || touch "$s"
done
find "$stamps" -type f -mmin +20160 | while read -r s; do
  rm -rf "${root:?}/$(basename "$s")" "$s"
done
prune "$VOL_DIR" "$cap"
exit 0
