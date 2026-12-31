#!/usr/bin/env bash
# Offline test of the repository's check in a scratch copy of the tracked files, with files
# that .gitignore names and that hold a secret, then the tests of the project template's check, update and main run.
# Needs the programs of the check and a Go toolchain on PATH.
#   bash scripts/check-test/test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$here"
git ls-files -z | xargs -0 cp --parents -t "$tmp"
cd "$tmp"
git init -q -b main
git add -A
git -c user.name=t -c user.email=t@t commit -q -m base
git update-ref refs/remotes/origin/HEAD HEAD

mkdir -p talos .worktrees/other
printf 'token:   MADEUP\nlist:\n- a\n' >talos/secrets.yaml
cp talos/secrets.yaml talos/controlplane-0.yaml
cp talos/secrets.yaml .worktrees/other/x.yaml
printf 'variable "x" {\n    default = "MADEUP"\n}\n' >terraform.tfvars
printf 'x=1;y=2\n' >.worktrees/other/loose.py
sums=$(sha256sum talos/*.yaml .worktrees/other/* terraform.tfvars)
git check-ignore -q talos/secrets.yaml || {
  echo "talos/secrets.yaml is not ignored in the scratch copy"
  exit 1
}

for mode in static changed fix; do
  out=$(bash check "$mode" 2>&1 || true)
  if grep -q MADEUP <<<"$out"; then
    echo "bash check $mode printed an ignored file:"
    echo "$out"
    exit 1
  fi
  [ "$sums" = "$(sha256sum talos/*.yaml .worktrees/other/* terraform.tfvars)" ] || {
    echo "bash check $mode changed an ignored file"
    exit 1
  }
done

status=0
bash check unknown >/dev/null 2>&1 || status=$?
[ "$status" = 2 ] || {
  echo "an unknown mode ended with $status, want 2"
  exit 1
}
bash "$here/factory/templates/ts-go/check_test.sh"
bash "$here/factory/templates/ts-go/factory/update_test.sh"
/usr/bin/python3 "$here/scripts/project-ci-test/test.py"
