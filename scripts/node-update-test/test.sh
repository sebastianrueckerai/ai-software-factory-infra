#!/bin/sh
# Offline test of k8s/platform/node-update/update.sh against a cluster of stubs
# (bin/kubectl): from the repository root, sh scripts/node-update-test/test.sh
here=$(cd "$(dirname "$0")" && pwd)
STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT
mkdir "$STATE/tmp" "$STATE/snapshots"
cp "$here/bin/talosctl" "$STATE/image"
sed "s|/tmp/|$STATE/tmp/|g; s|/snapshots/|$STATE/snapshots/|g; s|/talosctl/talosctl|$STATE/image|g" \
  "$here/../../k8s/platform/node-update/update.sh" >"$STATE/update.sh"
export STATE PATH="$here/bin:$PATH" KUBERNETES_SERVICE_HOST=10.96.0.1 NODE_NAME=elsewhere POD_UID=me STORE=forgejo
hex=d9ff89777e246792e7642abd3220a616afb4e49822382e4213a2e528ab826fe5
pins() {
  export TALOS=factory.talos.dev/installer/$hex:v1.15.0@sha256:$hex KUBERNETES=v1.38.0
  export TALOSCTL=ghcr.io/siderolabs/talosctl:v1.15.0@sha256:$hex
  export ETCD=registry.k8s.io/etcd:v3.7.5@sha256:$hex PAUSE=registry.k8s.io/pause:3.10.2@sha256:$hex
}
pins
pass=0 fail=0

# 2026-12-27 12:00 UTC; sf-0 holds the primary, sf-1 two volumes, sf-2 one
cluster() { # <nodes> [<jq change>]
  jq -n --argjson count "$1" --arg hex "$hex" '{
    now: 1798372800, old: "v1.14.8", talosctl: "v1.15.0", schematic: $hex, kubernetes: "v1.38.0",
    upgrade: "works", sick: false, litellm: 1, primary: "sf-0", coredns: "ours", coredns_after: "ours",
    rollback: "works", snapshot: "works", etcd: "", drain: "works", drain_takes: 0, upgrade_takes: 0, tied: "", dies_at: {}, uncordoned: [], dead: [], moved: [], store_label: "forgejo", store: "sha256:\($hex)",
    pods: {}, guard: {}, runs: [], lease: {spec: {}}, log: [],
    configmaps: {state: {}, "node-canary-request": {}, "node-canary-result": {}},
    nodes: [range($count) | {name: "sf-\(.)", ip: "10.0.1.1\(.)", talos: "v1.14.8", boot: 1, up: true, cordoned: false, volumes: [0, 2, 1][.], memory: "9000000Ki", asks: [], images: {}}]}' >"$STATE/cluster.json"
  [ -z "${2:-}" ] || turn "$2"
}
turn() { jq "$1" "$STATE/cluster.json" >"$STATE/new" && mv "$STATE/new" "$STATE/cluster.json"; }
answer() { turn ".configmaps[\"node-canary-result\"] = {id: .configmaps.state.canary, result: \"$1\"}"; }
# <name> <mode> <wanted exit> <text of the line> [<jq that must hold>], 10 minutes after the last
run() {
  turn '.now += 600'
  line=$(sh -c 'export RUN=$$; exec sh "$STATE/update.sh" "$1"' - "$2" 2>&1)
  code=$?
  if [ "$code" = "$3" ] && printf '%s\n' "$line" | grep -qF -- "$4" && jq -e "${5:-true}" "$STATE/cluster.json" >/dev/null; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $1: exit $code: $line"
    jq -c '{state: .configmaps.state, log, nodes: [.nodes[] | [.name, .talos, .cordoned]]}' "$STATE/cluster.json"
  fi
}

cluster 3 '.nodes[].talos = "v1.15.0"'
run "nothing behind" nodes 0 "nothing to do" '.log == [] and .configmaps.state.done_talos == "v1.15.0"'
run "nothing behind" kubernetes 0 "nothing to do" '.log == [] and .configmaps.state.done_kubernetes == "v1.38.0"'

