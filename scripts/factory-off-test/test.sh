#!/usr/bin/env bash
# Offline test of scripts/factory-off and scripts/factory-on: no statement of
# either stands after a sys.exit in its own block, where it could never run,
# and factory-off's Hetzner part runs at the top level once the local base's
# branch has ended: the nodes' shutdown and the delete of the CI project's
# build machines, after the check of the CI project's token.
#   bash scripts/factory-off-test/test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
python3 - "$here/scripts/factory-off" "$here/scripts/factory-on" <<'PY'
import ast
import sys

failed = False
trees = {}
for path in sys.argv[1:]:
    tree = ast.parse(open(path).read(), path)
    trees[path] = tree
    for node in ast.walk(tree):
        for field in ("body", "orelse", "finalbody"):
            body = getattr(node, field, None)
            if not isinstance(body, list):
                continue
            for st, after in zip(body, body[1:]):
                if isinstance(st, ast.Expr) and isinstance(st.value, ast.Call) and ast.unparse(st.value.func) == "sys.exit":
                    print(f"{path}:{after.lineno} never runs: it follows the sys.exit of line {st.lineno}")
                    failed = True

off = trees[sys.argv[1]].body
top = [ast.unparse(st) for st in off]


def first(text):
    return next((i for i, s in enumerate(top) if text in s), -1)


local = max((i for i, st in enumerate(off) if isinstance(st, ast.If) and "factory-local" in ast.unparse(st)), default=-1)
token = first("HETZNER_CI_KEY")
backup = first("kind: Backup")
shutdown = first("/actions/shutdown")
sweep = first("label_selector=factory%3Dci")
for name, at in {"the local base's branch": local, "the CI token's check": token, "the backup": backup,
                 "the nodes' shutdown": shutdown, "the delete of the build machines": sweep}.items():
    if at < 0:
        print(f"factory-off holds no top-level statement for {name}")
        failed = True
if not failed and not token < backup < local < shutdown < sweep:
    print(f"factory-off's order: token {token}, backup {backup}, local branch {local}, shutdown {shutdown}, build machines {sweep};"
          " want them in that order")
    failed = True
sys.exit(1 if failed else 0)
PY
echo "factory-off-test: ok"
