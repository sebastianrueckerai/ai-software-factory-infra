#!/bin/sh
# Offline test of k8s/platform/part-guard: guard.sh against a cluster of stubs
# (bin/kubectl) and repos.py on a real dump file. From the repository root:
# sh scripts/part-guard-test/test.sh
# The four parts with data and Flux run beside each other, each as "test.sh PART".
# SHELL_UNDER_TEST names the shell that runs guard.sh, "busybox sh" for the
# one of its image, which takes its own programs before those of PATH.
here=$(cd "$(dirname "$0")" && pwd)
dir=$here/../../k8s/platform/part-guard
shell=${SHELL_UNDER_TEST:-sh}
set -u
STATE=$(mktemp -d) && [ -d "$STATE" ] || exit 1
trap 'rm -rf "${STATE:?}"' EXIT
sed "s|/tmp/|$STATE/tmp/|g; s|^BACKUPS=.*|BACKUPS=$STATE/backups|; s|/scripts/|$dir/|g; s|/var/run/secrets/openbao/|$STATE/|g
  s|SNAP=$STATE/tmp|SNAP=/tmp|
  s|^set -eu\$|&; date() { $here/bin/date \"\$@\"; }; sleep() { $here/bin/sleep \"\$@\"; }|" "$dir/guard.sh" >"$STATE/guard.sh"
printf jwt >"$STATE/token"
export STATE PATH="$here/bin:$PATH" POD_NAME=me POD_UID=me RUN=
pass=0 fail=0
report() { # <name> <0 when it passed> <what was seen>
  if [ "$2" = 0 ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $1: $3"
    jq -c '{ask: .objects["factory/configmap/part-move"].data, state: (.objects["part-guard/configmap/state"].data | del(.why)), dbs, bao, repos, met, aside, log: [.log[] | select(. != "patch configmap")]}' "$STATE/cluster.json"
  fi
}
turn() { jq "$1" "$STATE/cluster.json" >"$STATE/new" && mv "$STATE/new" "$STATE/cluster.json"; }
holds() { jq -e "$1" "$STATE/cluster.json" >/dev/null; }
stamp() { jq -rn --argjson t "$(jq .now "$STATE/cluster.json")" "\$t + $1 | todate"; }

# 2026-12-27 12:00 UTC, every part on its old version with old data
cluster() { # [<jq change>]
  rm -rf "${STATE:?}/tmp" "${STATE:?}/backups" "${STATE:?}/pod"
  mkdir "$STATE/tmp" "$STATE/backups" "$STATE/pod"
  jq -n 'def workload($kind; $ns; $part; $name): {key: "\($ns)/\($kind)s/\($name)", value: {kind: ($kind | if . == "deployment" then "Deployment" else "StatefulSet" end),
      metadata: {name: $name, namespace: $ns, part: $part, generation: 1}, spec: {replicas: 1, template: {spec: {volumes: [{name: "data", persistentVolumeClaim: {claimName: "gitea-shared-storage"}}]}}},
      status: {readyReplicas: 1, updatedReplicas: 1, observedGeneration: 1}}};
    def pod($ns; $part; $name): {key: "\($ns)/pods/\($name)", value: {metadata: {name: $name, part: $part}}};
    def template($v; $n): {template: {spec: {containers: [{image: "\($v)/\($n):v1@sha256:1"}]}}};
    def replicaset($v; $n; $r): {"flux-system/replicasets/\($n)-\($v)": {metadata: {name: "\($n)-\($v)", ownerReferences: [{uid: $n}], annotations: {"deployment.kubernetes.io/revision": $r}}, spec: template($v; $n)}};
    {now: 1798372800, admits: true, snapshots: true, log: [], met: [], runs: [], fail: {}, kill: 0, cuts: 0, starts: true, lingers: false, archives: true, free: 9000000, torn: 0, race: null, reads: 0, seen: null, lock: "", aside: null, proof: null, unpacked: null, helm_version: "v3.18.4",
     jobs: "works", base: "completed", flux: "works", size: 1, tables: 3, main: "main@1", applied: "main@1", bucket: {}, repos: "old",
     dbs: {forgejo: "old", temporal: "old", temporal_visibility: "old", litellm: "old", gateway: "factoryd"},
     bao: {initialized: true, sealed: false, data: "old", key: "parts"},
     helm: (["forgejo", "temporal", "litellm", "openbao"] | map({key: ., value: [{revision: 7, status: "deployed", manifest: "old"}]}) | from_entries),
     objects: (([workload("deployment"; "forgejo"; "forgejo"; "forgejo"), workload("deployment"; "platform"; "litellm"; "litellm"),
       workload("deployment"; "platform"; "temporal"; "temporal-frontend"), workload("deployment"; "platform"; "temporal"; "temporal-history"),
       workload("statefulset"; "platform"; "openbao"; "openbao"),
       pod("forgejo"; "forgejo"; "forgejo-pod"), pod("platform"; "litellm"; "litellm-pod"), pod("platform"; "temporal"; "temporal-frontend-pod"),
       pod("platform"; "temporal"; "temporal-history-pod"), pod("platform"; "openbao"; "openbao-0")] | from_entries) + {
       "flux-system/kustomization/flux-system": {spec: {}, status: {conditions: [{type: "Ready", status: "True"}]}},
       "part-guard/configmap/state": {data: {}}, "node-update/configmap/state": {data: {}}, "part-guard/lease/part-guard": {spec: {}},
       "part-guard/pod/me": {spec: {containers: [{image: "docker.io/alpine/k8s:1"}]}},
       "platform/clusters.postgresql.cnpg.io/sf-cluster": {status: {currentPrimary: "sf-cluster-2"}},
       "openbao-unseal/configmap/key-generation": {data: {fingerprint: "0123456789abcdef"}},
       "flux-system/kustomization/platform": {spec: {}}, "flux-system/gitrepository/flux-system": {metadata: {}, status: {}},
       "forgejo/helmrelease/forgejo": {spec: {}}, "platform/helmrelease/temporal": {spec: {}}, "platform/helmrelease/litellm": {spec: {}}, "platform/helmrelease/openbao": {spec: {}},
       "forgejo/cronjob/forgejo-dump": {spec: {jobTemplate: {spec: {template: {spec: {initContainers: [{name: "dump"}],
         containers: [{name: "upload", image: "git.aisoftwarefactory.world/upstream/docker.io/amazon/aws-cli:2@sha256:1", env: [{name: "BUCKET", value: "b"}], securityContext: {runAsUser: 1000}}]}}}}}}}
       + ([("source-controller", "kustomize-controller", "helm-controller", "notification-controller") as $n | replicaset("old"; $n; "3") + replicaset("new"; $n; "2") + {"flux-system/deployments/\($n)": {
           metadata: {name: $n, uid: $n, generation: 1, annotations: {"deployment.kubernetes.io/revision": "3"}}, spec: ({replicas: 1} + template("old"; $n)),
           status: {observedGeneration: 1, replicas: 1, updatedReplicas: 1, readyReplicas: 1}}}] | add))}' >"$STATE/cluster.json"
  [ -z "${1:-}" ] || turn "$1"
}
ask() { # <id> <part> <phase> <deadline, seconds from now>
  turn ".objects[\"factory/configmap/part-move\"] = {data: {id: \"$1\", part: \"$2\", phase: \"$3\", deadline: \"$(stamp "$4")\"}}"
}
# every controller runs its new version, which reconciles nothing
new_flux='reduce ("source-controller", "kustomize-controller", "helm-controller", "notification-controller") as $n (.flux = "new is broken";
  .objects["flux-system/replicasets/\($n)-new"] as $set | .objects["flux-system/deployments/\($n)"] |= (.spec.template = $set.spec.template | .metadata.annotations["deployment.kubernetes.io/revision"] = "4")
  | .objects["flux-system/replicasets/\($n)-new"].metadata.annotations["deployment.kubernetes.io/revision"] = "4")'