# three nodes: the canary after the first, the order, the wait for a session
cluster 3 '.pods["sf-2"] = ["factory-agents-gate-factory", "factory-agents-t-1"] | .kubernetes = "v1.37.4"'
run "fewest volumes first" nodes 0 "sf-2 is cordoned" '.nodes[2] | .cordoned and .labelled'
run "kubernetes waits for the nodes" kubernetes 0 "Kubernetes waits"
run "waits for the session" nodes 0 "waits for its agent pods" '.log == []'
turn '.pods["sf-2"] = ["factory-agents-gate-factory"]'
NODE_NAME=sf-2 run "not from the node itself" nodes 0 "this run is on sf-2" '.log == []'
run "upgrades past the gate" nodes 0 "sf-2 restarts" '[.log[] | select(startswith("pull") | not)] == ["drain sf-2 evicts", "wait", "drain sf-2 evicts the store", "upgrade sf-2"]'
run "checks, then uncordons" nodes 0 "uncordoned" '.nodes[2] | (.cordoned or .labelled) | not'
turn '.litellm = 0'
run "waits for the workloads" nodes 0 "Deployment platform/litellm"
turn '.litellm = 1 | .target_primary = "sf-2"'
run "waits for the database's switchover" nodes 0 "Cluster platform/sf"
turn '.target_primary = "sf-1"'
run "asks the canary" nodes 0 "canary v1.15.0-" '.configmaps["node-canary-request"].node == "sf-2"'
run "waits for the canary" nodes 0 "has no answer yet"
answer proven
run "proven" nodes 0 "the canary proved" '.configmaps.state.done_talos == ""'
run "then the other one" nodes 0 "sf-1 is cordoned"
run "upgrade" nodes 0 "sf-1 restarts"
run "check" nodes 0 "uncordoned"
run "one canary per version" nodes 0 "sf-1 is done"
run "the primary's node last" nodes 0 "sf-0 is cordoned"
run "upgrade" nodes 0 "sf-0 restarts"
run "check" nodes 0 "uncordoned"
run "settle" nodes 0 "sf-0 is done" '.configmaps.state.done_talos == "v1.15.0"'
run "all done" nodes 0 "nothing to do" '.configmaps.state.done_talos == "v1.15.0"'
turn '.coredns_after = "talos"'
run "kubernetes" kubernetes 0 "Kubernetes v1.38.0 is in place" '.log[-2:] == ["snapshot", "upgrade-k8s"] and .coredns == "ours"'
turn '.coredns = "theirs"'
run "coredns must come back" kubernetes 0 "coredns"
turn '.coredns = "ours"'
run "nodes wait for kubernetes" nodes 0 "the nodes wait"
run "kubernetes canary" kubernetes 0 "canary v1.38.0-" '.configmaps.state.done_kubernetes == ""'
answer proven
run "kubernetes done" kubernetes 0 "the update is done" '.configmaps.state | .done_kubernetes == "v1.38.0" and .failed_kubernetes == ""'
run "kubernetes stays" kubernetes 0 "nothing to do"

