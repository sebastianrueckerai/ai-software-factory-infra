#!/usr/bin/env bash
# Runs bash check's modes in a rendered copy of this folder, with an npm that fails if called:
# the modes, fix, measure with and without Go files, and scripts/affected-packages.sh.
#   bash check_test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() {
  echo "$1"
  exit 1
}

app=$tmp/app
mkdir -p "$app" "$tmp/bin"
(cd "$here" && tar --exclude=node_modules --exclude=check_test.sh -cf - .) | tar -xf - -C "$app"
find "$app" \( -name '*.go' -o -name go.mod \) -exec sed -i 's/\[\[\.Image\]\]/example.com\/app/' {} +
printf '#!/bin/sh\necho npm >"%s/npm-ran"\nexit 1\n' "$tmp" >"$tmp/bin/npm"
chmod +x "$tmp/bin/npm"
export PATH="$tmp/bin:$PATH"
git init -q -b main "$app"
git -C "$app" add -A
git -C "$app" -c user.name=t -c user.email=t@t commit -q -m base
git -C "$app" update-ref refs/remotes/origin/HEAD HEAD
cd "$app"

status=0
bash check statik >/dev/null 2>&1 || status=$?
[ "$status" = 2 ] || fail "an unknown mode ended with $status, want 2"
grep -q 'bash check measure' <<<"$(bash check --help)" || fail "--help does not name measure"

status=0
out=$(CHECK_REPORT=$tmp/report.xml bash check test ./... README_links_the_faq 2>&1) || status=$?
[ "$status" = 1 ] || fail "a name go test never runs ended with $status, want 1"
want="README_links_the_faq can never run in ./...: a Go test's name starts with Test, and no lowercase letter follows. The name is the plan's, so the criterion is at fault: the plan must rename the test, or name the test's file, such as web/src/board.test.ts, as the suite if it is not a Go test."
[ "$out" = "$want" ] || fail "a name go test never runs printed '$out'"
[ "$(cat "$tmp/report.xml")" = '<testsuites></testsuites>' ] || fail "a name go test never runs left no empty report"
status=0
CHECK_REPORT=$tmp/report.xml bash check test ./... Testing >/dev/null 2>&1 || status=$?
[ "$status" = 1 ] && [ ! -e "$tmp/npm-ran" ] || fail "Testing, which go test never runs, passed the name check"
# a name that go test runs goes on to the web build, where the npm here fails
CHECK_REPORT=$tmp/report.xml bash check test ./... TestFaq/five >/dev/null 2>&1 || true
[ -e "$tmp/npm-ran" ] || fail "TestFaq/five did not pass the name check"
rm "$tmp/npm-ran"

printf 'package server\nfunc  Messy( ) {\n}\n' >internal/server/messy.go
bash check fix
grep -q 'func Messy() {' internal/server/messy.go || fail "fix left a Go file unformatted"
rm internal/server/messy.go

out=$(bash check measure 2>"$tmp/err") || fail "measure failed: $(tail -5 "$tmp/err")"
want='[{"metric":"code_lines","path":".","value":'
case $out in "$want"*) ;; *) fail "measure printed '$out'" ;; esac
grep -q '"metric":"coverage"' <<<"$out" || fail "measure printed no coverage: $out"
[ ! -e web/dist/index.html ] || fail "measure left its stand-in page behind"
[ ! -e "$tmp/npm-ran" ] || fail "measure ran npm"

find . -name '*.go' -not -path './web/node_modules/*' -delete
[ "$(bash check measure)" = '[]' ] || fail "measure of a repository with no Go file did not print []"

git checkout -q -- .
echo x >Dockerfile.extra
base=$(git merge-base HEAD refs/remotes/origin/HEAD)
[ "$(bash scripts/affected-packages.sh "$base" 2>/dev/null)" = "./..." ] || fail "a non-Go change did not select ./..."
rm Dockerfile.extra
out=$(bash scripts/affected-packages.sh "$base" 2>"$tmp/err")
[ -z "$out" ] || fail "an empty change printed '$out', want nothing"
grep -q "empty diff: nothing to test" "$tmp/err" || fail "an empty change gave no reason"
echo ok
