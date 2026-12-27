#!/bin/sh
# Offline test of k8s/platform/part-guard: guard.sh against a cluster of stubs
# (bin/kubectl) and repos.py on a real dump file. From the repository root:
# sh scripts/part-guard-test/test.sh
# The four parts with data run beside each other, each as "test.sh PART".
# SHELL_UNDER_TEST names the shell that runs guard.sh, "busybox sh" for the
# one of its image, which takes its own programs before those of PATH.
here=$(cd "$(dirname "$0")" && pwd)
dir=$here/../../k8s/platform/part-guard
shell=${SHELL_UNDER_TEST:-sh}
STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT
sed "s|/tmp/|$STATE/tmp/|g; s|/backups|$STATE/backups|g; s|/scripts/|$dir/|g; s|/var/run/secrets/openbao/|$STATE/|g
  s|SNAP=$STATE/tmp|SNAP=/tmp|
  s|^set -eu\$|&; date() { $here/bin/date \"\$@\"; }; sleep() { $here/bin/sleep \"\$@\"; }|" "$dir/guard.sh" >"$STATE/guard.sh"
printf jwt >"$STATE/token"
export STATE PATH="$here/bin:$PATH" POD_NAME=me POD_UID=me RUN=
pass=0 fail=0
report() { # <name> <0 when it passed> <what was seen>
  if [ "$2" = 0 ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $1: $3"
    jq -c '{ask: .objects["factory/configmap/part-move"].data, state: (.objects["part-guard/configmap/state"].data | del(.why)), dbs, bao, repos, met, log: [.log[] | select(. != "patch configmap")]}' "$STATE/cluster.json"
  fi
}
turn() { jq "$1" "$STATE/cluster.json" >"$STATE/new" && mv "$STATE/new" "$STATE/cluster.json"; }
holds() { jq -e "$1" "$STATE/cluster.json" >/dev/null; }
stamp() { jq -rn --argjson t "$(jq .now "$STATE/cluster.json")" "\$t + $1 | todate"; }

# 2026-12-27 12:00 UTC, every part on its old version with old data
cluster() { # [<jq change>]
  rm -rf "$STATE/tmp" "$STATE/backups" "$STATE/pod"
  mkdir "$STATE/tmp" "$STATE/backups" "$STATE/pod"
  jq -n 'def workload($kind; $ns; $part; $name): {key: "\($ns)/\($kind)s/\($name)", value: {kind: ($kind | if . == "deployment" then "Deployment" else "StatefulSet" end),
      metadata: {name: $name, namespace: $ns, part: $part, generation: 1}, spec: {replicas: 1, template: {spec: {volumes: [{name: "data", persistentVolumeClaim: {claimName: "gitea-shared-storage"}}]}}},
      status: {readyReplicas: 1, updatedReplicas: 1, observedGeneration: 1}}};
    def pod($ns; $part; $name): {key: "\($ns)/pods/\($name)", value: {metadata: {name: $name, part: $part}}};
    {now: 1798372800, log: [], met: [], runs: [], fail: {}, kill: 0, cuts: 0, starts: true, lingers: false, archives: true,
     jobs: "works", base: "completed", flux: "works", size: 1, tables: 3, main: "main@1", applied: "main@1", bucket: {}, repos: "old",
     dbs: {forgejo: "old", temporal: "old", temporal_visibility: "old", litellm: "old", gateway: "factoryd"},
     bao: {initialized: true, sealed: false, data: "old", key: "parts"},
     helm: (["forgejo", "temporal", "litellm", "openbao"] | map({key: ., value: [{revision: 7, status: "deployed", manifest: "old"}]}) | from_entries),
     objects: (([workload("deployment"; "forgejo"; "forgejo"; "forgejo"), workload("deployment"; "platform"; "litellm"; "litellm"),
       workload("deployment"; "platform"; "temporal"; "temporal-frontend"), workload("deployment"; "platform"; "temporal"; "temporal-history"),
       workload("statefulset"; "platform"; "openbao"; "openbao"),
       pod("forgejo"; "forgejo"; "forgejo-pod"), pod("platform"; "litellm"; "litellm-pod"), pod("platform"; "temporal"; "temporal-frontend-pod"),
       pod("platform"; "temporal"; "temporal-history-pod"), pod("platform"; "openbao"; "openbao-0")] | from_entries) + {
       "part-guard/configmap/state": {data: {}}, "part-guard/lease/part-guard": {spec: {}},
       "part-guard/pod/me": {spec: {containers: [{image: "docker.io/alpine/k8s:1"}]}},
       "platform/clusters.postgresql.cnpg.io/sf-cluster": {status: {currentPrimary: "sf-cluster-2"}},
       "platform/persistentvolumeclaim/data-openbao-0": {},
       "flux-system/kustomization/platform": {spec: {}}, "flux-system/gitrepository/flux-system": {metadata: {}, status: {}},
       "forgejo/helmrelease/forgejo": {spec: {}}, "platform/helmrelease/temporal": {spec: {}}, "platform/helmrelease/litellm": {spec: {}}, "platform/helmrelease/openbao": {spec: {}},
       "forgejo/cronjob/forgejo-dump": {spec: {jobTemplate: {spec: {template: {spec: {initContainers: [{name: "dump"}],
         containers: [{name: "upload", image: "git.aisoftwarefactory.world/upstream/docker.io/amazon/aws-cli:2@sha256:1", env: [{name: "BUCKET", value: "b"}], securityContext: {runAsUser: 1000}}]}}}}}}})}' >"$STATE/cluster.json"
  [ -z "${1:-}" ] || turn "$1"
}
ask() { # <id> <part> <phase> <deadline, seconds from now>
  turn ".objects[\"factory/configmap/part-move\"] = {data: {id: \"$1\", part: \"$2\", phase: \"$3\", deadline: \"$(stamp "$4")\"}}"
}
# the new version ran and changed the data, and the revert is on main
moves() { # <part>
  turn "(.dbs |= with_entries(if (.key | startswith(\"$1\")) then .value = \"new\" else . end))
    | (if \"$1\" == \"forgejo\" then .repos = \"new\" elif \"$1\" == \"openbao\" then .bao.data = \"new\" else . end)
    | .helm[\"$1\"] |= (map(.status = \"superseded\") + [{revision: 8, status: \"deployed\", manifest: \"new\"}]) | .main = \"main@3\" | .applied = \"main@2\""
}
once() { # one run, 2 minutes after the last; sets line and code
  turn '.now += 120'
  line=$(sh -c 'export RUN=$$; exec '"$shell"' "$STATE/guard.sh"' 2>&1)
  code=$?
}
# <name> <wanted exit> <text of the line> [<jq that must hold>]
run() {
  once
  [ "$code" = "$2" ] && printf '%s\n' "$line" | grep -qF -- "$3" && holds "${4:-true}"
  report "$1" $? "exit $code: $line"
}
state='.objects["part-guard/configmap/state"].data'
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
  and .met == [] and .dbs.gateway == "factoryd" and (.dbs | length) == 5 and ([.objects[] | .spec.replicas? // empty] | all(. == 1))'
suspended='.objects["flux-system/kustomization/platform"].spec.suspend'

whole_part() { # <part>: backup, restore, and a kill after each write
  part=$1
  hr="$(case $part in forgejo) echo forgejo ;; *) echo platform ;; esac)/helmrelease/$part"
  cluster
  ask m1 "$part" backup 3600
  until_answer "$part: backup" backed-up
  holds "$suspended == null and ([.objects | keys[] | select(contains(\"backups.\"))] | length) == 1"
  report "$part: a base backup, and Flux goes on" $? ""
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
  run "$part: Flux goes on" 0 "Flux applied main@3 and runs again" "$suspended == false and .objects[\"$hr\"].spec.suspend == false and .met == []"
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
    rm -rf "$STATE/before"
    mkdir "$STATE/before"
    cp -a "$STATE/cluster.json" "$STATE/backups" "$STATE/before/"
    n=0
    while n=$((n + 1)); do
      rm -rf "$STATE/backups"
      cp -a "$STATE/before/." "$STATE/"
      turn ".kill = $n"
      until_answer "$part: killed after write $n of the $phase" "$(case $phase in backup) echo backed-up ;; *) echo restored ;; esac)"
      holds "$is_old and .kill == 0" || holds '.kill > 0' || report "$part: whole after kill $n of the $phase" 1 ""
      ! holds '.kill > 0' || break
    done
    reached=1
    [ $n -le 6 ] || reached=0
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
for part in forgejo temporal litellm openbao; do sh "$0" $part >"$STATE/$part.log" 2>&1 & done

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
run "said once" 0 "Flux is held for 3 hours"
ask m1 litellm reverted 0
run "goes on" 0 "Flux reads main again"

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
run "said once" 0 "more than a day ago"
ask m1 litellm restore -86500
run "a stale restore" 0 "stale and ignored" "$suspended == null"
ask m2 litellm restore 3600
run "a restore without a backup" 1 "there is no backup of litellm for the move m2" "$state.phase == \"failed\" and $suspended == null"
run "a refused restore is not done twice" 0 "is answered: failed"
ask ../x litellm backup 3600
run "an id that is a path" 1 "cannot read" "$state.phase == \"failed\""
ask m1 signoz backup 3600
run "an unknown part" 0 "knows no part signoz" "$state.phase == \"failed\""
ask m1 litellm merged 3600
run "an unknown phase" 1 "unknown phase 'merged'"
cluster '.runs = ["other"] | .objects["part-guard/lease/part-guard"].spec.holderIdentity = "other"'
ask m1 litellm backup 3600
run "the lock" 0 "is at work" "$state == {}"
turn '.runs = []'
run "a dead run frees the lock" 0 "the data is dumped"

# the database cluster: a backup, and a human's restore
for part in cnpg-operator barman-plugin postgres; do
  cluster
  ask m1 $part backup 3600
  until_answer "$part: backup" backed-up
  ask m1 $part restore 3600
  run "$part: no restore" 1 "the restore of the database cluster is a human's" "$state.phase == \"failed\" and $suspended == null"
done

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
backup_fails "the dump Job fails" forgejo '.jobs = "fails"' "failed 3 times"
backup_fails "the base backup fails" litellm '.base = "failed"' "failed 3 times"
backup_fails "the WAL is not archived" litellm '.archives = false' "not in the archive"
backup_fails "the dump Job hangs" forgejo '.jobs = "hangs"' "was not ready at its deadline"
backup_fails "OpenBao refuses" openbao '.bao.sealed = true' "no sound snapshot"
cluster '.cuts = 1 | .fail = {"sf-cluster": 1}'
ask m1 litellm backup 3600
until_answer "a passing fault" backed-up
cluster
ask m1 litellm backup 3600
run "dump" 0 "the data is dumped"
ask m1 litellm ended 0
run "an ask taken back" 0 "it is dropped" '.log[-1] == "patch configmap"'
run "nothing left" 0 "nothing to do"

# a restore that fails leaves the part stopped, Flux held, and says so
restore_fails() { # <name> <part> <jq change> <text of why> [<jq that must hold>]
  cluster
  ask m1 "$2" backup 3600
  until_answer "$1: backup" backed-up
  moves "$2"
  ask m1 "$2" restore 36000
  turn "$3"
  until_answer "$1" failed
  [ "$code" = 1 ] && holds "($state.why | contains(\"$4\")) and ($state.why | contains(\"is stopped and Flux is held\")) and $suspended
    and .met == [] and ([.objects[] | select(.metadata.part? == \"$2\" and .spec) | .spec.replicas] | all(. == 0)) and (${5:-true})"
  report "$1: stopped, and why" $? "exit $code"
}
restore_fails "Flux is not held" litellm '.fail = {"patch helmrelease": 99}' "was not suspended"
restore_fails "the pods do not end" litellm '.lingers = true' "these pods still end: litellm-pod" '.dbs.litellm == "new"'
restore_fails "the load fails" temporal '.fail = {"pg_restore -U": 9}' "the database temporal was not loaded" '.dbs.temporal == "new"'
restore_fails "a table is missing" litellm '.fail = {"FROM pg_class": 9}' "was not loaded" '.dbs.litellm == "new"'
restore_fails "the swap fails" temporal '.fail = {"RENAME TO": 9}' "did not take their places" '.dbs | .temporal == "new" and .temporal_visibility == "new"'
restore_fails "the return of the repositories fails" forgejo '.jobs = "fails"' "failed 3 times" '.repos == "new"'
restore_fails "helm rollback fails" litellm '.fail = {"helm -n platform rollback": 9}' "helm rollback to revision 7 failed" '.dbs.litellm == "old"'
restore_fails "the old version does not start" litellm '.starts = false' "not ready: deployment/litellm"
restore_fails "doctor fails" forgejo '.fail = {"-- forgejo doctor": 9}' "doctor --run hooks failed"
restore_fails "the claim stays" openbao '.fail = {"delete persistentvolumeclaim": 99}' "claim was not deleted" '.bao.data == "new"'
restore_fails "OpenBao refuses the snapshot" openbao '.fail = {"snapshot restore": 99}' "was not restored in 3 tries"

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
ask m1 litellm reverted 0
run "asked" 0 "Flux reads main again"
run "not yet" 0 "Flux has not read main since" "$suspended"
turn '.now += 1800'
run "too long" 1 "its HelmRelease stays suspended"
turn '.flux = "works"'
turn '.objects["flux-system/gitrepository/flux-system"].status = {lastHandledReconcileAt: (.objects["flux-system/gitrepository/flux-system"].metadata.annotations["reconcile.fluxcd.io/requestedAt"]), artifact: {revision: "main@3"}, conditions: [{type: "Ready", status: "True"}]}'
turn '.objects["flux-system/ocirepository/litellm"] = {metadata: {generation: 3}, status: {observedGeneration: 2, conditions: [{type: "Ready", status: "True"}]}}'
run "the chart's source is behind" 0 "has not applied main@3" '.objects["platform/helmrelease/litellm"].spec.suspend'
turn '.objects["flux-system/ocirepository/litellm"].status.observedGeneration = 3'
run "goes on" 0 "runs again" '.met == [] and .objects["platform/helmrelease/litellm"].spec.suspend == false'

# repos.py: a real zip, a hook keeps its mode, a run that died between the
# moves, and a dump without repositories
git=$STATE/git
swap() { GIT_ROOT=$git DUMP_FILE=$STATE/$1 python3 "$dir/repos.py" k1 2>&1; }
reset_git() {
  rm -rf "$git"
  mkdir -p "$git/gitea-repositories/sf/new.git"
}
python3 - "$STATE" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1] + "/dump.zip", "w") as z:
    for name, mode in (("repos/sf/a.git/HEAD", 0o644), ("repos/sf/a.git/hooks/update", 0o755), ("forgejo-db.sql", 0o600)):
        i = zipfile.ZipInfo(name)
        i.external_attr = mode << 16
        z.writestr(i, "x")
zipfile.ZipFile(sys.argv[1] + "/empty.zip", "w").close()
PY
there() { [ -x "$git/gitea-repositories/sf/a.git/hooks/update" ] && [ ! -e "$git/gitea-repositories/sf/new.git" ] && [ -d "$git/gitea-repositories.moved/sf/new.git" ] && [ ! -e "$git/gitea-repositories.new" ]; }
reset_git
line=$(swap dump.zip) && there
report "repos.py swaps" $? "$line"
line=$(swap dump.zip) && there
report "repos.py twice" $? "$line"
mv "$git/gitea-repositories" "$git/gitea-repositories.new"
line=$(swap dump.zip) && there
report "repos.py after a death between the moves" $? "$line"
reset_git
mkdir -p "$git/gitea-repositories.new/half"
line=$(swap dump.zip) && there && [ ! -e "$git/gitea-repositories/half" ]
report "repos.py after a death in the unpacking" $? "$line"
reset_git
line=$(swap empty.zip)
[ $? = 1 ] && [ -d "$git/gitea-repositories/sf/new.git" ]
report "repos.py on an empty dump" $? "$line"

wait
for part in forgejo temporal litellm openbao; do
  read -r p f <<LAST
$(tail -n 1 "$STATE/$part.log")
LAST
  grep -A1 '^FAIL' "$STATE/$part.log"
  pass=$((pass + p)) fail=$((fail + f))
done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