# part-guard asks for an etcd snapshot: one for each of its backups, whatever
# the nodes do, and a failed one is made by the next run
rm -f "$STATE/snapshots/"*.db
cluster 3 '.nodes[].talos = "v1.15.0" | .guard = {job: "backup", step: "base", key: "0123456789ab"} | .snapshot = "fails"'
run "the guard's snapshot fails" kubernetes 0 "the next run tries again" '.log == [] and .configmaps.state.snapshot_for == null and .configmaps.state.stopped == null'
turn '.snapshot = "works"'
run "the guard's snapshot" kubernetes 0 "etcd snapshot" '.log == ["snapshot"] and .configmaps.state.snapshot_for == "0123456789ab" and (.configmaps.state.snapshot | test("^etcd-v1[.]38[.]0-20261227T[0-9]{6}[.]db$"))'
snapshots() { # <wanted count>: the state names a whole file of the claim, one of so many
  set -- "$1" "$STATE/snapshots/"*.db
  if [ $# = $(($1 + 1)) ] && [ "$(cat "$STATE/snapshots/$(jq -r .configmaps.state.snapshot "$STATE/cluster.json")")" = etcd ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $1 snapshots: $*"
  fi
}
snapshots 1
run "one for each backup" kubernetes 0 "nothing to do" '.log == ["snapshot"]'
turn '.guard.key = "ba9876543210" | .configmaps.state.phase = "waiting" | .configmaps.state.node = "sf-2"'
run "while a node moves too" kubernetes 0 "Kubernetes waits" '.log == ["snapshot", "snapshot"] and .configmaps.state.snapshot_for == "ba9876543210"'
turn '.guard = {job: "restore", step: "hold", key: "aaaaaaaaaaaa"}'
run "none for a restore" kubernetes 0 "Kubernetes waits" '.log == ["snapshot", "snapshot"]'
turn '.guard = {job: "backup", step: "base", key: "bbbbbbbbbbbb"}'
run "the job of the nodes has no claim" nodes 0 "" '[.log[] | select(. == "snapshot")] | length == 2'
i=0
while i=$((i + 1)) && [ $i -le 12 ]; do touch -d "2026-12-26 12:00:$((i + 10))" "$STATE/snapshots/etcd-v1.37.4-20261226T1200$((i + 10)).db"; done
run "the newest ten stay" kubernetes 0 "etcd snapshot" '.configmaps.state.snapshot_for == "bbbbbbbbbbbb"'
snapshots 10
rm -f "$STATE/snapshots/"*.db

# refusals
cluster 3 '.nodes[1].talos = "v1.15.1"'
run "downgrade" nodes 1 "older than the running v1.15.1" '.log == []'
run "the same stop fails one run" nodes 0 "marked as failed" '.configmaps.state.failed_talos == "v1.15.0"'
cluster 3 '.nodes[1].talos = "v1.13.9"'
run "jump" nodes 1 "more than one minor"
cluster 3 '.now = 1798335600' # 01:40 with run's 10 minutes
run "backup window" nodes 0 "between 01:30 and 03:30"
cluster 3 '.nodes[1].cordoned = true'
run "a human's cordon" nodes 1 "not by this job"
run "said once" nodes 0 "goes on by itself"
turn '.nodes[1].cordoned = false'
run "goes on" nodes 0 "sf-2 is cordoned"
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
run "upgrade" nodes 0 "sf-2 restarts"
run "went back" nodes 1 "went back by itself" '.nodes[2].cordoned == false and .configmaps.state.failed_talos == "v1.15.0"'
run "no second try" nodes 0 "marked as failed"

# the run was killed before the restart, then the upgrade fails
cluster 3 '.upgrade = "nothing"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2"
run "not yet" nodes 0 "not healthy yet"
run "once more" nodes 0 "tries it once more"
run "upgrade" nodes 0 "sf-2"
run "not yet" nodes 0 "not healthy yet"
run "no restart" nodes 1 "after two tries" '.nodes[2].cordoned == false'

# the versions files name nothing but the makers' releases
for bad in \
  "TALOS=evil.example/installer/$hex:v1.15.0@sha256:$hex" \
  "TALOS=factory.talos.dev.evil.example/installer/$hex:v1.15.0@sha256:$hex" \
  "TALOS=factory.talos.dev/installer/$hex:v1.15.0" \
  "TALOS=factory.talos.dev/installer/$hex:latest@sha256:$hex" \
  "TALOS=factory.talos.dev/other/$hex:v1.15.0@sha256:$hex" \
  "TALOS=" \
  "TALOSCTL=ghcr.io/evil/talosctl:v1.15.0@sha256:$hex" \
  "TALOSCTL=ghcr.io/siderolabs/talosctl:v1.15.0" \
  "ETCD=registry.k8s.io/etcd:v3.7.5" \
  "ETCD=evil.example/etcd:v3.7.5@sha256:$hex" \
  "PAUSE=registry.k8s.io/etcd:3.10.2@sha256:$hex" \
  "KUBERNETES=v1.38.0 --kubelet-image=evil.example/kubelet" \
  "KUBERNETES=v1.38.0
evil" \
  "KUBERNETES=1.38"; do
  for m in nodes kubernetes; do
    cluster 3
    export "${bad?}"
    run "refuses $bad" $m 1 "sets ${bad%%=*} to" '.log == []'
    pins
  done
done
cluster 3
run "cordon" nodes 0 "sf-2 is cordoned"
run "Talos gets the digest" nodes 0 "sf-2 restarts" '.image | endswith("@sha256:'$hex'")'

# the drain takes Forgejo down, which is tied to the node
cluster 3 '.tied = "sf-2" | .drain = "fails" | .drain_takes = 900'
run "cordon" nodes 0 "sf-2 is cordoned"
run "the drain times out" nodes 0 "did not end in 15 minutes" '.litellm == 0'
turn '.drain = "works"'
run "drains again past what it took down" nodes 0 "sf-2 restarts"
run "check" nodes 0 "uncordoned" '.litellm == 1'
cluster 3 '.tied = "sf-2" | .drain = "killed"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "killed in the drain" nodes 137 ""
run "goes on" nodes 0 "sf-2 restarts"
cluster 3 '.tied = "sf-2" | .drain = "fails" | .drain_takes = 900'
run "cordon" nodes 0 "sf-2 is cordoned"
run "drain 1" nodes 0 "did not end in 15 minutes"
run "drain 2" nodes 0 "did not end in 15 minutes"
run "drain 3" nodes 0 "did not end in 15 minutes"
run "an hour is the most" nodes 1 "for an hour: sf-2 is uncordoned" '.nodes[2].cordoned == false and .litellm == 1'

# the node gets what its new Talos starts with before anything leaves it
etcd=registry.k8s.io/etcd:v3.7.5
cluster 3 '.nodes[2].images = {system: {"'$etcd'": "sha256:maker"}, cri: {"registry.k8s.io/pause:3.10.2": "sha256:'$hex'"}} | .store = "fails"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "no store, no drain" nodes 0 "did not get the images" '.log == []'
turn '.store = "sha256:maker"'
run "the maker's answer is not the store's" nodes 0 "not the store's" 'any(.log[]; startswith("drain")) | not'
turn '.store = "sha256:'$hex'" | .log = []'
run "the store's takes its place" nodes 0 "sf-2 restarts" '.log[:3] == ["remove '$etcd'", "pull '$etcd'", "drain sf-2 evicts"] and .nodes[2].images.system["'$etcd'"] == "sha256:'$hex'"'
cluster 3 '.store = "fails"'
run "cordon" nodes 0 "sf-2 is cordoned"
turn '.now += 86400'
run "a day without the store" nodes 1 "did not come from the store: sf-2 is uncordoned" '.nodes[2].cordoned == false'
cluster 3
ETCD=registry.k8s.io/etcd:v3.7.4@sha256:$hex
run "another etcd than Talos starts" nodes 1 "does not start with registry.k8s.io/etcd:v3.7.4" '.log == [] and (any(.nodes[]; .cordoned) | not)'
run "said once" nodes 0 "does not start with"
pins
run "goes on" nodes 0 "sf-2 is cordoned" '.configmaps.state.stopped == ""'

# the store's pods have another label than the job knows
cluster 3 '.store_label = "forge"'
run "no pod of the store" nodes 1 "Set STORE in k8s/platform/node-update/cronjob.yaml" '.log == [] and (any(.nodes[]; .cordoned) | not) and .configmaps.state.stopped == "store:forgejo"'
run "said once" nodes 0 "app.kubernetes.io/name=forgejo"
STORE=forge run "goes on with the right one" nodes 0 "sf-2 is cordoned" '.configmaps.state.stopped == ""'

# the store goes once the others are ready elsewhere: 12:20 plus 30 seconds
cluster 3 '.moved = [{name: "history", created: "2026-12-27T12:20:01Z", ready_at: 1798374030}, {name: "old", created: "2026-12-27T12:19:59Z", ready_at: 1800000000},
  {name: "tied", created: "2026-12-27T12:20:01Z", ready_at: 1800000000, tied: true}, {name: "backup", created: "2026-12-27T12:20:01Z", ready_at: 1800000000, owner: "Job"}]'
