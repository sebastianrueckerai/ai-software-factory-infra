#!/bin/sh
# Offline test of k8s/platform/node-update/update.sh against a cluster of stubs
# (bin/kubectl): from the repository root, sh scripts/node-update-test/test.sh
here=$(cd "$(dirname "$0")" && pwd)
STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT
mkdir "$STATE/tmp" "$STATE/snapshots"
sed "s|/tmp/|$STATE/tmp/|g; s|/snapshots/|$STATE/snapshots/|g; s|/talosctl/talosctl|$here/bin/talosctl|g" \
  "$here/../../k8s/platform/node-update/update.sh" >"$STATE/update.sh"
export STATE PATH="$here/bin:$PATH" KUBERNETES_SERVICE_HOST=10.96.0.1 NODE_NAME=elsewhere POD_UID=me
export TALOS=factory.talos.dev/installer/abc:v1.15.0@sha256:0 KUBERNETES=v1.38.0
pass=0 fail=0

# 2026-12-27 12:00 UTC; sf-0 holds the primary, sf-1 two volumes, sf-2 one
cluster() { # <nodes> [<jq change>]
  jq -n --argjson count "$1" '{
    now: 1798372800, old: "v1.14.8", talosctl: "v1.15.0", schematic: "abc", kubernetes: "v1.38.0",
    upgrade: "works", sick: false, litellm: 1, primary: "sf-0", coredns: "ours", coredns_after: "ours",
    pods: {}, runs: [], lease: {spec: {}}, log: [],
    configmaps: {state: {}, "node-canary-request": {}, "node-canary-result": {}},
    nodes: [range($count) | {name: "sf-\(.)", ip: "10.0.1.1\(.)", talos: "v1.14.8", boot: 1, up: true, cordoned: false, volumes: [0, 2, 1][.]}]}' >"$STATE/cluster.json"
  [ -z "${2:-}" ] || turn "$2"
}
turn() { jq "$1" "$STATE/cluster.json" >"$STATE/new" && mv "$STATE/new" "$STATE/cluster.json"; }
answer() { turn ".configmaps[\"node-canary-result\"] = {id: .configmaps.state.canary, result: \"$1\"}"; }
# <name> <mode> <wanted exit> <text of the line> [<jq that must hold>], 10 minutes after the last
run() {
  turn '.now += 600'
  line=$(sh "$STATE/update.sh" "$2" 2>&1)
  code=$?
  if [ "$code" = "$3" ] && printf '%s' "$line" | grep -qF -- "$4" && jq -e "${5:-true}" "$STATE/cluster.json" >/dev/null; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $1: exit $code: $line"
    jq -c '{state: .configmaps.state, log, nodes: [.nodes[] | [.name, .talos, .cordoned]]}' "$STATE/cluster.json"
  fi
}

cluster 3 '.nodes[].talos = "v1.15.0"'
run "nothing behind" nodes 0 "nothing to do" '.log == []'
run "nothing behind" kubernetes 0 "nothing to do" '.log == []'

# three nodes: the canary after the first, the order, the wait for a session
cluster 3 '.pods["sf-2"] = ["factory-agents-gate-factory", "factory-agents-t-1"] | .kubernetes = "v1.37.4"'
run "fewest volumes first" nodes 0 "sf-2 is cordoned" '.nodes[2].cordoned'
run "kubernetes waits for the nodes" kubernetes 0 "Kubernetes waits"
run "waits for the session" nodes 0 "waits for its agent pods" '.log == []'
turn '.pods["sf-2"] = ["factory-agents-gate-factory"]'
NODE_NAME=sf-2 run "not from the node itself" nodes 0 "this run is on sf-2" '.log == []'
run "upgrades past the gate" nodes 0 "sf-2 restarted" '.log == ["drain sf-2 evicts", "upgrade sf-2"]'
run "checks, then uncordons" nodes 0 "uncordoned" '.nodes[2].cordoned == false'
turn '.litellm = 0'
run "waits for the workloads" nodes 0 "Deployment platform/litellm"
turn '.litellm = 1'
run "asks the canary" nodes 0 "canary v1.15.0-" '.configmaps["node-canary-request"].node == "sf-2"'
run "waits for the canary" nodes 0 "has no answer yet"
answer proven
run "proven" nodes 0 "the canary proved"
run "then the other one" nodes 0 "sf-1 is cordoned"
run "upgrade" nodes 0 "sf-1 restarted"
run "check" nodes 0 "uncordoned"
run "one canary per version" nodes 0 "sf-1 is done"
run "the primary's node last" nodes 0 "sf-0 is cordoned"
run "upgrade" nodes 0 "sf-0 restarted"
run "check" nodes 0 "uncordoned"
run "settle" nodes 0 "sf-0 is done"
run "all done" nodes 0 "nothing to do"
run "kubernetes" kubernetes 0 "Kubernetes v1.38.0 is in place" '.log[-2:] == ["snapshot", "upgrade-k8s"]'
turn '.coredns = "theirs"'
run "coredns must come back" kubernetes 0 "coredns"
turn '.coredns = "ours"'
run "nodes wait for kubernetes" nodes 0 "the nodes wait"
run "kubernetes canary" kubernetes 0 "canary v1.38.0-"
answer proven
run "kubernetes done" kubernetes 0 "the update is done"
run "kubernetes stays" kubernetes 0 "nothing to do"

