#!/usr/bin/env bash
# Runs factory/update.mjs in a scratch copy of web/'s lock with a go and an npm that stand
# in for the real ones, and checks the units list prints and what apply moves.
#   bash factory/update_test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() {
  echo "$1"
  exit 1
}

mkdir -p "$tmp/app/factory" "$tmp/app/web" "$tmp/bin"
cp "$here/update.mjs" "$tmp/app/factory/"
echo '{"devDependencies": {"vitest": "^4.1.11", "jsdom": "^25.0.1"}}' >"$tmp/app/web/package.json"
cat >"$tmp/old.json" <<'EOF'
{"lockfileVersion": 3, "packages": {
  "": {"devDependencies": {"vitest": "^4.1.11", "jsdom": "^25.0.1"}},
  "node_modules/vitest": {"version": "4.1.11"},
  "node_modules/@vitest/mocker": {"version": "4.1.11"},
  "node_modules/jsdom": {"version": "25.0.1"},
  "node_modules/semver": {"version": "6.3.1"},
  "node_modules/x/node_modules/semver": {"version": "7.0.0"}}}
EOF
node -e '
const l = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
Object.assign(l.packages, {"node_modules/vitest": {version: "4.1.12"}, "node_modules/@vitest/mocker": {version: "4.1.12"}, "node_modules/semver": {version: "6.3.2"}});
require("fs").writeFileSync(process.argv[2], JSON.stringify(l));' "$tmp/old.json" "$tmp/new.json"

# npm update with no name writes new.json; with names it takes from new.json what each
# name moves: vitest moves @vitest/mocker, which vitest pins, and @vitest/mocker alone
# moves nothing.
cat >"$tmp/bin/npm" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/npm-calls"
exec node -e '
const fs = require("fs");
const names = process.argv.slice(2).filter((a) => a !== "update" && !a.startsWith("--"));
if (names.length === 0) { fs.copyFileSync("$tmp/new.json", "package-lock.json"); process.exit(0); }
const moves = {vitest: ["vitest", "@vitest/mocker"], semver: ["semver"]};
const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
const target = JSON.parse(fs.readFileSync("$tmp/new.json", "utf8"));
for (const n of names) for (const m of moves[n] ?? []) lock.packages["node_modules/" + m] = target.packages["node_modules/" + m];
fs.writeFileSync("package-lock.json", JSON.stringify(lock));' -- "\$@"
EOF
# go.mod requires example.com/a, indirect; example.com/graph is in the module graph alone
cat >"$tmp/bin/go" <<'EOF'
#!/bin/sh
case "$1 $2" in
"list -m") printf 'example.com/a v1.0.0 v1.0.1\nexample.com/graph v1.0.0 v1.1.0\n' ;;
"mod edit") echo '{"Module": {"Path": "example.com/app"}, "Require": [{"Path": "example.com/a", "Version": "v1.0.0", "Indirect": true}]}' ;;
esac
EOF
chmod +x "$tmp/bin/npm" "$tmp/bin/go"
export PATH="$tmp/bin:$PATH"
cd "$tmp/app"
touch go.mod

cp "$tmp/old.json" web/package-lock.json
out=$(node factory/update.mjs list)
want='{"name":"go example.com/a","from":"v1.0.0","to":"v1.0.1","packages":[{"ecosystem":"Go","name":"example.com/a"}]}
{"name":"npm semver","from":"6.3.1","to":"6.3.2","packages":[{"ecosystem":"npm","name":"semver"}]}
{"name":"npm vitest","from":"4.1.11","to":"4.1.12","packages":[{"ecosystem":"npm","name":"@vitest/mocker"},{"ecosystem":"npm","name":"vitest"}]}'
[ "$out" = "$want" ] || fail "list printed:
$out
want:
$want"
cmp -s web/package-lock.json "$tmp/new.json" || fail "list did not leave every unit moved"

cp "$tmp/old.json" web/package-lock.json
out=$(node factory/update.mjs apply "npm vitest")
want='Moved:
- npm @vitest/mocker 4.1.11 → 4.1.12
- npm vitest 4.1.11 → 4.1.12'
[ "$out" = "$want" ] || fail "apply npm vitest printed:
$out
want:
$want"
[ "$(tail -1 "$tmp/npm-calls")" = "update vitest --package-lock-only --ignore-scripts --no-audit --no-fund" ] ||
  fail "apply npm vitest ran npm $(tail -1 "$tmp/npm-calls")"
echo ok