run "cordon" nodes 0 "sf-2 is cordoned"
run "waits for those that have a place" nodes 0 "sf-2 restarts" '[.log[] | select(startswith("pull") | not)] == ["drain sf-2 evicts", "wait", "wait", "wait", "wait", "wait", "wait", "drain sf-2 evicts the store", "upgrade sf-2"]'
cluster 3 '.moved = [{name: "history", created: "2026-12-27T12:20:01Z", ready_at: 1800000000}]'
run "cordon" nodes 0 "sf-2 is cordoned"
run "10 minutes at most" nodes 0 "not ready elsewhere after 10 minutes, sf-2 restarts all the same: platform/history" '([.log[] | select(. == "wait")] | length) == 120 and .log[-1] == "upgrade sf-2"'

# killed between two writes: after the mark, before the command
cluster 3 '.tied = "sf-2" | .dies_at = {phase: "booting"}'
run "cordon" nodes 0 "sf-2 is cordoned"
run "killed before the upgrade" nodes 137 "" '.log[-1] == "drain sf-2 evicts the store"'
run "not yet" nodes 0 "not healthy yet"
run "once more" nodes 0 "tries it once more"
run "past what the drain took down" nodes 0 "sf-2 restarts"
run "check" nodes 0 "uncordoned"
cluster 3 '.dies_at = {phase: "waiting"}'
run "killed before the cordon" nodes 137 "" '.nodes[2].cordoned == false'
run "cordons and goes on" nodes 0 "sf-2 restarts" '.nodes[2].cordoned'
turn '.dies_at = {drained: ""}'
run "killed after the uncordon" nodes 137 "" '.nodes[2].cordoned == false'
run "checks again" nodes 0 "uncordoned" '.configmaps.state.phase == "settling"'
turn '.dies_at = {phase: "canary"}'
run "killed before the canary is asked" nodes 137 "" '.configmaps["node-canary-request"] == {}'
run "asks it" nodes 0 "canary v1.15.0-" '.configmaps["node-canary-request"].id == .configmaps.state.canary'

# a long drain and a slow upgrade leave the node its whole 15 minutes
cluster 1 '.drain_takes = 890 | .upgrade_takes = 300 | .dies_at = {phase: "booting"}'
NODE_NAME=sf-0
run "cordon" nodes 0 "sf-0 is cordoned"
run "a lone node's run dies" nodes 137 ""
turn '.nodes[0] |= (.talos = "v1.15.0" | .boot = 2) | .sick = true'
run "still starts" nodes 0 "not healthy yet"
turn '.sick = false'
run "is not rolled back" nodes 0 "uncordoned" 'any(.log[]; startswith("rollback")) | not'
NODE_NAME=elsewhere