# the new version ran and changed the data, and the revert is on main
moves() { # <part>
  turn "(.dbs |= with_entries(if (.key | startswith(\"$1\")) then .value = \"new\" else . end))
    | (if \"$1\" == \"forgejo\" then .repos = \"new\" elif \"$1\" == \"openbao\" then .bao.data = \"new\" else . end)
    | (if \"$1\" == \"flux\" then $new_flux else .helm[\"$1\"] |= (map(.status = \"superseded\") + [{revision: 8, status: \"deployed\", manifest: \"new\"}]) end) | .main = \"main@3\" | .applied = \"main@2\""
}
state='.objects["part-guard/configmap/state"].data'
# one run, 2 minutes after the last; sets line and code. Before it the job
# node-update makes the etcd snapshot that a backup asks for
once() {
  turn ".now += 120 | if .snapshots and $state.job == \"backup\" then .objects[\"node-update/configmap/state\"].data = {snapshot_for: $state.key, snapshot: \"etcd-v1.db\"} else . end"
  line=$(sh -c 'export RUN=$$; exec '"$shell"' "$STATE/guard.sh"' 2>&1)
  code=$?
}
# <name> <wanted exit> <text of the line> [<jq that must hold>]
run() {
  once
  [ "$code" = "$2" ] && printf '%s\n' "$line" | grep -qF -- "$3" && holds "${4:-true}"
  report "$1" $? "exit $code: $line"
}
# <name> <wanted answer>: runs until the ask is answered, 40 at most
until_answer() {
  runs=0
  while runs=$((runs + 1)) && [ $runs -le 40 ]; do
    once
    [ "$code" = 0 ] || [ "$code" = 137 ] || break
    ! holds "$state as \$s | .objects[\"factory/configmap/part-move\"].data as \$a | \$s.id == \$a.id and \$s.deadline == \$a.deadline and \$s.job == \"\"" || break
  done
  holds "$state.phase == \"$2\""
  report "$1" $? "exit $code after $runs runs: $line"
}
kept() { # <name> <part> <the backups on the volume>
  has=$(cd "$STATE/backups/$2" && echo *)
  wrong=1
  [ "$has" != "$3" ] || wrong=0
  report "$1" $wrong "$has"
}
# every database, repository and snapshot is the old one, no old version met
# new data, and factoryd's own database is untouched
is_old='([.dbs[] | select(. != "factoryd")] | all(. == "old")) and .repos == "old" and .bao == {initialized: true, sealed: false, data: "old", key: "parts"}
  and .met == [] and .aside == null and .dbs.gateway == "factoryd" and (.dbs | length) == 5 and ([.objects[] | .spec.replicas? // empty] | all(. == 1))
  and ([.objects | to_entries[] | select(.key | startswith("flux-system/deployments/")) | .value.spec.template.spec.containers[0].image | startswith("old/")] | length == 4 and all)'
suspended='.objects["flux-system/kustomization/platform"].spec.suspend'

whole_part() { # <part>: backup, restore, and a kill after each write
  part=$1
  hr="$(case $part in forgejo) echo forgejo ;; *) echo platform ;; esac)/helmrelease/$part" few=6 on="Flux applied main@3 and runs again"
  if [ "$part" = flux ]; then
    hr=flux-system/kustomization/flux-system few=3 on="goes on with main@3" suspended=".objects[\"$hr\"].spec.suspend"
  fi
  cluster
  ask m1 "$part" backup 3600
  until_answer "$part: backup" backed-up
  holds "$suspended == null and ([.objects | keys[] | select(contains(\"backups.\"))] | length) == 1
    and ([.log[] | select(. == \"base backup\" or . == \"job dump\" or . == \"job test\")] == [\"base backup\", \"job dump\", \"job test\"])"
  report "$part: a base backup, then the repositories, and Flux goes on" $? ""
  turn '.log = []'
  run "$part: the answered ask is not done twice" 0 "is answered: backed-up" '.log == []'
  moves "$part"
  ask m1 "$part" merge 10800
  run "$part: merged" 0 "without a verdict its backup is restored at" '.log == []'
  ask m1 "$part" restore 3600
  until_answer "$part: restore" restored
  holds "$is_old and $suspended and .objects[\"$hr\"].spec.suspend"
  report "$part: old data, old version, Flux held" $? ""
  turn '.log = []'
  run "$part: the answered restore is not done twice" 0 "is answered: restored" '.log == []'
  ask m1 "$part" reverted 0
  run "$part: Flux reads main" 0 "Flux reads main again"
  run "$part: Flux goes on" 0 "$on" "$suspended == false and .objects[\"$hr\"].spec.suspend == false and .met == []"
  run "$part: over" 0 "nothing to do"

  # a run killed after each of its writes, in the backup and in the restore
  for phase in backup restore; do
    cluster
    ask m1 "$part" backup 7200
    if [ $phase = restore ]; then
      until_answer "$part: backup before the kills" backed-up
      moves "$part"
      ask m1 "$part" restore 3600
    fi
    rm -rf "${STATE:?}/before"
    mkdir "$STATE/before"
    cp -a "$STATE/cluster.json" "$STATE/backups" "$STATE/before/"
    n=0
    while n=$((n + 1)); do
      rm -rf "${STATE:?}/backups"
      cp -a "$STATE/before/." "$STATE/"
      turn ".kill = $n"
      until_answer "$part: killed after write $n of the $phase" "$(case $phase in backup) echo backed-up ;; *) echo restored ;; esac)"
      holds "$is_old and .kill == 0" || holds '.kill > 0' || report "$part: whole after kill $n of the $phase" 1 ""
      ! holds '.kill > 0' || break
    done
    reached=1
    [ $n -le $few ] || reached=0
    report "$part: the kills reached the end of the $phase" $reached "only $n writes"
    if [ $phase = backup ]; then
      kept "$part: one whole backup" "$part" m1
    fi
  done
}
if [ $# = 1 ]; then
  whole_part "$1"
  echo "$pass $fail"
  exit
fi
for part in forgejo temporal litellm openbao flux; do sh "$0" $part >"$STATE/$part.log" 2>&1 & done

cluster
run "no ask" 0 "asks nothing" '.log == []'

# no verdict: the guard restores by itself, once, and answers factoryd's own
# ask for it without a second restore
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm merge 10800
turn '.now += 10500'
run "before the deadline" 0 "without a verdict" ".dbs.litellm == \"new\""
until_answer "after 3 hours" restored
turn '.log = []'
run "restored once" 0 "is answered: restored" '.log == []'
ask m1 litellm restore 3600
run "factoryd asks for it later" 0 "since an earlier ask" '[.log[] | select(. != "patch configmap")] == []'
holds "$is_old and $state.phase == \"restored\" and $state.deadline == .objects[\"factory/configmap/part-move\"].data.deadline"
report "the later ask has its answer" $? ""
turn '.now += 10800'
run "Flux held for too long" 1 "Flux is held for 3 hours"
run "said once" 0 "Flux is held for 3 hours" "$state.stopped == \"held:m1\""
ask m2 litellm backup 3600
run "that stop stands through another card's ask" 0 "Flux is still held" "$state.stopped == \"held:m1\""
ask m1 litellm reverted 0
run "goes on" 0 "Flux reads main again" "$state.stopped == \"\" and $state.touched == \"\" and $state.let_go == \"yes\" and $state.held == \"m1\""

# factoryd asks while the guard restores by itself
cluster
ask m1 temporal backup 3600
until_answer "backup" backed-up
moves temporal
ask m1 temporal merge 60
run "begins" 0 "Flux is held"
ask m1 temporal restore 3600
until_answer "the same restore answers the new ask" restored
holds "$is_old and ([.log[] | select(. == \"rollback temporal\")] | length) == 1"
report "one rollback" $? ""

# asks that are ignored or refused
cluster
ask m1 litellm backup -60
run "a stale backup" 0 "stale and ignored" '.log == []'
ask m1 litellm merge -86500
run "a stale merge" 1 "more than a day ago" ".dbs.litellm == \"old\" and $suspended == null"
run "said once" 0 "more than a day ago" "$state.stopped == \"stale:m1\""
ask m1 litellm ended 0
run "the stale stop goes when the same card ends" 0 "is over" "$state.stopped == \"\""
ask m1 litellm merge -86500
run "stale again" 1 "more than a day ago"
ask m1 litellm restore -86500
run "a stale restore" 0 "stale and ignored" "$suspended == null and $state.stopped == \"\""
ask m2 litellm restore 3600
run "a restore without a backup" 1 "there is no backup of litellm for the move m2" "$state.phase == \"failed\" and $suspended == null"
run "a refused restore is not done twice" 0 "is answered: failed"
ask ../x litellm backup 3600
run "an id that is a path" 1 "cannot read (id)" "$state.phase == \"failed\""
ask m1 signoz backup 3600
run "an unknown part" 0 "knows no part signoz" "$state.phase == \"failed\""
ask m1 litellm merged 3600
run "an unknown phase" 1 "cannot read (phase)"
cluster '.runs = ["other"] | .objects["part-guard/lease/part-guard"].spec.holderIdentity = "other"'
ask m1 litellm backup 3600
run "the lock" 0 "is at work" "$state == {}"
turn '.runs = []'
run "a dead run frees the lock" 0 "the Backup platform/part-guard-"

# the database cluster: a backup, and a human's restore
cluster
ask m1 postgres backup 3600
until_answer "postgres: backup" backed-up
ask m1 postgres restore 3600
run "postgres: no restore" 1 "the restore of the database cluster is a human's" "$state.phase == \"failed\" and $suspended == null"
ask m1 postgres merge -60
run "postgres: no restore without a verdict" 1 "the restore of the database cluster is a human's" "$state.phase == \"failed\" and $suspended == null"

# the base layer: no data of its own, the same three pieces, and a human's restore
for part in cilium cert-manager local-path talos kubernetes job-images base-layer; do
  cluster
  ask m1 $part backup 4500
  until_answer "$part: backup" backed-up
  holds "$state.why | contains(\"the base backup part-guard-\") and contains(\"forgejo-dumps/part-guard-\") and contains(\"the etcd snapshot etcd-v1.db\")"
  report "$part: the three pieces" $? "$(jq -r "$state.why" "$STATE/cluster.json")"
  ask m1 $part restore 3600
  run "$part: no restore" 1 "is a human's" "$state.phase == \"failed\" and $suspended == null and .met == []"
done

# its operator and its plugin store nothing: factoryd reads restored and lands
# the revert, for which Flux must run and no key may hold the move
free="$suspended == null and ([$state | .held, .touched, .restored, .swapped, .stopped] | all(. == null or . == \"\"))"
for part in cnpg-operator barman-plugin; do
  cluster
  ask m1 $part backup 3600
  until_answer "$part: backup" backed-up
  ask m1 $part merge 3600
  run "$part: the move" 0 "moves" "$free"
  ask m1 $part merge -60
  run "$part: no verdict" 0 "only the revert of its merge takes it back" "$state.phase == \"backed-up\" and ($free)"
  ask m1 $part restore 3600
  run "$part: asked back" 0 "nothing was restored and Flux runs on" "$state.phase == \"restored\" and ($free)"
  ask m1 $part reverted 0
  run "$part: reverted" 0 "nothing to do" "$free"
  ask m2 $part backup 3600
  until_answer "$part: the next move" backed-up
done

# Flux itself, whose controllers go back
images='[.objects | to_entries[] | select(.key | startswith("flux-system/deployments/")) | .value.spec.template.spec.containers[0].image | split("/")[0]] | unique'
flux_moved() { # <jq change after the move>
  cluster
  ask m1 flux backup 3600
  until_answer "flux: backup" backed-up
  moves flux
  turn "$1"
  ask m1 flux restore 3600
}
cluster '.admits = false'
ask m1 flux backup 3600
run "flux: a way back that is refused is found before the move" 0 "bring the policy part-guard-flux up to date" "$state.phase == \"failed\""
cluster '.objects["flux-system/deployments/helm-controller"].status.readyReplicas = 0'
ask m1 flux backup 3600
run "flux: a sick controller does not move" 0 "helm-controller is not rolled out" "$state.phase == \"failed\""
cluster '.objects["flux-system/kustomization/flux-system"].status.conditions[0].status = "False"'
ask m1 flux backup 3600
run "flux: a sick Flux does not move" 0 "is not ready" "$state.phase == \"failed\""
flux_moved .
run "flux: held" 0 "the next run takes its controllers back" "($images) == [\"new\"]"
turn '.race = [1, "ended"] | .reads = 0'
run "flux: the ask ends before the first undo" 0 "nothing was touched, and Flux goes on" "($images) == [\"new\"] and .met == []"
flux_moved .
run "flux: held" 0 "the next run takes its controllers back"
turn '.race = [2, "ended"] | .reads = 0'
run "flux: the ask ends after the last look at it" 0 "its controllers go back" ".seen == \"m1\" and .met == []"
flux_moved .
run "flux: held" 0 "the next run takes its controllers back"
run "flux: undone" 0 "its controllers go back" "($images) == [\"old\"]"
turn "$new_flux"
run "flux: the new Flux had its own move in hand" 0 "runs its new version again"
until_answer "flux: undone once more" restored
holds "$is_old"
report "flux: old again" $? ""
flux_moved 'del(.objects["flux-system/replicasets/helm-controller-old"])'
until_answer "flux: the old set is gone" failed
[ "$code" = 1 ] && holds "($state.why | contains(\"helm-controller-old, which ran before the move, is gone\")) and ([.objects[] | .spec.replicas? // empty] | all(. == 1))"
report "flux: a failed way back stops no workload" $? "exit $code"
flux_moved '.starts = false'
until_answer "flux: the old controllers do not start" failed
holds "$state.why | contains(\"not ready: source-controller kustomize-controller\")"
report "flux: why" $? ""
flux_moved '.flux = "broken"'
until_answer "flux: the old controllers do not reconcile" failed
holds "($state.why | contains(\"have not read main\")) and $state.held == \"m1\""
report "flux: why, and held" $? ""
turn '.flux = "works"'
ask m1 flux restore 7200
until_answer "flux: asked again" restored

# a backup that fails changes nothing and ends no run in red
backup_fails() { # <name> <part> <jq change> <text of why>
  cluster "$3"
  ask m1 "$2" backup 3600
  until_answer "$1" failed
  [ "$code" = 0 ] && holds "$state.why | contains(\"$4\")" && holds "$suspended == null and .dbs.litellm == \"old\"" && [ -z "$(ls "$STATE/backups/$2" 2>/dev/null)" ]
  report "$1: why, and nothing left" $? "exit $code"
}
backup_fails "no room" litellm '.size = 1e15' "KiB free"
backup_fails "the release is not deployed" litellm '.helm.litellm[0].status = "failed"' "is not deployed"
backup_fails "pg_dump fails" temporal '.fail = {pg_dump: 9}' "the dump of the database temporal failed"
backup_fails "copies cut short" litellm '.cuts = 9' "the dump of the database litellm failed"
backup_fails "the dump Job fails" forgejo '.jobs = "fails"' "failed, 3 times"
backup_fails "the base backup fails" litellm '.base = "failed"' "failed, 3 times"
backup_fails "no etcd snapshot" litellm '.snapshots = false' "made no etcd snapshot yet"
backup_fails "the snapshot of another backup" litellm '.snapshots = false | .objects["node-update/configmap/state"].data = {snapshot_for: "000000000000", snapshot: "etcd-v0.db"}' "made no etcd snapshot yet"
backup_fails "the WAL is not archived" litellm '.archives = false' "not in the archive"
backup_fails "the dump Job hangs" forgejo '.jobs = "hangs"' "was not ready at its deadline"
backup_fails "OpenBao refuses" openbao '.bao.sealed = true' "no sound snapshot"
backup_fails "a split of the key is not finished" openbao '.objects["openbao-unseal/configmap/key-generation"].data.fingerprint = "changing"' "run scripts/openbao-parts place"
backup_fails "the snapshot does not start" openbao '.fail = {"snapshot restore": 9}' "did not take the snapshot"
backup_fails "the database's volume is full" temporal '.free = 1000000 | .size = 900000' "has 1000000 KiB free, and this needs 900000"
backup_fails "every dump of the database is torn" litellm '.torn = 9' "the dump of the database litellm failed"
backup_fails "every dump of the repositories is torn" forgejo '.torn = 99 | .fail = {"pg_restore -f": 0}' "failed"
cluster '.torn = 1'
ask m1 litellm backup 3600
until_answer "one torn dump" backed-up
moves litellm
ask m1 litellm restore 3600
until_answer "and the whole one is what comes back" restored
cluster
ask m1 forgejo backup 3600
run "base" 0 "the Backup platform/part-guard-"
run "base stands" 0 "the next run saves the part's own data"
run "dump" 0 "its own data is saved"
turn '.torn = 1'
until_answer "a torn dump of the repositories is made again" backed-up
holds '[.log[] | select(. == "job dump")] | length == 2'
report "two dumps" $? ""
cluster '.cuts = 1 | .fail = {"sf-cluster": 1}'
ask m1 litellm backup 3600
until_answer "a passing fault" backed-up
cluster
ask m1 litellm backup 3600
run "begun" 0 "the Backup platform/part-guard-"
ask m1 litellm ended 0
run "an ask taken back" 0 "it is dropped" '.log[-1] == "patch configmap"'
run "nothing left" 0 "nothing to do"

# a restore that fails before the scale to 0 leaves the part as it runs, and
# Flux goes on
as_it_was() { # <name> <part> <jq change> <text of why>
  cluster
  ask m1 "$2" backup 3600
  until_answer "$1: backup" backed-up
  moves "$2"
  turn '.main = "main@2" | .log = []'
  ask m1 "$2" restore 36000
  turn "$3"
  until_answer "$1" failed
  [ "$code" = 1 ] && holds "($state.why | contains(\"$4\")) and ($state.why | contains(\"touched nothing\")) and $state.touched == \"\" and .met == []
    and ([.objects[] | .spec.replicas? // empty] | all(. == 1)) and ([.log[] | select(startswith(\"scale\"))] == [])"
  report "$1: untouched, and why" $? "exit $code"
  turn '.fail = {} | .jobs = "works"'
  run "$1: Flux reads main" 0 "Flux reads main again"
  run "$1: Flux goes on" 0 "runs again" "$suspended == false and .met == [] and ([.dbs | keys[] | select(endswith(\"_restored\"))] == [])"
}
as_it_was "Flux is not held" litellm '.fail = {"patch helmrelease": 99}' "was not suspended"
as_it_was "Helm never answers" litellm '.fail = {"history": 99}' "Helm does not answer"
as_it_was "the revision is gone" litellm '.helm.litellm |= map(select(.manifest == "new"))' "no revision like the one of the backup"
as_it_was "the load fails" temporal '.fail = {"pg_restore -U": 9}' "the database temporal was not loaded"
as_it_was "a table is missing" litellm '.fail = {"FROM pg_class": 9}' "was not loaded"
as_it_was "no room for the load" litellm '.free = 1000' "has 1000 KiB free"
as_it_was "the dump is gone from the bucket" forgejo '.bucket = {}' "is not a zip file"
as_it_was "the dump in the bucket changed" forgejo '.bucket |= map_values("other")' "not the one that the backup read"
as_it_was "the key was split after the backup" openbao '.objects["openbao-unseal/configmap/key-generation"].data.fingerprint = "fedcba9876543210"' "was split or rotated"

# one that fails after it leaves the part stopped, Flux held, and says so
restore_fails() { # <name> <part> <jq change> <text of why> [<jq that must hold>]
  cluster
  ask m1 "$2" backup 3600
  until_answer "$1: backup" backed-up
  moves "$2"
  ask m1 "$2" restore 36000
  turn "$3"
  until_answer "$1" failed
  [ "$code" = 1 ] && holds "($state.why | contains(\"$4\")) and ($state.why | contains(\"is stopped and Flux is held\")) and $suspended and $state.touched == \"m1\"
    and .met == [] and ([.objects[] | select(.metadata.part? == \"$2\" and .spec) | .spec.replicas] | all(. == 0)) and (${5:-true})"
  report "$1: stopped, and why" $? "exit $code"
}
restore_fails "the pods do not end" litellm '.lingers = true' "these pods still end: litellm-pod" '.dbs.litellm == "new"'
restore_fails "a swap that did not happen" temporal '.fail = {"RENAME TO": 9}' "did not take their places" "$state.swapping == \"m1\" and $state.swapped == \"\""
restore_fails "the swap fails" temporal '.fail = {"RENAME TO": 9}' "did not take their places" '.dbs | .temporal == "new" and .temporal_visibility == "new"'
turn '.fail = {}'
ask m1 temporal reverted 0
run "the old version does not meet the new data" 1 "the restore of temporal did not end" "$suspended"
ask m1 temporal ended 0
run "the change is kept" 0 "keeps its new version and its data" '([.objects[] | .spec.replicas? // empty] | all(. == 1)) and .met == []'
run "Flux goes on with it" 0 "runs again" "$suspended == false"
restore_fails "the return of the repositories fails" forgejo '.fail = {"repos_swap": 1}' "failed (made to fail), 3 times" ".repos == \"new\" and .dbs.forgejo_moved == \"new\" and $state.swapped == \"\""
restore_fails "helm rollback fails" litellm '.fail = {"helm -n platform rollback": 9}' "helm rollback to revision 7 failed" ".dbs.litellm == \"old\" and $state.swapped == \"m1\""
ask m1 litellm ended 0
run "the new version does not meet the old data" 1 "already took the place of the data of litellm" "$suspended and $state.phase == \"failed\""
run "said once" 0 "is answered: failed"
turn '.fail = {}'
ask m1 litellm restore 3600
until_answer "asked again, it ends" restored
holds "$is_old"
report "asked again: whole" $? ""
ask m1 litellm ended 0
run "a restored part and an ended move" 1 "say reverted once main holds the old version" "$suspended"
ask m1 litellm reverted 0
run "goes on" 0 "Flux reads main again"
restore_fails "the old version does not start" litellm '.starts = false' "not ready: deployment/litellm" '.dbs.litellm_moved == "new"'
turn '.starts = true'
ask m1 litellm restore 36001
once
turn '.starts = false'
until_answer "it fails twice" failed
holds '.dbs.litellm_moved == "new" and .dbs.litellm == "old"'
report "the data of the new version is still there" $? ""
restore_fails "doctor fails" forgejo '.fail = {"-- forgejo doctor": 9}' "forgejo doctor failed: made to fail"
restore_fails "OpenBao refuses the snapshot" openbao '.fail = {"snapshot restore": 99}' "was not restored in 3 tries" ".aside.data == \"new\" and $state.swapped == \"\""
turn '.fail = {}'
ask m1 openbao restore 36001
until_answer "OpenBao: asked again" restored
holds "$is_old"
report "OpenBao: asked again, whole" $? ""
# the way by hand of the README: a human put the store of the new version back
restore_fails "OpenBao, the way by hand" openbao '.fail = {"snapshot restore": 99}' "was not restored in 3 tries"
turn '.bao = .aside | .aside = null | .fail = {}'
ask m1 openbao ended 0
run "OpenBao by hand: refused while the state says otherwise" 1 "already took the place of the data of openbao" "$suspended"
turn "$state.swapping = \"\" | $state.swapped = \"\""
ask m1 openbao ended 1
run "OpenBao by hand: the new version starts" 0 "keeps its new version" '.objects["platform/statefulsets/openbao"].spec.replicas == 1 and .bao.data == "new"'
run "OpenBao by hand: Flux goes on" 0 "runs again" "$suspended == false and $state.held == \"\""

# factoryd writes ended and then reads touched, while a restore begins. The
# guard reads the ask once at the start of each run (hold, load, stop) and once
# more in stop, after it wrote touched: that is the fourth time.
race() { # <the write or the read after which ended lands>
  cluster
  ask m1 litellm backup 3600
  until_answer "backup before ended after $1" backed-up
  moves litellm
  turn '.main = "main@2" | .log = []'
  ask m1 litellm merge 60
  turn ".race = [$1, \"ended\"] | .reads = 0"
  runs=0
  while runs=$((runs + 1)) && [ $runs -lt 14 ] && ! holds ".seen != null and ($suspended == false or $state.phase == \"restored\")"; do once; done
}
untouched="$suspended == false and .dbs.litellm == \"new\" and .met == [] and $state.touched == \"\" and ([.log[] | select(startswith(\"scale\"))] == []) and (.dbs | length) == 5"
race 3
holds ".seen == \"\" and $untouched"
report "(a) ended before the guard writes touched" $? "$line"
race '"touched"'
holds ".seen == \"m1\" and $untouched"
report "(b) ended between touched and the last read" $? "$line"
ask m1 litellm restore 3600
until_answer "(b) factoryd saw touched and asks for the restore" restored
holds "$is_old and $suspended"
report "(b) an ordinary restore" $? ""
race 4
holds ".seen == \"m1\" and $is_old and $suspended and $state.touched == \"m1\""
report "(c) ended after the last read" $? "$line"
ask m1 litellm restore 3600
run "(c) factoryd kept the pause and gets its answer" 0 "since an earlier ask"
for n in 1 2 5; do
  race $n
  holds ".met == [] and (.seen == \"m1\" or ($untouched))"
  report "ended after read $n of the ask" $? "$line"
done
race '"held"'
holds "$untouched"
report "ended while Flux is being held" $? "$line"
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm restore 3600
run "hold" 0 "Flux is held"
run "load" 0 "beside the live ones"
turn '.fail = {"\"touched\":\"m1\"": 1} | .log = []'
run "touched cannot be written: the part runs on" 1 "" '.log == ["patch configmap"] or .log == []'
until_answer "and the next run writes it" restored

# a Helm action that comes late
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm restore 3600
run "held" 0 "Flux is held"
run "loaded" 0 "are loaded beside"
turn '.helm.litellm[-1].status = "pending-upgrade"'
run "an upgrade after hold" 0 "Helm still works on the release" '([.log[] | select(startswith("scale"))] == [])'
turn '.helm.litellm[-1].status = "deployed"'
run "stopped" 0 "it is stopped"
turn '.objects["platform/deployments/litellm"].spec.replicas = 1 | .objects["platform/pods/litellm-pod"] = {metadata: {name: "litellm-pod", part: "litellm"}}'
run "started again behind the guard's back" 0 "runs again (litellm-pod)" '.dbs.litellm == "new"'
until_answer "stopped again and restored" restored
holds "$is_old"
report "a late start: whole" $? ""

# Helm 4 writes by server-side apply
cluster '.helm_version = "v4.1.0+gabc"'
ask m1 temporal backup 3600
until_answer "backup" backed-up
moves temporal
ask m1 temporal restore 3600
until_answer "Helm 4" restored

# one fault of Helm at the deadline is not the end
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm merge -10
turn '.fail = {"history": 1}'
run "Helm does not answer once" 0 "Helm does not answer. The next run tries again" "$state.phase == \"backed-up\""
until_answer "and then the restore ends" restored

# nothing in the ask becomes state, a path or a command
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
for field in id part phase deadline; do
  ask m1 litellm merge 3600
  turn ".objects[\"factory/configmap/part-move\"].data.$field = \"m1\\njob=restore\\nstep=start\\npart=litellm\\nwork_id=m1\""
  run "an injected $field" 1 "cannot read ($field)" "$state.job == \"\" and $state.part == \"litellm\" and $state.phase == \"backed-up\" and $suspended == null"
  run "an injected $field changes no later run" 0 "cannot read ($field)" '.dbs.litellm == "new" and .met == []'
done
ask 'm1$(id)' litellm merge 3600
run "a command in the id" 1 "cannot read (id)"
ask m1 litellm merge 3600
turn '.objects["factory/configmap/part-move"].data.deadline = "2026-13-45T00:00:00Z"'
run "a day that does not exist" 1 "cannot read (deadline)"
run "that stop stands while the ask does" 0 "cannot read (deadline)" "$state.stopped | startswith(\"ask:\")"
ask m1 litellm merge 3600
run "and goes when the ask can be read" 0 "without a verdict" "$state.stopped == \"\""

# a state that this script did not write: nothing is touched by its names
other() { # <key> <value>
  turn "$state.$1 = \"$2\""
}
for key in work_id part key job; do
  cluster
  ask m1 litellm backup 3600
  run "begun" 0 "the Backup platform/part-guard-"
  was=$(jq -r "$state.$key" "$STATE/cluster.json")
  other $key ../..
  run "a foreign $key" 1 "names no job that this script wrote" "$state.stopped == \"state\""
  run "a foreign $key stands" 0 "names no job that this script wrote" "$state.stopped == \"state\""
  other $key "$was"
  run "the $key is right again" 0 "litellm" "$state.stopped == \"\""
done
cluster
ask m1 litellm backup 3600
run "begun" 0 "the Backup platform/part-guard-"
other step nowhere
run "an unknown step" 1 "names an unknown step"
run "an unknown step stands" 0 "names an unknown step" "$state.stopped == \"step:backup:nowhere\""
turn "$state.job = \"\" | $state.step = \"\""
run "cleared by hand it begins again" 0 "of the database cluster stands" "$state.stopped == \"\""

# Flux held for a part that the state no longer names
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm restore 3600
until_answer "restore" restored
other held_part ""
ask m1 litellm reverted 0
run "no held part" 1 "names no part whose restore holds Flux"
run "no held part stands" 0 "names no part whose restore holds Flux" "$state.stopped == \"held_part\" and $suspended"
other held_part litellm
# the ask of a human can name another part
turn '.objects["factory/configmap/part-move"].data.part = "temporal"'
run "the held part counts, not the one of the ask" 0 "the move of litellm is over" "$state.stopped == \"\""

# a repeated merge restores once, and one phase does not answer another
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
turn ".objects[\"factory/configmap/part-move\"].data.phase = \"merge\""
run "a merge with the backup's deadline" 0 "without a verdict its backup is restored at"
turn '.now += 3600'
until_answer "is restored at it" restored
ask m1 litellm merge -10
turn '.log = []'
run "merge again" 0 "since an earlier ask" '[.log[] | select(. != "patch configmap")] == []'

# the lock
cluster '.lock = "Error: Operation cannot be fulfilled on leases \"part-guard\": the object has been modified"'
run "another run was first" 0 "another run took the lock first"
turn '.lock = "Error: leases \"part-guard\" is forbidden"'
run "the lock cannot be written" 1 "the lock was not written, and nothing was done: Error: leases"

# a passing fault, an upgrade that still runs, a history that lost its start
cluster
ask m1 temporal backup 3600
until_answer "backup" backed-up
moves temporal
turn '.fail = {"pg_restore -U": 1, "helm -n platform rollback": 1} | .cuts = 1 | .helm.temporal = [{revision: 9, status: "superseded", manifest: "old"}, {revision: 10, status: "pending-upgrade", manifest: "new"}]'
ask m1 temporal restore 3600
run "Helm still works" 0 "Helm still works on the release (pending-upgrade)" '.dbs.temporal == "new"'
turn '.helm.temporal[1].status = "deployed"'
until_answer "each fault once" restored
holds "$is_old"
report "each fault once: whole" $? ""

# a damaged backup restores nothing
for part in litellm openbao; do
  cluster
  ask m1 $part backup 3600
  until_answer "backup" backed-up
  for f in "$STATE/backups/$part/m1/"*.dump "$STATE/backups/$part/m1/"*.snap; do [ ! -f "$f" ] || echo x >>"$f"; done
  ask m1 $part restore 3600
  run "$part: damaged" 1 "is damaged. Nothing was changed" "$suspended == null"
done

# two backups of a part stay
cluster
for i in 1 2 3; do
  ask m$i litellm backup 3600
  until_answer "backup $i" backed-up
  touch -d "@$i" "$STATE/backups/litellm/m$i"
done
ask m4 litellm backup 3600
until_answer "backup 4" backed-up
kept "the two newest stay" litellm "m3 m4"

# Flux does not read main, then does
cluster
ask m1 litellm backup 3600
until_answer "backup" backed-up
moves litellm
ask m1 litellm restore 3600
until_answer "restore" restored
turn '.flux = "away"'
ask m2 litellm backup 3600
run "no backup while Flux is held" 0 "Flux is still held for the move m1"
ask m2 litellm ended 0
run "another move's end lets nothing go" 1 "Flux is held for the move m1" "$suspended"
run "that stop stands while its ask does" 0 "Flux is held for the move m1" "$state.stopped == \"held:m1:m2\""
ask m3 litellm backup 3600
run "and goes with it" 0 "Flux is still held for the move m1" "$state.stopped == \"\""
ask m1 litellm reverted 0
run "asked" 0 "Flux reads main again"
run "not yet" 0 "Flux has not read main since" "$suspended"
turn '.now += 1800'
run "too long" 1 "its HelmRelease stays suspended"
run "that stop stands while Flux is away" 0 "its HelmRelease stays suspended" "$state.stopped == \"flux:\" + $state.fetch"
turn '.flux = "works"'
turn '.objects["flux-system/gitrepository/flux-system"].status = {lastHandledReconcileAt: (.objects["flux-system/gitrepository/flux-system"].metadata.annotations["reconcile.fluxcd.io/requestedAt"]), artifact: {revision: "main@3"}, conditions: [{type: "Ready", status: "True"}]}'
turn '.objects["flux-system/ocirepository/litellm"] = {metadata: {generation: 3}, status: {observedGeneration: 2, conditions: [{type: "Ready", status: "True"}]}}'
run "the chart's source is behind" 0 "has not applied main@3" '.objects["platform/helmrelease/litellm"].spec.suspend'
turn '.objects["flux-system/ocirepository/litellm"].status.observedGeneration = 3'
run "goes on" 0 "runs again" ".met == [] and .objects[\"platform/helmrelease/litellm\"].spec.suspend == false and $state.stopped == \"\" and $state.held == \"\""

# repos.py: a real zip, a hook keeps its mode, runs that died, torn dumps
git=$STATE/git
repos() { # <dump> <arguments>
  dump=$1
  shift
  GIT_ROOT=$git DUMP_FILE=$STATE/$dump MESSAGE=$STATE/message python3 "$dir/repos.py" "$@" 2>&1
}
reset_git() {
  rm -rf "${STATE:?}/git"
  mkdir -p "$git/gitea-repositories/sf/new.git"
}
python3 - "$STATE" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1] + "/dump.zip", "w") as z:
    for name, mode in (("repos/sf/a.git/HEAD", 0o644), ("repos/sf/a.git/hooks/update", 0o755), ("forgejo-db.sql", 0o600)):
        i = zipfile.ZipInfo(name)
        i.external_attr = mode << 16
        z.writestr(i, "content of " + name)
zipfile.ZipFile(sys.argv[1] + "/empty.zip", "w").close()
whole = open(sys.argv[1] + "/dump.zip", "rb").read()
open(sys.argv[1] + "/short.zip", "wb").write(whole[:-40])
open(sys.argv[1] + "/torn.zip", "wb").write(whole.replace(b"content of repos/sf/a.git/hooks", b"CONTENT of repos/sf/a.git/hooks", 1))
PY
hash=$(sha256sum "$STATE/dump.zip" | cut -d' ' -f1)
repos dump.zip test >/dev/null && jq -e --arg h "$hash" '. == {sha256: $h, repositories: 1}' "$STATE/message" >/dev/null
report "repos.py reads a whole dump" $? "$(cat "$STATE/message")"
for f in empty short torn missing; do
  ! repos $f.zip test >/dev/null
  report "repos.py refuses the $f dump" $? "$(cat "$STATE/message")"
done
there() { [ -x "$git/gitea-repositories/sf/a.git/hooks/update" ] && [ ! -e "$git/gitea-repositories/sf/new.git" ] && [ -d "$git/gitea-repositories.moved/sf/new.git" ] && [ ! -e "$git/gitea-repositories.new" ]; }
reset_git
line=$(repos dump.zip unpack k1 "$hash") && [ -d "$git/gitea-repositories/sf/new.git" ]
report "repos.py unpacks beside the live ones" $? "$line"
line=$(repos dump.zip swap k1) && there
report "repos.py swaps" $? "$line"
line=$(repos dump.zip swap k1) && there
report "repos.py swaps once" $? "$line"
mv "$git/gitea-repositories" "$git/gitea-repositories.new"
line=$(repos dump.zip swap k1) && there
report "repos.py after a death between the moves" $? "$line"
line=$(repos dump.zip unpack k2 "$hash" && repos dump.zip swap k2) && there
report "repos.py in a second try keeps the repositories of the new version" $? "$line"
reset_git
mkdir -p "$git/gitea-repositories.new/half"
line=$(repos dump.zip unpack k1 "$hash" && repos dump.zip swap k1) && there && [ ! -e "$git/gitea-repositories/half" ]
report "repos.py after a death in the unpacking" $? "$line"
reset_git
! line=$(repos dump.zip unpack k1 other) && ! line=$(repos dump.zip swap k1) && ! line=$(repos dump.zip swap "") && [ -d "$git/gitea-repositories/sf/new.git" ]
report "repos.py: another dump, nothing unpacked and no key change nothing" $? "$line"

# aside.sh: the live store stays, a store that did not open goes
data=$STATE/data
aside() { DATA=$data MESSAGE=$STATE/message sh "$dir/aside.sh" "$@" 2>&1; }
mkdir -p "$data/raft"
echo live >"$data/vault.db"
line=$(aside m1) && [ "$(cat "$data/part-guard-old/vault.db")" = live ] && [ ! -e "$data/raft" ] && [ ! -e "$data/vault.db" ]
report "aside.sh sets the store aside" $? "$line"
mkdir "$data/raft"
echo half >"$data/vault.db"
line=$(aside m1) && [ "$(cat "$data/part-guard-old/vault.db")" = live ] && [ ! -e "$data/vault.db" ]
report "aside.sh drops a store that did not open" $? "$line"
mkdir "$data/raft"
echo later >"$data/vault.db"
line=$(aside m2) && [ "$(cat "$data/part-guard-old/vault.db")" = later ]
report "aside.sh drops the store of an earlier move" $? "$line"
rm "$data/part-guard-old/.whole"
mv "$data/part-guard-old/vault.db" "$data/vault.db"
line=$(aside m2) && [ "$(cat "$data/part-guard-old/vault.db")" = later ] && [ ! -e "$data/vault.db" ]
report "aside.sh after a death between two moves" $? "$line"
! line=$(aside "") && ! line=$(DATA=$STATE/nowhere sh "$dir/aside.sh" m1 2>&1)
report "aside.sh without an id or a volume does nothing" $? "$line"

# the image: versions.env reaches the CronJob, and the admission policy takes
# the maker's image by version and digest alone
if /usr/bin/python3 -c 'import yaml' 2>/dev/null; then
  line=$(cd "$dir" && PATH=${PATH#"$here/bin:"} kubectl kustomize . | /usr/bin/python3 -c '
import re, sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
spec = next(d for d in docs if d["kind"] == "CronJob")["spec"]["jobTemplate"]["spec"]["template"]["spec"]
image = spec["containers"][0]["image"]
rules = " ".join(v["expression"] for d in docs if d["kind"] == "ValidatingAdmissionPolicy" for v in d["spec"]["validations"])
pattern = re.search(r"c\.image\.matches\(.(\^docker.*?\$).\)", rules).group(1)
pin = re.search(r"^TOOLS=(.*)$", open("versions.env").read(), re.M).group(1)
name, digest = pin.split("@")
bad = [name, "alpine/k8s@" + digest, "docker.io/evil/k8s:1.36.7@" + digest, "evil.example/docker.io/alpine/k8s:1.36.7@" + digest,
       "docker.io.evil.example/alpine/k8s:1.36.7@" + digest, "docker.io/alpine/k8s:latest@" + digest, pin + "0", pin[:-1], pin + "\nx", ""]
taken = [b for b in bad if re.fullmatch(pattern[1:-1], b)]
print(image, taken)
sys.exit(image != pin or not re.fullmatch(pattern[1:-1], image) or bool(taken) or len(spec["containers"]) != 1)' 2>&1)
  report "the pinned image is the one that runs, and no other passes" $? "$line"
fi

wait
for part in forgejo temporal litellm openbao flux; do
  read -r p f <<LAST
$(tail -n 1 "$STATE/$part.log")
LAST
  grep -A1 '^FAIL' "$STATE/$part.log"
  pass=$((pass + p)) fail=$((fail + f))
done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