# refusals
cluster 3 '.nodes[1].talos = "v1.15.1"'
run "downgrade" nodes 1 "older than the running v1.15.1" '.log == []'
run "the same stop fails one run" nodes 0 "older than the running"
cluster 3 '.nodes[1].talos = "v1.13.9"'
run "jump" nodes 1 "more than one minor"
cluster 3 '.now = 1798335600' # 01:40 with run's 10 minutes
run "backup window" nodes 0 "between 01:30 and 03:30"
cluster 3 '.nodes[1].cordoned = true'
run "a human's cordon" nodes 0 "not by this job"
cluster 3 '.schematic = "other"'
run "other extensions" nodes 1 "schematic 'other'"
cluster 3 '.talosctl = "v1.14.8"'
run "old talosctl" nodes 1 "must be the same version"
cluster 3 '.runs = ["other"] | .lease.spec.holderIdentity = "other"'
run "the lock" nodes 0 "is at work" '.configmaps.state == {}'
turn '.runs = []'
run "a dead run frees the lock" nodes 0 "sf-2 is cordoned" '.lease.spec.holderIdentity == "me"'

# a session that does not end
cluster 3 '.pods["sf-2"] = ["factory-agents-t-1"]'
run "cordon" nodes 0 "sf-2 is cordoned"
turn '.now += 86400'
run "gives up after a day" nodes 1 "uncordoned and still on Talos v1.14.8" '.nodes[2].cordoned == false and .log == []'
run "not before a day" nodes 0 "the last try gave up"

# Talos went back by itself
cluster 3 '.upgrade = "goes-back"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2 restarted"
run "went back" nodes 1 "went back by itself" '.nodes[2].cordoned == false and .configmaps.state.failed_talos == "v1.15.0"'
run "no second try" nodes 0 "failed on a node before"

# the run was killed before the restart, then the upgrade fails
cluster 3 '.upgrade = "nothing"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2"
run "not yet" nodes 0 "not healthy yet"
run "once more" nodes 0 "tries it once more"
run "upgrade" nodes 0 "sf-2"
run "not yet" nodes 0 "not healthy yet"
run "no restart" nodes 1 "after two tries" '.nodes[2].cordoned == false'

# new version, sick: rollback
cluster 3
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2 restarted"
turn '.sick = true'
run "sick" nodes 0 "not healthy yet"
run "rolls back" nodes 1 "rolls it back to v1.14.8" '.log[-1] == "rollback sf-2" and .nodes[2].cordoned'
turn '.sick = false'
run "is back" nodes 0 "back on Talos v1.14.8" '.nodes[2].cordoned == false'

# the node stays away
cluster 3 '.upgrade = "dies"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2"
run "away" nodes 0 "not healthy yet"
run "gone" nodes 1 "a human must look" '.nodes[2].cordoned'
turn '.nodes[2] |= (.up = true | .talos = "v1.15.0" | .boot = 2)'
run "goes on when it is back" nodes 0 "uncordoned"

# the canary fails, on a lone node too
for count in 3 1; do
  cluster $count
  NODE_NAME=sf-0
  run "cordon" nodes 0 "is cordoned"
  run "upgrade" nodes 0 "restarted" ".log[0] | endswith(if $count == 1 then \"deletes\" else \"evicts\" end)"
  run "check" nodes 0 "uncordoned"
  run "ask" nodes 0 "canary v1.15.0-"
  if [ $count = 3 ]; then answer failed; else turn '.now += 14400'; fi
  run "canary fails" nodes 1 "the canary failed"
  run "rolls back" nodes 0 "goes back to Talos v1.14.8" '.log[-1] | startswith("rollback")'
  run "is back" nodes 0 "back on Talos v1.14.8" '[.nodes[].cordoned] | any | not'
  run "stays there" nodes 0 "failed on a node before"
done

# Kubernetes fails: a stop, no way back
cluster 3 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4" | .upgrade = "breaks"'
run "kubernetes fails" kubernetes 1 "there is no automatic way back"
run "kubernetes stays" kubernetes 0 "failed before"
cluster 3 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4"'
run "kubernetes" kubernetes 0 "is in place"
run "ask" kubernetes 0 "canary v1.38.0-"
answer failed
run "kubernetes canary fails" kubernetes 1 "no automatic way back"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