# new version, sick, with a session on it: it stays cordoned, the rollback waits
cluster 3 '.tied = "sf-2"'
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2 restarts"
turn '.sick = true | .etcd = "sf-2" | .pods["sf-2"] = ["factory-agents-t-1"]'
run "sick" nodes 0 "not healthy yet" '.nodes[2].cordoned and .uncordoned == []'
run "will roll back" nodes 1 "roll sf-2 back to v1.14.8" '.nodes[2].cordoned and (any(.log[]; startswith("rollback")) | not)'
run "waits for the session" nodes 0 "waits for its agent pods" 'any(.log[]; startswith("rollback")) | not'
turn '.pods = {} | .rollback = "lost" | .drain = "fails"'
run "rolls back past a drain that hangs" nodes 0 "goes back to Talos v1.14.8" '.log[-1] == "rollback sf-2"'
turn '.rollback = "works"'
run "sends it again" nodes 0 "sent again" '.nodes[2].talos == "v1.14.8"'
turn '.sick = false | .etcd = ""'
run "is back, one rollback was enough" nodes 0 "back on Talos v1.14.8" '.nodes[2].cordoned == false and ([.log[] | select(startswith("rollback"))] | length) == 2'
cluster 3
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2 restarts"
turn '.sick = true'
run "sick" nodes 0 "not healthy yet"
run "will roll back" nodes 1 "roll sf-2 back"
turn '.dies_at = {phase: "booting"}'
run "killed before the rollback" nodes 137 ""
run "sends it" nodes 0 "sent again" '.nodes[2].talos == "v1.14.8"'

# Cilium's pod was turned away while the node went down
cluster 3
run "cordon" nodes 0 "sf-2 is cordoned"
run "upgrade" nodes 0 "sf-2 restarts"
turn '.sick = true | .dead = [{name: "cilium", owner: "DaemonSet"}, {name: "backup", owner: "Job"}]'
run "the dead pod goes, a Job's stays" nodes 0 "deleted the dead pod kube-system/pods/cilium" '[.dead[].name] == ["backup"] and .sick == false'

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
  run "cordon" nodes 0 "is cordoned" "any(.nodes[]; .labelled) == ($count == 3)"
  run "upgrade" nodes 0 "restarts" ".log[3] | endswith(if $count == 1 then \"deletes\" else \"evicts\" end)"
  run "check" nodes 0 "uncordoned"
  run "ask" nodes 0 "canary v1.15.0-"
  if [ $count = 3 ]; then answer failed; else turn '.now += 14400'; fi
  run "canary fails" nodes 1 "the canary failed"
  run "rolls back with the etcd from before" nodes 0 "goes back to Talos v1.14.8" '(.log[-1] | startswith("rollback")) and any(.log[]; . == "pull registry.k8s.io/etcd:v3.6.1")'
  run "is back" nodes 0 "back on Talos v1.14.8" '[.nodes[].cordoned] | any | not'
  run "stays there" nodes 0 "marked as failed"
done

# Kubernetes fails: a stop, no way back
cluster 3 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4" | .upgrade = "breaks"'
run "kubernetes fails" kubernetes 1 "there is no automatic way back"
run "kubernetes stays" kubernetes 0 "marked as failed" '.configmaps.state.failed_kubernetes == "v1.38.0"'
cluster 3 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4"'
run "kubernetes" kubernetes 0 "is in place"
run "ask" kubernetes 0 "canary v1.38.0-"
answer failed
run "kubernetes canary fails" kubernetes 1 "no automatic way back"
run "it runs and is not done" kubernetes 0 "marked as failed" '.configmaps.state | .failed_kubernetes == "v1.38.0" and .done_kubernetes == ""'
KUBERNETES=v1.37.4
run "the old pin again" kubernetes 0 "nothing to do" '.log == ["snapshot", "upgrade-k8s"] and .configmaps.state.failed_kubernetes == "v1.38.0"'
KUBERNETES=v1.38.1
run "a newer one starts" kubernetes 0 "is in place" '.configmaps.state.failed_kubernetes == "" and .kubernetes == "v1.38.1"'
pins

# the pin goes back after a failure: the nodes that moved stay, and the next
# version takes all of them
cluster 3 '.old = "v1.14.8" | .configmaps.state = {failed_talos: "v1.15.0"} | .nodes[2].talos = "v1.15.0" | .talosctl = "v1.14.8"'
TALOS=factory.talos.dev/installer/$hex:v1.14.8@sha256:$hex
run "the old pin again" nodes 0 "nothing to do until a newer version" '.log == [] and .configmaps.state == {failed_talos: "v1.15.0", seen_talos: "v1.14.8"}'
turn '.nodes[2].talos = "v1.14.8"'
run "every node on the old one" nodes 0 "nothing to do" '.log == [] and .configmaps.state == {failed_talos: "v1.15.0", done_talos: "v1.14.8", seen_talos: "v1.14.8"}'
TALOS=factory.talos.dev/installer/$hex:v1.15.1@sha256:$hex
turn '.talosctl = "v1.15.1" | .nodes[2].talos = "v1.15.0"'
run "a newer version starts" nodes 0 "is cordoned for Talos v1.15.1" '.configmaps.state.failed_talos == ""'
pins

# Every stop stands in the state while its reason stands, and the first run
# after that takes it away. A version marked as failed is such a reason.
stops() { # <key> <mode> <text>: the run that stops, and the one after it
  run "$1 stops" "$2" 1 "$3" ".configmaps.state.stopped | startswith(\"$1:\") or . == \"$1\""
  run "$1 stands" "$2" 0 "" ".configmaps.state.stopped | startswith(\"$1:\") or . == \"$1\""
}
gone() { run "$1 is gone" "$2" 0 "$3" '.configmaps.state.stopped == ""'; }                                            # <key> <mode> <text>
failed() { run "$1 is gone, the failure stands" nodes 0 "$2" '.configmaps.state.stopped == "failed:talos:v1.15.0"'; } # <key> <text>
installer() { TALOS=factory.talos.dev/installer/$hex:$1@sha256:$hex; }
updating() { # <change of the cluster>: sf-2 is on its way
  cluster 3 "$1"
  run "cordon" nodes 0 "sf-2 is cordoned"
  run "upgrade" nodes 0 "sf-2"
}
sick() { # a node that is to go back
  updating .
  turn '.sick = true'
  run "sick" nodes 0 "not healthy yet"
}
kube='.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4"'

for m in nodes kubernetes; do
  for name in TALOS TALOSCTL KUBERNETES; do
    cluster 3 "$kube"
    export "$name=evil"
    stops "refused:$name" $m "sets $name to"
    pins
    # the other job's run may be the first one
    gone "refused:$name" nodes "nothing to do"
  done
done

cluster 3 '.nodes[].talos = "v1.15.1"'
stops refused:talos nodes "older than"
run "the other job leaves it" kubernetes 0 "everything runs" '.configmaps.state.stopped == "refused:talos:v1.15.0"'
installer v1.15.1
gone refused:talos nodes "everything runs"
pins
cluster 3 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.36.0"'
stops refused:kubernetes kubernetes "more than one minor"
run "the other job leaves it" nodes 0 "everything runs" '.configmaps.state.stopped == "refused:kubernetes:v1.38.0"'
KUBERNETES=v1.36.0
gone refused:kubernetes kubernetes "everything runs"
pins

cluster 3
: >"$STATE/image"
stops no-talosctl nodes "holds no /talosctl"
cp "$here/bin/talosctl" "$STATE/image"
gone no-talosctl nodes "sf-2 is cordoned"
cluster 3 '.talosctl = "v1.14.8"'
stops talosctl nodes "must be the same version"
turn '.talosctl = "v1.15.0" | .litellm = 0'
gone talosctl nodes "nothing was started"
updating .
turn '.talosctl = "v1.14.8"'
stops talosctl nodes "must be the same version"
turn '.talosctl = "v1.15.0" | .etcd = "sf-1" | .now -= 1200'
gone talosctl nodes "not healthy yet"
sick
run "will roll back" nodes 1 "roll sf-2 back"
turn '.talosctl = "v1.14.8"'
stops talosctl nodes "must be the same version"
turn '.talosctl = "v1.15.0" | .etcd = "sf-1"'
failed talosctl "sf-2 is not restarted"

cluster 3 '.nodes[1].cordoned = true'
stops cordoned nodes "not by this job"
run "the other job leaves it" kubernetes 0 "everything runs" '.configmaps.state.stopped == "cordoned:sf-1"'
turn '.nodes[1].cordoned = false | .now = 1798421400' # 01:30 UTC
gone cordoned nodes "between 01:30 and 03:30"
cluster 3 '.nodes[1].cordoned = true'
stops cordoned nodes "not by this job"
installer v1.14.8
gone cordoned nodes "everything runs"
pins
cluster 3 "$kube | .nodes[1].cordoned = true"
stops cordoned kubernetes "not by this job"
turn '.nodes[0].talos = "v1.14.8"'
gone cordoned kubernetes "Kubernetes waits"
cluster 3 '.schematic = "other"'
stops schematic nodes "schematic 'other'"
turn ".schematic = \"$hex\" | .litellm = 0"
gone schematic nodes "nothing was started"

# no try of the same version for a day, and another version is not the one that gave up
cluster 3 '.pods["sf-2"] = ["factory-agents-t-1"]'
run "cordon" nodes 0 "sf-2 is cordoned"
turn '.now += 86400'
stops gaveup nodes ""
turn '.now += 86400'
gone gaveup nodes "sf-2 is cordoned"
turn '.now += 86400'
stops gaveup nodes ""
installer v1.15.1
gone gaveup nodes "the last try gave up"
pins

sick
turn '.pods["sf-2"] = ["factory-agents-t-1"] | .drain = "fails"'
stops unhealthy nodes ""
turn '.now += 86400 | .configmaps.state.drained = "1"'
stops held nodes "cannot go back"
turn '.pods = {} | .etcd = "sf-1"'
stops etcd nodes "cannot go back"
turn '.etcd = "" | .rollback = "lost"'
failed etcd "goes back to Talos v1.14.8"
turn '.nodes[2].up = false | .now += 900'
stops norollback nodes "is not back on v1.14.8"
turn '.nodes[2] |= (.up = true | .talos = "v1.14.8" | .boot += 1) | .sick = false'
failed norollback "is back on Talos v1.14.8"
run "it stands" nodes 0 "marked as failed" '.configmaps.state.stopped == "failed:talos:v1.15.0"'
installer v1.14.8
gone failed nodes "everything runs"
pins
sick
turn '.pods["sf-2"] = ["factory-agents-t-1"]'
stops unhealthy nodes ""
turn '.now += 86400 | .configmaps.state.drained = "1"'
stops held nodes "cannot go back"
turn '.pods = {} | .etcd = "sf-1" | .configmaps.state.since = "\(.now)"'
failed held "is not restarted"

# a rollback that gives up leaves the node on the failed version
updating .
run "check" nodes 0 "uncordoned"
run "ask" nodes 0 "canary v1.15.0-"
answer failed
turn '.pods["sf-2"] = ["factory-agents-t-1"]'
run "canary fails" nodes 1 "the canary failed"
turn '.now += 86400'
stops gaveup nodes ""
installer v1.14.8
run "the node is still on it" nodes 0 "stays there" '.configmaps.state.stopped == "gaveup:sf-2:v1.15.0"'
installer v1.15.1
turn '.talosctl = "v1.15.1" | .pods = {} | .litellm = 0 | .sick = false'
gone gaveup nodes "nothing was started"
pins
cluster 1 '.nodes[].talos = "v1.15.0" | .kubernetes = "v1.37.4" | .configmaps.state = {failed_talos: "v1.15.0", stopped: "gaveup:sf-0:v1.15.0", stopped_by: "nodes"}'
run "no Kubernetes on a failed Talos" kubernetes 0 "Kubernetes waits" '.log == [] and .configmaps.state.stopped == "gaveup:sf-0:v1.15.0"'

for how in goes-back nothing; do
  updating ".upgrade = \"$how\""
  key=rolledback
  if [ $how = nothing ]; then
    key=norestart
    run "not yet" nodes 0 "not healthy yet"
    run "once more" nodes 0 "tries it once more"
    run "upgrade" nodes 0 "sf-2"
    run "not yet" nodes 0 "not healthy yet"
  fi
  stops $key nodes ""
  # by hand, as talos/README.md tells for one more try
  turn 'del(.configmaps.state.failed_talos) | .litellm = 0'
  gone $key nodes "nothing was started"
done

updating '.upgrade = "dies"'
run "away" nodes 0 "not healthy yet"
stops gone nodes "a human must look"
turn '.nodes[2] |= (.up = true | .talos = "v1.15.0" | .boot = 2)'
gone gone nodes "uncordoned"
turn '.litellm = 0 | .now += 1800'
stops unsettled nodes "No other node starts"
turn '.litellm = 1'
gone unsettled nodes "canary v1.15.0-"
answer failed
run "canary stops" nodes 1 "the canary failed" '.configmaps.state.stopped == "canary:sf-2:v1.15.0"'
run "canary stands on the way back" nodes 0 "goes back to" '.configmaps.state.stopped == "canary:sf-2:v1.15.0"'
run "canary stands" nodes 0 "is back" '.configmaps.state.stopped == "canary:sf-2:v1.15.0"'
installer v1.14.8
gone canary nodes "everything runs"
pins

cluster 3 "$kube | .snapshot = \"fails\""
stops snapshot kubernetes "the etcd snapshot failed"
turn '.snapshot = "works"'
gone snapshot kubernetes "is in place"
turn '.litellm = 0 | .now += 1800'
stops k8s-unsettled kubernetes "no automatic way back"
turn '.litellm = 1'
gone k8s-unsettled kubernetes "canary v1.38.0-"
answer failed
stops k8s-canary kubernetes ""
run "the other job leaves it" nodes 0 "everything runs" '.configmaps.state.stopped == "k8s-canary:v1.38.0"'
KUBERNETES=v1.38.1
gone k8s-canary kubernetes "is in place"
pins
cluster 3 "$kube | .upgrade = \"breaks\""
stops k8s kubernetes ""
installer v1.15.1
turn '.talosctl = "v1.15.1" | .litellm = 0'
gone "k8s, when the nodes start," nodes "nothing was started"
pins
cluster 3 '.configmaps.state.phase = "odd"'
stops phase nodes "unknown phase"
turn '.configmaps.state.phase = "idle"'
gone phase nodes "sf-2 is cordoned"

# the version that a job read, so factoryd knows which one a stop is about
cluster 3 "$kube"
run "seen, nothing to do" nodes 0 "everything runs" '.configmaps.state | .seen_talos == "v1.15.0" and .seen_talos == .done_talos and .seen_kubernetes == null'
cluster 3 '.nodes[].talos = "v1.15.0"'
run "seen, nothing to do" kubernetes 0 "everything runs" '.configmaps.state | .seen_kubernetes == "v1.38.0" and .seen_kubernetes == .done_kubernetes and .seen_talos == null'
cluster 3 '.nodes[].talos = "v1.15.1" | .kubernetes = "v1.36.0"'
run "seen, refused" nodes 1 "older than" '.configmaps.state | .seen_talos == "v1.15.0" and .seen_talos == .failed_talos'
installer v1.15.1
run "seen, refused" kubernetes 1 "more than one minor" '.configmaps.state | .seen_kubernetes == "v1.38.0" and .seen_kubernetes == .failed_kubernetes'
pins
cluster 3 '.nodes[1].cordoned = true'
run "seen, a halt" nodes 1 "not by this job" '.configmaps.state.seen_talos == "v1.15.0"'
run "seen, Kubernetes waits" kubernetes 0 "" '.configmaps.state.seen_kubernetes == "v1.38.0"'
seen() { # <mode> <what the file holds> <seen>
  cluster 3
  export "${2?}"
  run "seen of $2" "$1" 1 "sets ${2%%=*} to" ".configmaps.state | .seen_talos // .seen_kubernetes | . == \"$3\""
  pins
}
seen nodes "TALOS=evil.example/installer/$hex:v1.15.0@sha256:$hex" v1.15.0
seen nodes "TALOS=factory.talos.dev/installer/$hex:v1.15.0@sha256:short" v1.15.0
seen nodes "TALOS=factory.talos.dev/installer/$hex:v1.15.0" v1.15.0
seen nodes "TALOS=factory.talos.dev/installer/$hex:latest@sha256:$hex" latest
seen nodes "TALOS=evil" evil
seen kubernetes "KUBERNETES=1.38" 1.38
seen kubernetes "KUBERNETES=v1.38.0
failed_talos=v1.15.0" 'v1.38.0\nfailed_talos=v1.15.0'

updating '.upgrade = "goes-back"'
run "an old stop" nodes 1 "went back by itself" '.configmaps.state.seen_talos == "v1.15.0"'
installer v1.15.1
turn '.talosctl = "v1.15.1" | .dies_at = {seen_talos: "v1.15.1"}'
run "the other job does not say it" kubernetes 0 "" '.configmaps.state | .seen_talos == "v1.15.0" and .stopped == "rolledback:sf-2:v1.15.0"'
run "a run's first write" nodes 137 "" '.configmaps.state | .seen_talos == "v1.15.1" and .stopped == "rolledback:sf-2:v1.15.0"'
run "the same run takes the old stop away" nodes 0 "sf-2 is cordoned" '.configmaps.state | .seen_talos == "v1.15.1" and .stopped == ""'
pins

# the canary of Kubernetes goes where a session has room: 9000000Ki less 6Gi,
# less 1536Mi and less 2Gi
cluster 3 "$kube | .nodes[0].asks = [\"4Gi\", \"2Gi\"] | .nodes[1].asks = [\"1Gi\", \"512Mi\"] | .nodes[2].asks = [\"2147483648\"]"
run "kubernetes" kubernetes 0 "is in place"
run "the canary's node has the most room" kubernetes 0 "asked on sf-1" '.configmaps["node-canary-request"].node == "sf-1" and .configmaps.state.node == "sf-1"'

# The images of the pods are the admission policy's to refuse, by the pattern in
# admission.yaml; the script is inside one of them already.
# <name> <yes or no> <image> <a word of its pattern>
image() {
  pattern=$(sed -n "s/.*matches('\\(.*$4.*\\)').*/\\1/p" "$manifests/admission.yaml")
  got=no
  [ -z "$pattern" ] || ! printf '%s\n' "$3" | grep -qE "$pattern" || got=yes
  if [ -n "$pattern" ] && [ "$got" = "$2" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $1: $3 admitted: $got, the pattern is '$pattern'"
  fi
}
manifests=$here/../../k8s/platform/node-update
kubectl=$(PATH=${PATH#"$here/bin:"} command -v kubectl)
"$kubectl" kustomize "$manifests" >"$STATE/rendered.yaml"
job=$(sed -n 's/^JOB=//p' "$manifests/versions-job.env")
count=$(grep -cxF "            image: $job" "$STATE/rendered.yaml")
if [ "$count" = 2 ]; then pass=$((pass + 1)); else
  fail=$((fail + 1))
  echo "FAIL both CronJobs run the image of versions-job.env: $count do"
fi
image "the job's image" yes "$job" alpine
image "another registry" no "evil.example/alpine/k8s:1.36.7@sha256:$hex" alpine
image "a longer host" no "docker.io.evil.example/alpine/k8s:1.36.7@sha256:$hex" alpine
image "another name" no "docker.io/evil/k8s:1.36.7@sha256:$hex" alpine
image "no digest" no "docker.io/alpine/k8s:1.36.7" alpine
image "a tag that is no version" no "docker.io/alpine/k8s:latest@sha256:$hex" alpine
image "a short digest" no "docker.io/alpine/k8s:1.36.7@sha256:abc" alpine
image "not replaced" no "docker.io/alpine/k8s:versions-job.env" alpine
image "talosctl" yes "$(sed -n 's/^TALOSCTL=//p' "$manifests/versions-talos.env")" siderolabs
image "another talosctl" no "ghcr.io/evil/talosctl:v1.15.0@sha256:$hex" siderolabs

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
